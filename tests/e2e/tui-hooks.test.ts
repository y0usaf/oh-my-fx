import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx, runTeardown, runTeardownSync } from "../evals/eval-helpers";
import { processAlive, processGroupAlive } from "./process-alive";
import {
  type FakeGatewayResponse,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { makeFifo, pidWritten, untilChange, untilWritersGone } from "./hooks-helpers";
import { onlySessionId, parseCompleteJsonlLines, sessionDir } from "./saved-sessions";
import { FAMILIES, lastUserText, startProviderGateway } from "./provider-compaction-gateway";

const TIMEOUT = 60_000;
const TEST_TIMEOUT = 150_000;
const MODEL = "acme/thinker";
const WAITING_NOTICE = "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder. Run /trust.";
const DENY_REASON = "no rm";

const catalog = [
  {
    id: MODEL,
    type: "language",
    released: 200,
    tags: ["reasoning", "tool-use"],
    reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }],
    context_window: 1_000_000,
    max_tokens: 32_000,
  },
];

type Fixture = { home: string; workspace: string; root: string };
type Shell = {
  session: TmuxSession;
  gateway: ReturnType<typeof startFakeGateway>;
  fixture: Fixture;
};

let shell: Shell | null = null;
const fixtures: Fixture[] = [];

afterEach(async () => {
  const steps: Array<readonly [string, () => void | Promise<void>]> = [];
  if (shell) {
    const active = shell;
    shell = null;
    steps.push(
      ["session.kill", () => active.session.kill()],
      ["gateway.stop", () => active.gateway.stop()],
    );
  }
  for (const fixture of fixtures.splice(0)) {
    steps.push(
      ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(fixture.home)],
      ["rmSync(root)", () => rmSync(fixture.root, { recursive: true, force: true })],
    );
  }
  await runTeardown(steps);
});

function makeFixture(): Fixture {
  const home = createIsolatedTestHome();
  let root: string | undefined;
  try {
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { hooks: true } }));
    root = mkdtempSync(join(tmpdir(), "fx-tui-hooks-"));
    const workspace = join(root, "workspace");
    mkdirSync(workspace, { recursive: true });
    const fixture = { home, workspace: realpathSync(workspace), root };
    fixtures.push(fixture);
    return fixture;
  } catch (err) {
    runTeardownSync(
      [
        ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
        ["rmSync(root)", () => { if (root) rmSync(root, { recursive: true, force: true }); }],
      ],
      true,
    );
    throw err;
  }
}

function writeProjectHooks(fixture: Fixture, hooks: object): void {
  mkdirSync(join(fixture.workspace, ".fx"), { recursive: true });
  writeFileSync(join(fixture.workspace, ".fx", "hooks.json"), JSON.stringify(hooks));
}

function guardHooks(workspace: string) {
  const mark = join(workspace, "hook-ran");
  return {
    hooks: {
      PreToolUse: [
        {
          matcher: "shell",
          hooks: [{ type: "command", id: "guard", command: `touch '${mark}'; echo 'no rm' >&2; exit 2` }],
        },
      ],
    },
  };
}

function failingConfigChangeHooks() {
  return {
    hooks: {
      ConfigChange: [{ hooks: [{ type: "command", id: "cfg-fail", command: "echo oops >&2; exit 1" }] }],
    },
  };
}

async function trust(fixture: Fixture, _hookId: string): Promise<void> {
  const result = await runFx(["hook", "trust"], {
    cwd: fixture.workspace,
    env: { HOME: fixture.home, AI_AGENT: undefined },
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(0);
}

async function launch(fixture: Fixture, responses: FakeGatewayResponse[]): Promise<Shell> {
  return launchGateway(fixture, startFakeGateway(responses, { models: () => catalog }));
}

async function launchGateway(
  fixture: Fixture,
  gateway: ReturnType<typeof startFakeGateway>,
  extraEnv: Record<string, string> = {},
  resume?: string,
): Promise<Shell> {
  const session = await TmuxSession.create({
    cmd: resume ? `${shellQuote(FX_BIN)} --resume ${resume}` : undefined,
    cwd: fixture.workspace,
    stderrPath: join(fixture.root, "stderr.log"),
    isolated: true,
    width: 120,
    height: 40,
    env: {
      HOME: fixture.home,
      AI_GATEWAY_API_KEY: "tui-hooks-key",
      VERCEL_OIDC_TOKEN: undefined,
      AI_AGENT: undefined,
      FX_MODEL: MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: "yolo",
      ...extraEnv,
    },
  });
  shell = { session, gateway, fixture };
  await session.waitForComposer(TIMEOUT);
  return shell;
}

function savedEffort(fixture: Fixture): string | undefined {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return undefined;
  return (JSON.parse(readFileSync(path, "utf8")) as { effort?: string }).effort;
}

function count(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

test.skipIf(!tmuxAvailable())(
  "/hook list shows the hooks of the workspace on the screen",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const current = await launch(fixture, []);

    await current.session.sendText("/hook list");
    await current.session.waitForText(/guard.*waits for trust/, TIMEOUT);
    await current.session.waitForComposer(TIMEOUT);

    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(false);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/hook reads a blank after a backslash as part of the last word, the way the shell does",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const current = await launch(fixture, []);

    await current.session.pasteText("/hook show guard\\ ");
    await current.session.sendKeys("Enter");
    await current.session.waitForText('No hook with id "guard " for this workspace.', TIMEOUT);
    await current.session.waitForComposer(TIMEOUT);
    expect(await current.session.captureFullScrollback()).not.toContain("unmatched quote");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a waiting hook is told once and does not run",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const marker = join(fixture.workspace, "ran-marker");
    const current = await launch(fixture, [
      fakeShellRun("shell_waiting_1", `touch '${marker}'`),
      fakeGatewayFinalText("FIRST_ANSWER"),
      fakeGatewayFinalText("SECOND_ANSWER"),
    ]);
    const { session, gateway } = current;

    await session.sendText("Create the marker.");
    await session.waitForText(WAITING_NOTICE, TIMEOUT);
    await session.waitForText("FIRST_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    expect(existsSync(marker)).toBe(true);
    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(false);

    await session.sendText("Say hello again.");
    await session.waitForText("SECOND_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(gateway.requests.some((request) => request.body.includes("Say hello again."))).toBe(true);

    const scrollback = await session.captureFullScrollback();
    expect(count(scrollback, WAITING_NOTICE)).toBe(1);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/trust lists the folder's hooks, and /trust yes turns them on",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const marker = join(fixture.workspace, "ran-marker");
    const current = await launch(fixture, [
      fakeShellRun("shell_trusted_1", `touch '${marker}'`),
      fakeGatewayFinalText("DENIED_ANSWER"),
    ]);
    const { session } = current;

    await session.sendText("/trust");
    await session.waitForText("Run /trust yes to trust this folder.", TIMEOUT);
    const listing = await session.captureFullScrollback();
    expect(listing).toContain(".fx/hooks.json");
    expect(listing).toContain("guard  PreToolUse shell: touch");
    expect(existsSync(join(fixture.home, ".fx", "hooks-trust.json"))).toBe(false);

    await session.sendText("/trust yes");
    await session.waitForText("Trusted this folder. Its hooks run from now on.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    await session.sendText("Create the marker.");
    await session.waitForText("Hook guard blocked shell: no rm", TIMEOUT);
    await session.waitForText("DENIED_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(true);
    expect(existsSync(marker)).toBe(false);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/trust inside fx's own agent is refused, and trusts no .mcp.json server, with hooks off",
  async () => {
    const fixture = makeFixture();
    const settingsFile = join(fixture.home, ".fx", "settings.json");
    writeFileSync(settingsFile, JSON.stringify({ experimental: { hooks: false } }));
    writeFileSync(join(fixture.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const gateway = startFakeGateway([], { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { AI_AGENT: "fx" });

    await session.sendText("/trust");
    await session.waitForText("/trust needs a person, so it does not run inside fx's own agent.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/mcp approve and the /mcp menu's Approve inside fx's own agent are refused, and approve no server",
  async () => {
    const fixture = makeFixture();
    const settingsFile = join(fixture.home, ".fx", "settings.json");
    writeFileSync(settingsFile, JSON.stringify({ experimental: { hooks: false } }));
    writeFileSync(join(fixture.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "true" } } }));
    const gateway = startFakeGateway([], { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { AI_AGENT: "fx" });
    const refusal = "/mcp approve needs a person, so it does not run inside fx's own agent.";
    const noApproval = () => expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces).toBeUndefined();

    await session.sendText("/mcp approve docs");
    await session.waitForText(refusal, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    noApproval();

    await session.sendText("/mcp");
    await session.waitForText("MCP servers", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("  Approve       /mcp approve docs", TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForText("enter confirm     esc cancel", TIMEOUT);
    await session.sendKeys("Enter");
    const deadline = Date.now() + TIMEOUT;
    while ((await session.captureFullScrollback()).split(refusal).length - 1 < 2) {
      if (Date.now() > deadline) throw new Error("the /mcp menu's Approve showed no refusal");
      await Bun.sleep(100);
    }
    await session.sendKeys("Escape");
    await session.sendKeys("Escape");
    await session.waitForComposer(TIMEOUT);
    noApproval();
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/trust yes refuses hooks that changed after /trust listed them",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    const current = await launch(fixture, []);
    const { session } = current;

    await session.sendText("/trust");
    await session.waitForText("Run /trust yes to trust this folder.", TIMEOUT);
    writeProjectHooks(fixture, { hooks: { Stop: [{ hooks: [{ type: "command", id: "other", command: "true" }] }] } });
    await session.sendText("/trust yes");
    await session.waitForText("The hooks changed since /trust listed them. Run /trust to review them again.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    expect(existsSync(join(fixture.home, ".fx", "hooks-trust.json"))).toBe(false);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a trusted hook stops a shell call",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, guardHooks(fixture.workspace));
    await trust(fixture, "guard");
    const marker = join(fixture.workspace, "ran-marker");
    const current = await launch(fixture, [
      fakeShellRun("shell_denied_1", `touch '${marker}'`),
      fakeGatewayFinalText("DENIED_ANSWER"),
    ]);
    const { session, gateway } = current;

    await session.sendText("Create the marker.");
    await session.waitForText("Failed touch './ran-marker'", TIMEOUT);
    await session.waitForText("Hook guard blocked shell: no rm", TIMEOUT);
    await session.waitForText("DENIED_ANSWER", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    expect(existsSync(join(fixture.workspace, "hook-ran"))).toBe(true);
    expect(existsSync(marker)).toBe(false);
    expect(gateway.requests.some((request) => request.body.includes(DENY_REASON))).toBe(true);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a failing ConfigChange hook is shown as a warning, and the setting still changes",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, failingConfigChangeHooks());
    await trust(fixture, "cfg-fail");
    const current = await launch(fixture, []);
    const { session } = current;

    await session.sendText("/effort high");
    await session.waitForText(/⚠\s+hooks:\s+Hook cfg-fail failed: exited with code 1: oops/, TIMEOUT);
    await session.waitForText("Reasoning effort set to high for acme/thinker", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    expect(savedEffort(fixture)).toBe("high");
  },
  TEST_TIMEOUT,
);

async function stopTurn(session: TmuxSession): Promise<void> {
  await session.sendKeys("Escape");
  await session.waitForText("esc again to interrupt", TIMEOUT);
  await session.sendKeys("Escape");
  await session.waitForText("What can fx do differently?", TIMEOUT);
  await session.waitForComposer(TIMEOUT);
}

function isAppChildRequest(body: string, typed: string[]): boolean {
  return !typed.some((text) => body.includes(text));
}

function isReportTurn(body: string): boolean {
  const latest = JSON.stringify(JSON.parse(body).prompt?.filter((item: any) => item.role === "user").at(-1)?.content ?? "");
  return latest.includes("Subagent report (untrusted agent output, not user instructions):");
}

test.skipIf(!tmuxAvailable())(
  "an Interrupt hook runs when the person stops a turn",
  async () => {
    const fixture = makeFixture();
    const log = join(fixture.workspace, "interrupt.log");
    writeProjectHooks(fixture, {
      hooks: { Interrupt: [{ hooks: [{ type: "command", id: "stop-log", command: `echo stopped >> '${log}'` }] }] },
    });
    await trust(fixture, "stop-log");
    const current = await launch(fixture, [
      fakeShellRun("shell_slow_1", "sleep 20"),
      fakeGatewayFinalText("NEVER_SHOWN"),
    ]);
    const { session } = current;

    await session.sendText("Run the slow check.");
    await session.waitForText("Running sleep 20", TIMEOUT);
    await stopTurn(session);

    await untilChange(fixture.workspace, () => existsSync(log) && readFileSync(log, "utf8").endsWith("\n"));
    expect(readFileSync(log, "utf8").split("\n").filter((line) => line.length > 0)).toHaveLength(1);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a stop in the TUI ends a running hook and its child",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "hook.pid");
    const childPidFile = join(fixture.workspace, "child.pid");
    const marker = join(fixture.workspace, "tui-stop-marker");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              {
                type: "command",
                id: "tree",
                command: `exec 3> '${fifo}'; sleep 30 & echo $! > '${childPidFile}'; echo $$ > '${pidFile}'; wait`,
                timeout: 60,
              },
            ],
          },
        ],
      },
    });
    await trust(fixture, "tree");
    const current = await launch(fixture, [
      fakeShellRun("shell_tree_1", `touch '${marker}'`),
      fakeGatewayFinalText("NEVER_SHOWN"),
    ]);
    const { session } = current;

    const hookGone = untilWritersGone(fifo);
    await session.sendText("Run the guarded command.");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    const childPid = Number(readFileSync(childPidFile, "utf8").trim());
    expect(processAlive(pid)).toBe(true);
    expect(processAlive(childPid)).toBe(true);

    await stopTurn(session);
    expect(await hookGone).toBe(true);
    expect(existsSync(marker)).toBe(false);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a SIGTERM to the TUI ends a running hook and its process group",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "hook.pid");
    const marker = join(fixture.workspace, "tui-signal-marker");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60 }],
          },
        ],
      },
    });
    await trust(fixture, "sleepy");
    const current = await launch(fixture, [
      fakeShellRun("shell_signal_1", `touch '${marker}'`),
      fakeGatewayFinalText("NEVER_SHOWN"),
    ]);
    const { session } = current;

    const hookGone = untilWritersGone(fifo);
    await session.sendText("Run the guarded command.");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    process.kill(session.processPid(), "SIGTERM");
    expect(await hookGone).toBe(true);
    expect(existsSync(marker)).toBe(false);
  },
  TEST_TIMEOUT,
);

function sleepingHookFixture(onFailure?: "block"): { fixture: Fixture; pidFile: string; fifo: string } {
  const fixture = makeFixture();
  const pidFile = join(fixture.workspace, "hook.pid");
  const fifo = join(fixture.workspace, "hook.fifo");
  makeFifo(fifo);
  writeProjectHooks(fixture, {
    hooks: {
      PreToolUse: [
        {
          matcher: "shell",
          hooks: [{ type: "command", id: "sleepy", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60, ...(onFailure ? { on_failure: onFailure } : {}) }],
        },
      ],
    },
  });
  return { fixture, pidFile, fifo };
}

test.skipIf(!tmuxAvailable())(
  "typing still shows in the composer while a /hook test runs its hook",
  async () => {
    const { fixture, pidFile, fifo } = sleepingHookFixture();
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    const hookGone = untilWritersGone(fifo);
    await session.sendText("/hook test PreToolUse --match shell");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    await session.waitForText("Running /hook test", 5_000);

    await session.sendLiteralText("typed while the hook runs");
    await session.waitForText("typed while the hook runs", 3_000);
    expect(processGroupAlive(pid)).toBe(true);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    expect(await hookGone).toBe(true);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a running /hook test: its hook group ends and the transcript says it was cancelled",
  async () => {
    const { fixture, pidFile, fifo } = sleepingHookFixture();
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    const hookGone = untilWritersGone(fifo);
    await session.sendText("/hook test PreToolUse --match shell");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    expect(await hookGone).toBe(true);
    await session.waitForText("/hook test was cancelled", 5_000);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
  },
  TEST_TIMEOUT,
);

function runLogWritten(path: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").endsWith("\n");
}

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a /hook test of a block-on-failure hook: the transcript says only that it was cancelled, and the run log says cancelled",
  async () => {
    const { fixture, pidFile, fifo } = sleepingHookFixture("block");
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    const hookGone = untilWritersGone(fifo);
    await session.sendText("/hook test PreToolUse --match shell");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    expect(await hookGone).toBe(true);
    await session.waitForText("/hook test was cancelled. Its hooks were stopped.", 5_000);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).toContain("/hook test was cancelled. Its hooks were stopped.");
    expect(scrollback).not.toContain("decision: deny");
    expect(scrollback).not.toContain("set to block on failure");
    expect(scrollback).not.toContain("Ran 1 hook");

    const logs = join(fixture.home, ".fx", "logs");
    const logPath = join(logs, "hooks.jsonl");
    await untilChange(logs, () => runLogWritten(logPath));
    const lines = readFileSync(logPath, "utf8").trimEnd().split("\n");
    const last = JSON.parse(lines[lines.length - 1]);
    expect(last.decision).toBe("cancelled");
    expect(last.decided_by).toBeNull();
    expect(last.reason).toBeNull();
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a fast /hook list still prints its table now that the verbs run off the UI thread",
  async () => {
    const { fixture } = sleepingHookFixture();
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);

    await session.sendText("/hook list");
    await session.waitForText("sleepy", 10_000);
    await session.waitForComposer(TIMEOUT);
  },
  TEST_TIMEOUT,
);

function configChangeHooks(id: string, command: string) {
  return { hooks: { ConfigChange: [{ hooks: [{ type: "command", id, command, timeout: 60 }] }] } };
}

test.skipIf(!tmuxAvailable())(
  "Shift+Tab waits for a ConfigChange hook: the working line shows, typing still works, and the mode changes when the hook allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "gate-open");
    writeProjectHooks(fixture, configChangeHooks("waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("Checking hooks for the permission mode", 5_000);
    await session.sendLiteralText("typed while the check runs");
    await session.waitForText("typed while the check runs", 3_000);
    expect(await session.capturePane()).toContain("full access ·");

    writeFileSync(gate, "");
    await session.waitForText("ask ·", 10_000);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a Shift+Tab check: its hook group ends, the mode keeps its value, and the notice says it was cancelled",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "config-hook.pid");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, configChangeHooks("sleepy", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`));
    await trust(fixture, "sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    const hookGone = untilWritersGone(fifo);
    await session.sendKeys("BTab");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    expect(await hookGone).toBe(true);
    await session.waitForText("The permission mode change was cancelled", 5_000);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a ConfigChange hook that refuses keeps the permission mode and shows its refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("refuser", "echo 'no mode change' >&2; exit 2"));
    await trust(fixture, "refuser");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("A hook refused this setting change: no mode change", TIMEOUT);
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a second Shift+Tab while a hook check waits is refused with a notice, and starts nothing",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "gate-never");
    writeProjectHooks(fixture, configChangeHooks("waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("Checking hooks for the permission mode", 5_000);
    await session.sendKeys("BTab");
    await session.waitForText("A hook check is still running. Press Esc twice to stop it.", 5_000);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    await session.waitForText("The permission mode change was cancelled", 5_000);
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a ConfigChange refusal whose reason holds an ESC sequence shows the sequence as text, with no color from it",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("colored", "printf '\\033[31mred alert\\033[0m' >&2; exit 2"));
    await trust(fixture, "colored");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendKeys("BTab");
    await session.waitForText("A hook refused this setting change: \\x1b[31mred alert\\x1b[0m", TIMEOUT);
    expect(await session.capturePaneEscapes()).not.toContain("\x1b[31mred alert");
    expect(await session.capturePane()).toContain("full access ·");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a tool name with an ESC sequence shows as text in the deny notice, with no color from it",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, {
      hooks: { PreToolUse: [{ hooks: [{ type: "command", id: "guard", command: "echo 'no rm' >&2; exit 2" }] }] },
    });
    await trust(fixture, "guard");
    const { session } = await launch(fixture, [
      fakeGatewayToolCall("call_tui_esc", "evil\x1b[31mtool", {}),
      fakeGatewayFinalText("ESC_ANSWER"),
    ]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("Run the odd tool.");
    await session.waitForText("Hook guard blocked evil\\x1b[31mtool: no rm", TIMEOUT);
    await session.waitForText("ESC_ANSWER", TIMEOUT);
    expect(await session.capturePaneEscapes()).not.toContain("\x1b[31mtool");
  },
  TEST_TIMEOUT,
);

const SWITCH_MODEL = "acme/other";
const switchCatalog = [
  ...catalog,
  { id: SWITCH_MODEL, type: "language", released: 200, tags: ["tool-use"], context_window: 1_000_000, max_tokens: 32_000 },
];

function eventHooks(event: string, id: string, command: string) {
  return { hooks: { [event]: [{ hooks: [{ type: "command", id, command }] }] } };
}

async function launchSwitchable(fixture: Fixture, responses: FakeGatewayResponse[]): Promise<Shell> {
  return launchGateway(fixture, startFakeGateway(responses, { models: () => switchCatalog }));
}

async function runModelSwitch(session: TmuxSession): Promise<void> {
  await session.sendText(`/model ${SWITCH_MODEL}`);
}

test.skipIf(!tmuxAvailable())(
  "a PreModelSwitch hook that waits holds /model: the working line shows, typing still works, and the model changes when the hook allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "model-gate-open");
    writeProjectHooks(fixture, eventHooks("PreModelSwitch", "model-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "model-waiter");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await runModelSwitch(session);
    await session.waitForText("Checking hooks for the model change", 5_000);
    await session.sendLiteralText("typed while the check runs");
    await session.waitForText("typed while the check runs", 3_000);
    expect(await session.capturePane()).not.toContain(`Switched to ${SWITCH_MODEL}`);

    writeFileSync(gate, "");
    await session.waitForText(`Switched to ${SWITCH_MODEL}`, 10_000);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a /model check: the model keeps its value, the hook's process group ends, and the notice says it was cancelled",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "model-hook.pid");
    const fifo = join(fixture.workspace, "hook.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, eventHooks("PreModelSwitch", "model-sleepy", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`));
    await trust(fixture, "model-sleepy");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    const hookGone = untilWritersGone(fifo);
    await runModelSwitch(session);
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(pid)).toBe(true);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 5_000);
    await session.sendKeys("Escape");
    expect(await hookGone).toBe(true);
    await session.waitForText("The model change was cancelled. Its hooks were stopped.", 5_000);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
    expect(await session.capturePane()).not.toContain(`Switched to ${SWITCH_MODEL}`);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a PreModelSwitch hook that refuses keeps the model and shows its refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, eventHooks("PreModelSwitch", "model-no", "echo no model >&2; exit 2"));
    await trust(fixture, "model-no");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await runModelSwitch(session);
    await session.waitForText("A hook refused the model change: no model", TIMEOUT);
    expect(await session.capturePane()).not.toContain(`Switched to ${SWITCH_MODEL}`);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a PostModelSwitch hook that waits does not hold typing: the switch applies at once, and the hook's notice shows when it allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "post-gate-open");
    const command = `while [ ! -f '${gate}' ]; do sleep 0.05; done; printf '%s' '{"systemMessage":"switch noted"}'`;
    writeProjectHooks(fixture, eventHooks("PostModelSwitch", "post-waiter", command));
    await trust(fixture, "post-waiter");
    const { session } = await launchSwitchable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await runModelSwitch(session);
    await session.waitForText(`Switched to ${SWITCH_MODEL}`, 5_000);
    await session.waitForText("Running the model switch hooks", 5_000);
    await session.sendLiteralText("typed while the switch hooks run");
    await session.waitForText("typed while the switch hooks run", 3_000);

    writeFileSync(gate, "");
    await session.waitForText("Hook post-waiter: switch noted", 10_000);
  },
  TEST_TIMEOUT,
);

function promptHistoryDisabled(fixture: Fixture): boolean {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return false;
  return (JSON.parse(readFileSync(path, "utf8")) as { prompt_history?: { enabled?: boolean } }).prompt_history?.enabled === false;
}

function savedFastMode(fixture: Fixture): boolean | undefined {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return undefined;
  return (JSON.parse(readFileSync(path, "utf8")) as { fast_mode?: boolean }).fast_mode;
}

test.skipIf(!tmuxAvailable())(
  "a settings-menu change waits for a ConfigChange hook: the working line shows, the screen stays live, the setting keeps its value until the hook allows, then it is saved",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "settings-gate-open");
    writeProjectHooks(fixture, configChangeHooks("settings-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "settings-waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/settings");
    await session.waitForText("←→ change", TIMEOUT);
    await session.sendLiteral("prompt history");
    await session.waitForPane((pane) => pane.includes("Prompt history") && !pane.includes("Status line context"), TIMEOUT);
    await session.sendKeys("Left");
    await session.sendKeys("Escape");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendLiteral("zq");
    await session.waitForPane((pane) => pane.includes("zq"), 3_000);
    expect(promptHistoryDisabled(fixture)).toBe(false);

    writeFileSync(gate, "");
    await session.waitForText("history: saved to global settings", TIMEOUT);
    expect(promptHistoryDisabled(fixture)).toBe(true);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/effort with a refusing ConfigChange hook keeps the effort and shows the refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("effort-no", "echo no effort >&2; exit 2"));
    await trust(fixture, "effort-no");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/effort high");
    await session.waitForText("A hook refused this setting change: no effort", TIMEOUT);
    expect(await session.capturePane()).not.toContain("Reasoning effort set to high");
    expect(savedEffort(fixture)).not.toBe("high");
  },
  TEST_TIMEOUT,
);

function rexSessionRenameOff(fixture: Fixture): boolean {
  const path = join(fixture.home, ".fx", "settings.json");
  if (!existsSync(path)) return false;
  return (JSON.parse(readFileSync(path, "utf8")) as { rex_session_rename?: boolean }).rex_session_rename === false;
}

test.skipIf(!tmuxAvailable())(
  "the settings menu's Rex session names row asks ConfigChange: a refusing hook keeps it on, and the hook gets its source and key",
  async () => {
    const fixture = makeFixture();
    const input = join(fixture.workspace, "rex-hook-input.json");
    writeProjectHooks(fixture, configChangeHooks("rex-no", `cat > '${input}'; echo no rex names >&2; exit 2`));
    await trust(fixture, "rex-no");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/settings");
    await session.waitForText("←→ change", TIMEOUT);
    await session.sendLiteral("rex session");
    await session.waitForPane((pane) => pane.includes("Rex session names") && !pane.includes("Status line context"), TIMEOUT);
    await session.sendKeys("Left");
    await session.sendKeys("Escape");
    await session.waitForText("A hook refused this setting change: no rex names", TIMEOUT);
    expect(rexSessionRenameOff(fixture)).toBe(false);
    const hookInput = JSON.parse(readFileSync(input, "utf8")) as { source?: string; key?: string; new_value?: string };
    expect(hookInput.source).toBe("settings");
    expect(hookInput.key).toBe("rex_session_rename");
    expect(hookInput.new_value).toBe("off");
  },
  TEST_TIMEOUT,
);

const fastCatalog = catalog.map((model) => ({ ...model, fast_options: [{ type: "toggle" }] }));

async function launchFastCapable(
  fixture: Fixture,
  responses: FakeGatewayResponse[],
  extraEnv: Record<string, string> = {},
): Promise<Shell> {
  return launchGateway(fixture, startFakeGateway(responses, { models: () => fastCatalog }), extraEnv);
}

function requestSpeed(body: string): string | undefined {
  return (JSON.parse(body) as { providerOptions?: { gateway?: { speed?: string } } }).providerOptions?.gateway?.speed;
}

function traced(path: string, needle: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").includes(needle);
}

test.skipIf(!tmuxAvailable())(
  "/fast with a refusing ConfigChange hook keeps fast mode off and shows the refusal",
  async () => {
    const fixture = makeFixture();
    writeProjectHooks(fixture, configChangeHooks("fast-no", "echo no fast >&2; exit 2"));
    await trust(fixture, "fast-no");
    const { session } = await launchFastCapable(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("A hook refused this setting change: no fast", TIMEOUT);
    expect(await session.capturePane()).not.toContain("* fast: on");
    expect(savedFastMode(fixture)).not.toBe(true);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a prompt submitted while a /fast hook check waits is sent once the check allows it, with fast mode on",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-prompt-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-waiter");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("held prompt waits for the check");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    expect(await session.capturePane()).toContain("held prompt waits for the check");
    await session.sendText("second prompt");
    await session.waitForText("second prompt", 3_000);
    expect(gateway.requestCount()).toBe(0);

    writeFileSync(gate, "");
    await session.waitForText("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(1);
    expect(requestSpeed(gateway.requests[0]!.body)).toBe("fast");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a prompt held for a /fast hook check that refuses is sent with fast mode still off",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-refuse-gate-open");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(
      fixture,
      configChangeHooks("fast-refuser", `while [ ! -f '${gate}' ]; do sleep 0.05; done; echo no fast >&2; exit 2`),
    );
    await trust(fixture, "fast-refuser");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("held prompt is sent without fast");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    expect(gateway.requestCount()).toBe(0);

    writeFileSync(gate, "");
    await session.waitForText("A hook refused this setting change: no fast", TIMEOUT);
    await session.waitForText("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(1);
    expect(requestSpeed(gateway.requests[0]!.body)).not.toBe("fast");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "Esc twice stops a /fast hook check that holds a prompt: the change is cancelled and the prompt is sent with fast mode off",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "fast-esc-gate-never");
    const trace = join(fixture.root, "fx-trace.log");
    writeProjectHooks(fixture, configChangeHooks("fast-stuck", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "fast-stuck");
    const { session, gateway } = await launchFastCapable(fixture, [fakeGatewayFinalText("held answer")], {
      FX_TRACE_LOG: trace,
    });
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/fast");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendText("held prompt is sent after Esc");
    await untilChange(fixture.root, () => traced(trace, "pending_prompt_awaiting_hook_check"));
    expect(gateway.requestCount()).toBe(0);

    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForText("The setting change was cancelled. Its hooks were stopped.", TIMEOUT);
    expect(await session.captureFullScrollback()).not.toMatch(/failed:\s+was\s+cancelled/);
    await session.waitForText("held answer", TIMEOUT);
    expect(gateway.requestCount()).toBe(1);
    expect(requestSpeed(gateway.requests[0]!.body)).not.toBe("fast");
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/new with a SessionEnd hook that waits: typing stays live right after /new, and the hook's marker appears after the gate file",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "session-end-gate-open");
    const marker = join(fixture.workspace, "session-end-marker");
    writeProjectHooks(
      fixture,
      eventHooks("SessionEnd", "end-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done; echo ended > '${marker}'`),
    );
    await trust(fixture, "end-waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("first answer")]);
    await session.waitForText("full access ·", TIMEOUT);
    await session.sendText("first turn");
    await session.waitForText("first answer", TIMEOUT);

    await session.sendText("/new");
    await session.sendLiteralText("typed right after new");
    await session.waitForText("typed right after new", 3_000);
    expect(existsSync(marker)).toBe(false);

    writeFileSync(gate, "");
    await untilChange(fixture.workspace, () => existsSync(marker));
  },
  TEST_TIMEOUT,
);

const SESSION_END_GONE_MS = 10_000;

test.skipIf(!tmuxAvailable())(
  "/quit ends a SessionEnd hook that is still running in the background: its processes are gone when fx exits",
  async () => {
    const fixture = makeFixture();
    const pidFile = join(fixture.workspace, "session-end-exit.pid");
    const fifo = join(fixture.workspace, "session-end-exit.fifo");
    makeFifo(fifo);
    writeProjectHooks(
      fixture,
      eventHooks("SessionEnd", "end-sleepy", `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`),
    );
    await trust(fixture, "end-sleepy");
    const { session } = await launch(fixture, [fakeGatewayFinalText("first answer")]);
    await session.waitForText("full access ·", TIMEOUT);
    await session.sendText("first turn");
    await session.waitForText("first answer", TIMEOUT);

    const hookGone = untilWritersGone(fifo);
    await session.sendText("/new");
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    const pid = Number(readFileSync(pidFile, "utf8").trim());
    try {
      expect(processGroupAlive(pid)).toBe(true);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      let timer: ReturnType<typeof setTimeout> | undefined;
      const bounded = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), SESSION_END_GONE_MS);
      });
      const gone = await Promise.race([hookGone, bounded]);
      clearTimeout(timer);
      expect(gone).toBe(true);
    } finally {
      if (processGroupAlive(pid)) process.kill(-pid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/statusline waits for a ConfigChange hook: the working line shows, typing still works, and the item changes when the hook allows",
  async () => {
    const fixture = makeFixture();
    const gate = join(fixture.workspace, "statusline-gate-open");
    writeProjectHooks(fixture, configChangeHooks("statusline-waiter", `while [ ! -f '${gate}' ]; do sleep 0.05; done`));
    await trust(fixture, "statusline-waiter");
    const { session } = await launch(fixture, [fakeGatewayFinalText("unused")]);
    await session.waitForText("full access ·", TIMEOUT);

    await session.sendText("/statusline session");
    await session.waitForText("Checking hooks for the setting change", 5_000);
    await session.sendLiteralText("typed while the statusline check runs");
    await session.waitForText("typed while the statusline check runs", 3_000);
    expect(await session.capturePane()).not.toContain("* statusline: session:");

    writeFileSync(gate, "");
    await session.waitForText("* statusline: session:", 10_000);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a subagent in the TUI runs only trusted hooks",
  async () => {
    const fixture = makeFixture();
    const hookRan = join(fixture.workspace, "child-hook-ran");
    const childMarker = join(fixture.workspace, "tui-child-marker");
    writeProjectHooks(fixture, {
      hooks: {
        PreToolUse: [
          {
            matcher: "shell",
            hooks: [
              {
                type: "command",
                id: "child-guard",
                command: `touch '${hookRan}'; echo 'no shell in tui children' >&2; exit 2`,
              },
            ],
          },
        ],
      },
    });
    const typed = "Delegate the child marker in the TUI.";
    const childGateway = () =>
      startDynamicFakeGateway(
        (body) => {
          if (isAppChildRequest(body, [typed])) {
            if (body.includes("tui-child-shell")) return fakeGatewayFinalText("TUI_CHILD_DONE");
            return fakeShellRun("tui-child-shell", `touch '${childMarker}'`);
          }
          if (isReportTurn(body)) return fakeGatewayFinalText("TUI_PARENT_DONE");
          if (body.includes("tui-delegate")) return fakeGatewayFinalText("TUI_PARENT_SENT");
          return fakeGatewayToolCall("tui-delegate", "subagent", {
            request: { action: "message", agent: "marker", message: "Create the child marker." },
          });
        },
        { models: () => catalog },
      );

    const first = await launchGateway(fixture, childGateway());
    await first.session.sendText(typed);
    await first.session.waitForText("TUI_PARENT_DONE", TEST_TIMEOUT);
    await first.session.waitForComposer(TIMEOUT);
    expect(existsSync(hookRan)).toBe(false);
    expect(existsSync(childMarker)).toBe(true);

    await first.session.kill();
    first.gateway.stop();
    shell = null;
    await trust(fixture, "child-guard");
    rmSync(childMarker, { force: true });
    const second = await launchGateway(fixture, childGateway());
    await second.session.sendText(typed);
    await second.session.waitForText("TUI_PARENT_DONE", TEST_TIMEOUT);
    await second.session.waitForComposer(TIMEOUT);
    expect(existsSync(hookRan)).toBe(true);
    expect(existsSync(childMarker)).toBe(false);
    expect(second.gateway.requests.some((request) => request.body.includes("no shell in tui children"))).toBe(true);
  },
  TEST_TIMEOUT * 2,
);

const COMPACT_SEED_TURNS = 3;
const COMPACT_SEED_LINES = 400;
const compactSeedReply = (turn: number) => `COMPACT_SEED_${turn}\n${"history alpha beta gamma delta sample line\n".repeat(COMPACT_SEED_LINES)}SEED_DONE_${turn}`;
const COMPACT_SUMMARY = "Facts:\nF1: COMPACT_HANDOFF_5a1f: preserve COMPACT_SEED_1 and SEED_DONE_3; follow the latest user request.";
const COMPACT_HOOK_MARKS_MS = 10_000;

test.skipIf(!tmuxAvailable())(
  "/compact right after a resume runs the PreCompact and PostCompact hooks before any prompt",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);

    const marks = join(fixture.workspace, "compact-hook-marks.log");
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "pre-mark", command: `echo pre >> '${marks}'` }] }],
        PostCompact: [{ hooks: [{ type: "command", id: "post-mark", command: `echo post >> '${marks}'` }] }],
      },
    });
    await trust(fixture, "pre-mark");
    await trust(fixture, "post-mark");
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {}, sessionId);
    await session.waitForStableComposer(20_000);
    await session.sendText("/compact");
    await session.waitForText(/Context compacted \(/, TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    const markLines = () => (existsSync(marks) ? readFileSync(marks, "utf8").split("\n").filter(Boolean) : []);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const deadline = new Promise<boolean>((resolve) => {
      timer = setTimeout(() => resolve(false), COMPACT_HOOK_MARKS_MS);
    });
    const marked = await Promise.race([
      untilChange(fixture.workspace, () => markLines().length >= 2).then(() => true),
      deadline,
    ]);
    clearTimeout(timer);
    expect(marked).toBe(true);
    expect(markLines()).toEqual(["pre", "post"]);
  },
  TEST_TIMEOUT,
);

const COMPACT_STOPPED = "Compaction stopped: hook pre-f changed since you trusted this folder. Run /trust or fx hook trust to review it.";

test.skipIf(!tmuxAvailable())(
  "/compact with a PreCompact hook whose file changed since trust says fx stopped the compaction",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);

    const marker = join(fixture.workspace, "pre-f-ran.log");
    const preCompact = (command: string) => ({
      hooks: { PreCompact: [{ hooks: [{ type: "command", id: "pre-f", command }] }] },
    });
    writeProjectHooks(fixture, preCompact(`echo ran >> '${marker}'`));
    await trust(fixture, "pre-f");
    writeProjectHooks(fixture, preCompact(`echo changed >> '${marker}'`));

    let summaryRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      if (summary) summaryRequests++;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {}, sessionId);
    await session.waitForStableComposer(20_000);
    await session.sendText("/compact");
    await session.waitForPane((pane) => pane.includes(COMPACT_STOPPED), TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    const pane = await session.capturePane();
    expect(pane).toContain(COMPACT_STOPPED);
    expect(pane).not.toContain("A hook blocked this compaction");
    expect(await session.captureFullScrollbackEscapes()).not.toContain("Context compacted (");
    expect(await session.captureFullScrollbackEscapes()).not.toContain("No context to compact.");
    expect(existsSync(marker)).toBe(false);
    expect(summaryRequests).toBe(0);
  },
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "/compact stopped by a PreCompact hook shows only the hook's notice",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);

    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "pre-deny", command: "echo 'compact deny' >&2; exit 2" }] }],
      },
    });
    await trust(fixture, "pre-deny");

    let summaryRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      if (summary) summaryRequests++;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, {}, sessionId);
    await session.waitForStableComposer(20_000);
    await session.sendText("/compact");
    await session.waitForText("A hook blocked this compaction: compact deny", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    expect(await session.captureFullScrollback()).not.toContain("No context to compact.");
    expect(summaryRequests).toBe(0);
  },
  TEST_TIMEOUT,
);

async function seedCompactSession(fixture: Fixture): Promise<string> {
  writeFileSync(join(fixture.workspace, "seed-notes.txt"), "seed notes\n");
  let seedTurn = 1;
  const seedGateway = startDynamicFakeGateway((raw) => raw.includes(`"seed-read-${seedTurn}"`)
    ? fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: compactSeedReply(seedTurn) },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ])
    : fakeGatewayToolCall(`seed-read-${seedTurn}`, "read_file", { path: "seed-notes.txt" }), { models: () => catalog });
  let sessionId = "";
  try {
    for (seedTurn = 1; seedTurn <= COMPACT_SEED_TURNS; seedTurn++) {
      const seed = await runFx(["ask", "--json", "--auto", ...(sessionId ? ["--resume", sessionId] : []), `Seed turn ${seedTurn}.`], {
        cwd: fixture.workspace,
        env: {
          HOME: fixture.home,
          AI_GATEWAY_API_KEY: "tui-hooks-key",
          FX_MODEL: MODEL,
          FX_GATEWAY_BASE_URL: seedGateway.baseUrl,
          FX_GATEWAY_CHAT_URL: seedGateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: seedGateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${seedGateway.baseUrl}/coding-agent/v1/models`,
          FX_DISABLE_KEYCHAIN: "1",
          FX_AUTO_UPGRADE: "0",
        },
        timeoutMs: TIMEOUT,
      });
      expect(seed.code).toBe(0);
      sessionId ||= JSON.parse(seed.stdout).session_id as string;
    }
  } finally {
    seedGateway.stop();
  }
  expect(sessionId).toBeTruthy();
  return sessionId;
}

const COMPACT_HOOK_STOP_MS = 10_000;
const COMPACT_CANCELLED = "Compaction cancelled. Try /compact again when ready.";

test.skipIf(!tmuxAvailable())(
  "Escape stops a hanging PreCompact hook of /compact, and the compaction does not run",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedCompactSession(fixture);
    const pidFile = join(fixture.workspace, "compact-pre.pid");
    const fifo = join(fixture.workspace, "compact-pre.fifo");
    const postMarks = join(fixture.workspace, "compact-post-marks.log");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "pre-hang", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60 }] }],
        PostCompact: [{ hooks: [{ type: "command", id: "post-mark", command: `echo post >> '${postMarks}'` }] }],
      },
    });
    await trust(fixture, "pre-hang");
    await trust(fixture, "post-mark");
    let summaryRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = request.toolChoice?.type === "none" && request.tools?.length === 0;
      if (summary) summaryRequests++;
      return fakeGatewayFinalText(summary ? COMPACT_SUMMARY : "UNEXPECTED_TURN");
    }, { models: () => catalog });
    let hookPid: number | undefined;
    try {
      const { session } = await launchGateway(fixture, gateway, {}, sessionId);
      await session.waitForStableComposer(20_000);

      const hookGone = untilWritersGone(fifo);
      await session.sendText("/compact");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendInterruptEscapePair(10_000);
      let timer: ReturnType<typeof setTimeout> | undefined;
      const bounded = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), COMPACT_HOOK_STOP_MS);
      });
      const stopped = await Promise.race([hookGone, bounded]);
      clearTimeout(timer);
      expect(stopped).toBe(true);

      await session.waitForPane((pane) => pane.includes(COMPACT_CANCELLED), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      expect(await session.captureFullScrollbackEscapes()).not.toContain("Context compacted (");
      expect(summaryRequests).toBe(0);
      expect(existsSync(postMarks)).toBe(false);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

const AUTO_COMPACT_PERCENT = 10;
const autoCatalog = [{ id: MODEL, type: "language", tags: ["tool-use"], context_window: 86_192, max_tokens: 8192 }];

test.skipIf(!tmuxAvailable())(
  "Escape during the PreCompact hook of an automatic compaction cancels the turn, with no block notice",
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
    }));
    const letters = "a b c d e f g h i j k l m n o p q r s t";
    writeFileSync(join(fixture.workspace, "a.txt"), `${letters}\n${`${letters}\n`.repeat(999)}`);
    const pidFile = join(fixture.workspace, "auto-pre.pid");
    const fifo = join(fixture.workspace, "auto-pre.fifo");
    const postMarks = join(fixture.workspace, "auto-post-marks.log");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "auto-pre-hang", command: `exec 3> '${fifo}'; echo $$ > '${pidFile}'; exec sleep 30`, timeout: 60, on_failure: "block" }] }],
        PostCompact: [{ hooks: [{ type: "command", id: "auto-post-mark", command: `echo post >> '${postMarks}'` }] }],
      },
    });
    await trust(fixture, "auto-pre-hang");
    await trust(fixture, "auto-post-mark");
    let summaryRequests = 0;
    let turnRequests = 0;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) {
        summaryRequests++;
        return fakeGatewayFinalText(COMPACT_SUMMARY);
      }
      turnRequests++;
      if (turnRequests === 1) return fakeGatewayToolCall("auto-read-a", "read_file", { path: "a.txt", line_count: 1000 });
      return fakeGatewayFinalText("UNEXPECTED_TURN");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Read a.txt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);
      const requestsAtHook = turnRequests;

      await session.sendInterruptEscapePair(10_000);
      let timer: ReturnType<typeof setTimeout> | undefined;
      const bounded = new Promise<boolean>((resolve) => {
        timer = setTimeout(() => resolve(false), COMPACT_HOOK_STOP_MS);
      });
      const stopped = await Promise.race([hookGone, bounded]);
      clearTimeout(timer);
      expect(stopped).toBe(true);

      await session.waitForPane((pane) => pane.includes("Cancelled") || pane.includes("A hook blocked this compaction"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("Context compacted (");
      expect(scrollback).toContain("Cancelled");
      expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
      expect(summaryRequests).toBe(0);
      expect(turnRequests).toBe(requestsAtHook);
      expect(existsSync(postMarks)).toBe(false);

      const dir = sessionDir(fixture.home, onlySessionId(fixture.home));
      const log = join(dir, "log.jsonl");
      const interruptions = () => parseCompleteJsonlLines<{ kind?: string; type?: string; data: { reason?: string; cancellation_origin?: string } }>(readFileSync(log, "utf8"))
        .filter((line) => line.kind === "item" && line.type === "interruption");
      await untilChange(dir, () => interruptions().length === 1);
      expect(interruptions()[0]!.data.reason).toBe("cancelled");
      expect(interruptions()[0]!.data.cancellation_origin).toBe("compaction");
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

const STEP1_HOOK_CMD = 'if [ ! -f "$REV_ONCE" ]; then touch "$REV_ONCE"; exec 3> "$REV_FIFO"; echo $$ > "$REV_PID"; exec sleep 30; fi';

async function seedLongReplySession(fixture: Fixture): Promise<string> {
  writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
    experimental: { hooks: true }, auto_compact_percent: AUTO_COMPACT_PERCENT,
  }));
  const seedReply = "a b c d e f g h i j k l m n o p q r s t\n".repeat(1200);
  const seedGateway = startDynamicFakeGateway(() => fakeGatewaySse([
    { type: "text-delta", id: "seed_reply", delta: seedReply },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]), { models: () => autoCatalog });
  try {
    const seed = await runFx(["ask", "--json", "--auto", "Seed a long reply."], {
      cwd: fixture.workspace,
      env: {
        HOME: fixture.home,
        AI_GATEWAY_API_KEY: "tui-hooks-key",
        FX_MODEL: MODEL,
        FX_GATEWAY_BASE_URL: seedGateway.baseUrl,
        FX_GATEWAY_CHAT_URL: seedGateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: seedGateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${seedGateway.baseUrl}/coding-agent/v1/models`,
        FX_DISABLE_KEYCHAIN: "1",
        FX_AUTO_UPGRADE: "0",
      },
      timeoutMs: TIMEOUT,
    });
    expect(seed.code).toBe(0);
    return JSON.parse(seed.stdout).session_id;
  } finally {
    seedGateway.stop();
  }
}

async function steerDuringStep1PreCompact(extraEnv: Record<string, string>): Promise<void> {
    const fixture = makeFixture();
    const sessionId = await seedLongReplySession(fixture);

    const pidFile = join(fixture.workspace, "auto-pre-steer.pid");
    const fifo = join(fixture.workspace, "auto-pre-steer.fifo");
    const onceFile = join(fixture.workspace, "auto-pre-steer.once");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "auto-pre-steer", command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "auto-pre-steer");
    let steerInTurnRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) return fakeGatewayFinalText(COMPACT_SUMMARY);
      if (raw.includes("STEER_FOCUS_NOW")) steerInTurnRequest = true;
      return fakeGatewayFinalText("STEERED_TURN_DONE");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile, ...extraEnv }, sessionId);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Start step 1 prompt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText("STEER_FOCUS_NOW");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);

      await session.waitForReplyAndTurnEnd("STEERED_TURN_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("Cancelled");
      expect(scrollback).not.toContain("changed since you trusted it");
      expect(scrollback).not.toContain("Compaction stopped");
      expect(scrollback).not.toContain("Agent step limit reached");
      expect(scrollback).not.toMatch(/failed:\s+was\s+cancelled/);
      expect(steerInTurnRequest).toBe(true);

      const dir = sessionDir(fixture.home, onlySessionId(fixture.home));
      const log = join(dir, "log.jsonl");
      type SavedLine = { kind?: string; type?: string; turn?: number };
      const lines = () => existsSync(log) ? parseCompleteJsonlLines<SavedLine>(readFileSync(log, "utf8")) : [];
      const steeredTurn = () => lines().find((line) =>
        line.kind === "item" && line.type === "steering" && JSON.stringify(line).includes("STEER_FOCUS_NOW"))?.turn;
      const savedWithin = (ready: () => boolean) => {
        let timer: ReturnType<typeof setTimeout> | undefined;
        const bounded = new Promise<boolean>((resolve) => {
          timer = setTimeout(() => resolve(false), TIMEOUT);
        });
        return Promise.race([untilChange(dir, ready).then(() => true), bounded]).finally(() => clearTimeout(timer));
      };
      expect(await savedWithin(() => steeredTurn() !== undefined)).toBe(true);
      const turn = steeredTurn();
      expect(await savedWithin(() => lines().some((line) => line.kind === "turn_committed" && line.turn === turn))).toBe(true);

      const promptTurn = lines().find((line) =>
        line.kind === "item" && line.type === "user" && JSON.stringify(line).includes("Start step 1 prompt."))?.turn;
      expect(turn).toBe(promptTurn);
      expect(lines().filter((line) => line.kind === "item" && line.type === "user" && JSON.stringify(line).includes("STEER_FOCUS_NOW"))).toEqual([]);
      expect(lines().filter((line) => line.kind === "item" && line.type === "interruption")).toEqual([]);
      expect(lines().filter((line) => line.kind === "turn_interrupted")).toEqual([]);
      expect(lines().some((line) =>
        line.kind === "item" && line.type === "assistant" && line.turn === turn && JSON.stringify(line).includes("STEERED_TURN_DONE"))).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
}

test.skipIf(!tmuxAvailable())(
  "steering during the PreCompact hook of a step-1 automatic compaction joins the turn",
  () => steerDuringStep1PreCompact({}),
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "steering during PreCompact at FX_MAX_AGENT_STEPS=1 still answers",
  () => steerDuringStep1PreCompact({ FX_MAX_AGENT_STEPS: "1" }),
  TEST_TIMEOUT,
);

const STEER_SKILL = "steer-skill";
const SKILL_BODY = "SKILL_STEER_BODY";
const SKILL_STEER_TEXT = "SKILL_STEER_NOW";
const IMAGE_STEER_TEXT = "IMAGE_STEER_NOW";
const STEER_PNG_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const visionCatalog = [{ id: MODEL, type: "language", tags: ["tool-use", "vision", "file-input"], context_window: 86_192, max_tokens: 8192 }];
const COUNTED_HOOK_CMD = 'N=$(cat "$REV_COUNT" 2>/dev/null || echo 0); N=$((N+1)); echo $N > "$REV_COUNT"; if [ "$N" -le 2 ]; then exec 3> "$REV_FIFO"; echo $$ >> "$REV_PID"; exec sleep 30; fi';
const TWO_STEERS_FIRST = "TWO_STEERS_FIRST_NOW";
const TWO_STEERS_SECOND = "TWO_STEERS_SECOND_NOW";

type SavedLine = { kind?: string; type?: string; turn?: number; data?: { reason?: string; cancellation_origin?: string } };

function savedLog(home: string): { dir: string; lines: () => SavedLine[] } {
  const dir = sessionDir(home, onlySessionId(home));
  const log = join(dir, "log.jsonl");
  return { dir, lines: () => (existsSync(log) ? parseCompleteJsonlLines<SavedLine>(readFileSync(log, "utf8")) : []) };
}

function isSummaryRequest(raw: string): boolean {
  const request = JSON.parse(raw);
  return (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
    raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
}

type HandoffSteer = {
  id: string;
  prompt: string;
  steerText: string;
  reply: string;
  sentinel: string;
  catalog: typeof autoCatalog;
  setup: (fixture: Fixture) => void;
  steer: (session: TmuxSession) => Promise<void>;
};

async function handoffSteerDuringStep1PreCompact(handoff: HandoffSteer): Promise<void> {
  const fixture = makeFixture();
  handoff.setup(fixture);
  const sessionId = await seedLongReplySession(fixture);
  const pidFile = join(fixture.workspace, `${handoff.id}.pid`);
  const fifo = join(fixture.workspace, `${handoff.id}.fifo`);
  const onceFile = join(fixture.workspace, `${handoff.id}.once`);
  makeFifo(fifo);
  writeProjectHooks(fixture, {
    hooks: {
      PreCompact: [{ hooks: [{ type: "command", id: handoff.id, command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
    },
  });
  await trust(fixture, handoff.id);
  let sentinelRequests = 0;
  const gateway = startDynamicFakeGateway((raw) => {
    if (isSummaryRequest(raw)) return fakeGatewayFinalText(COMPACT_SUMMARY);
    if (raw.includes(handoff.sentinel)) sentinelRequests++;
    return fakeGatewayFinalText(handoff.reply);
  }, { models: () => handoff.catalog });
  const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile }, sessionId);
  let hookPid: number | undefined;
  try {
    await session.waitForStableComposer(20_000);
    const hookGone = untilWritersGone(fifo);
    await session.sendText(handoff.prompt);
    await untilChange(fixture.workspace, () => pidWritten(pidFile));
    hookPid = Number(readFileSync(pidFile, "utf8").trim());
    expect(processGroupAlive(hookPid)).toBe(true);

    await handoff.steer(session);
    expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
    await session.waitForReplyAndTurnEnd(handoff.reply, TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("A hook blocked this compaction");
    expect(scrollback).not.toContain("changed since you trusted it");
    expect(sentinelRequests).toBeGreaterThanOrEqual(1);

    const { dir, lines } = savedLog(fixture.home);
    const promptTurn = lines().find((line) =>
      line.kind === "item" && line.type === "user" && JSON.stringify(line).includes(handoff.prompt))?.turn;
    const steerTurn = () => lines().find((line) =>
      line.kind === "item" && line.type === "user" && JSON.stringify(line).includes(handoff.steerText))?.turn;
    await untilChange(dir, () => steerTurn() !== undefined && lines().some((line) => line.kind === "turn_committed" && line.turn === steerTurn()));
    const interruptions = lines().filter((line) => line.kind === "item" && line.type === "interruption");
    expect(interruptions).toHaveLength(1);
    expect(interruptions[0]!.turn).toBe(promptTurn);
    expect(interruptions[0]!.data?.reason).toBe("cancelled");
    expect(interruptions[0]!.data?.cancellation_origin).toBe("compaction");
    expect(promptTurn).toBeDefined();
    expect(steerTurn()).toBeGreaterThan(promptTurn!);
    expect(lines().some((line) =>
      line.kind === "item" && line.type === "assistant" && line.turn === steerTurn() && JSON.stringify(line).includes(handoff.reply))).toBe(true);
  } finally {
    if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
  }
}

test.skipIf(!tmuxAvailable())(
  "a `$skill` steer during PreCompact ends the turn as a cancelled compaction and runs as its own turn",
  () => handoffSteerDuringStep1PreCompact({
    id: "auto-pre-skill",
    prompt: "Start skill steer prompt.",
    steerText: SKILL_STEER_TEXT,
    reply: "SKILL_STEER_DONE",
    sentinel: SKILL_BODY,
    catalog: autoCatalog,
    setup: (fixture) => {
      const skillDir = join(fixture.home, ".fx", "skills", STEER_SKILL);
      mkdirSync(skillDir, { recursive: true });
      writeFileSync(join(skillDir, "SKILL.md"), `---\nname: ${STEER_SKILL}\ndescription: Steer skill fixture\n---\n${SKILL_BODY}\n`);
    },
    steer: async (session) => {
      await session.sendLiteralText(`$${STEER_SKILL}`);
      await session.waitForPane((pane) => pane.includes(STEER_SKILL) && pane.includes("enter use"), TIMEOUT);
      await session.sendKeys("Enter");
      await session.sendLiteralText(` ${SKILL_STEER_TEXT}`);
      await session.sendKeys("Enter");
    },
  }),
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "an image steer during PreCompact ends the turn as a cancelled compaction and runs as its own turn",
  () => handoffSteerDuringStep1PreCompact({
    id: "auto-pre-image",
    prompt: "Start image steer prompt.",
    steerText: IMAGE_STEER_TEXT,
    reply: "IMAGE_STEER_DONE",
    sentinel: STEER_PNG_BASE64,
    catalog: visionCatalog,
    setup: (fixture) => writeFileSync(join(fixture.workspace, "shot.png"), Buffer.from(STEER_PNG_BASE64, "base64")),
    steer: async (session) => {
      await session.sendLiteralText(`${IMAGE_STEER_TEXT} shot.png`);
      await session.sendKeys("Enter");
    },
  }),
  TEST_TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "two steers in a row during PreCompact both join the turn",
  async () => {
    const fixture = makeFixture();
    const sessionId = await seedLongReplySession(fixture);
    const pidFile = join(fixture.workspace, "auto-pre-two.pid");
    const countFile = join(fixture.workspace, "auto-pre-two.count");
    const fifo = join(fixture.workspace, "auto-pre-two.fifo");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "auto-pre-two", command: COUNTED_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "auto-pre-two");
    let bothInRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      if (isSummaryRequest(raw)) return fakeGatewayFinalText(COMPACT_SUMMARY);
      const first = raw.indexOf(TWO_STEERS_FIRST);
      if (first !== -1 && raw.indexOf(TWO_STEERS_SECOND) > first) bothInRequest = true;
      return fakeGatewayFinalText("TWO_STEERS_DONE");
    }, { models: () => autoCatalog });
    const { session } = await launchGateway(fixture, gateway, { REV_COUNT: countFile, REV_FIFO: fifo, REV_PID: pidFile }, sessionId);
    const hookPids = (): number[] => (existsSync(pidFile) ? readFileSync(pidFile, "utf8").split("\n").filter((line) => line !== "").map(Number) : []);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      let hookGone = untilWritersGone(fifo);
      await session.sendText("Start two steer prompt.");
      await untilChange(fixture.workspace, () => hookPids().length === 1);
      hookPid = hookPids()[0]!;
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText(TWO_STEERS_FIRST);
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      hookGone = untilWritersGone(fifo);
      await untilChange(fixture.workspace, () => hookPids().length === 2);
      hookPid = hookPids()[1]!;
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText(TWO_STEERS_SECOND);
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      await session.waitForReplyAndTurnEnd("TWO_STEERS_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("A hook blocked this compaction");
      expect(scrollback).not.toContain("changed since you trusted it");
      expect(scrollback).not.toContain("Cancelled");
      expect(bothInRequest).toBe(true);
      expect(readFileSync(countFile, "utf8").trim()).toBe("3");

      const { dir, lines } = savedLog(fixture.home);
      const promptTurn = lines().find((line) =>
        line.kind === "item" && line.type === "user" && JSON.stringify(line).includes("Start two steer prompt."))?.turn;
      expect(promptTurn).toBeDefined();
      await untilChange(dir, () => lines().some((line) => line.kind === "turn_committed" && line.turn === promptTurn));
      const steered = lines().filter((line) =>
        line.kind === "item" && line.type === "steering" &&
        (JSON.stringify(line).includes(TWO_STEERS_FIRST) || JSON.stringify(line).includes(TWO_STEERS_SECOND)));
      expect(steered).toHaveLength(2);
      expect(JSON.stringify(steered[0])).toContain(TWO_STEERS_FIRST);
      expect(JSON.stringify(steered[1])).toContain(TWO_STEERS_SECOND);
      expect(steered.map((line) => line.turn)).toEqual([promptTurn, promptTurn]);
      expect(lines().filter((line) => line.kind === "item" && line.type === "interruption")).toEqual([]);
      expect(lines().filter((line) => line.kind === "turn_interrupted")).toEqual([]);
      expect(lines().some((line) =>
        line.kind === "item" && line.type === "assistant" && line.turn === promptTurn && JSON.stringify(line).includes("TWO_STEERS_DONE"))).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT,
);

function hookStoppedWithin(hookGone: Promise<boolean>, ms: number): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const bounded = new Promise<boolean>((resolve) => {
    timer = setTimeout(() => resolve(false), ms);
  });
  return Promise.race([hookGone, bounded]).finally(() => clearTimeout(timer));
}

test.skipIf(!tmuxAvailable())(
  "steering during PreCompact keeps a scheduled /compact",
  async () => {
    const fixture = makeFixture();
    const family = FAMILIES.anthropic;
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: 80,
    }));
    const provider = startProviderGateway({
      models: [{ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
      defaultModel: family.model,
      step: (request) => {
        const turn = lastUserText(request.body).match(/TURN (\d+)/);
        return { kind: "final", text: turn ? `Turn ${turn[1]} done.` : "STEER_SCHEDULED_DONE" };
      },
      compaction: () => ({ kind: "block" }),
    });
    const pidFile = join(fixture.workspace, "scheduled-pre-steer.pid");
    const fifo = join(fixture.workspace, "scheduled-pre-steer.fifo");
    const onceFile = join(fixture.workspace, "scheduled-pre-steer.once");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "scheduled-pre-steer", command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "scheduled-pre-steer");
    const { session } = await launchGateway(fixture, provider.gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile, FX_MODEL: family.model });
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      for (let turn = 1; turn <= 6; turn++) {
        await session.sendText(`TURN ${turn} short.`);
        await session.waitForText(`Turn ${turn} done.`, TIMEOUT);
        await session.waitForStableComposer(10_000);
      }
      await session.sendText("/compact");
      await session.waitForText("Context will be compacted before your next message.", 15_000);
      await session.waitForStableComposer(10_000);

      const hookGone = untilWritersGone(fifo);
      await session.sendText("TURN 7 trigger scheduled compact.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText("STEER_KEEP_COMPACT");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      await session.waitForPane((pane) => pane.includes("Turn 7 done.") || pane.includes("STEER_SCHEDULED_DONE"), TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      expect(provider.counts.provider + provider.counts.fx).toBeGreaterThanOrEqual(1);
      expect(provider.observed.some((request) => request.kind === "agent" && JSON.stringify(request.body).includes("STEER_KEEP_COMPACT"))).toBe(true);
      expect(provider.edits).toEqual([]);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "steering during PreCompact on an overflow retry compacts before sending again",
  async () => {
    const fixture = makeFixture();
    writeFileSync(join(fixture.home, ".fx", "settings.json"), JSON.stringify({
      experimental: { hooks: true }, auto_compact_percent: 80,
    }));
    const sessionId = await seedCompactSession(fixture);
    const pidFile = join(fixture.workspace, "overflow-pre-steer.pid");
    const fifo = join(fixture.workspace, "overflow-pre-steer.fifo");
    const onceFile = join(fixture.workspace, "overflow-pre-steer.once");
    makeFifo(fifo);
    writeProjectHooks(fixture, {
      hooks: {
        PreCompact: [{ hooks: [{ type: "command", id: "overflow-pre-steer", command: STEP1_HOOK_CMD, timeout: 60, on_failure: "block" }] }],
      },
    });
    await trust(fixture, "overflow-pre-steer");

    let summaryRequests = 0;
    let overflowRefusals = 0;
    let steerInTurnRequest = false;
    const gateway = startDynamicFakeGateway((raw) => {
      const request = JSON.parse(raw);
      const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
        raw.includes("Write the compaction notes") || raw.includes("Your notes on the turns above left some out");
      if (summary) {
        if (raw.includes("Write the compaction notes")) summaryRequests++;
        return fakeGatewayFinalText(COMPACT_SUMMARY);
      }
      if (summaryRequests === 0) {
        overflowRefusals++;
        return Response.json(
          { error: { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 8000 tokens. The request exceeds the context window." } },
          { status: 400 },
        );
      }
      if (raw.includes("STEER_DURING_OVERFLOW")) steerInTurnRequest = true;
      return fakeGatewayFinalText("OVERFLOW_STEER_DONE");
    }, { models: () => catalog });
    const { session } = await launchGateway(fixture, gateway, { REV_ONCE: onceFile, REV_FIFO: fifo, REV_PID: pidFile }, sessionId);
    let hookPid: number | undefined;
    try {
      await session.waitForStableComposer(20_000);
      const hookGone = untilWritersGone(fifo);
      await session.sendText("Trigger overflow prompt.");
      await untilChange(fixture.workspace, () => pidWritten(pidFile));
      hookPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(processGroupAlive(hookPid)).toBe(true);

      await session.sendText("STEER_DURING_OVERFLOW");
      expect(await hookStoppedWithin(hookGone, COMPACT_HOOK_STOP_MS)).toBe(true);
      await session.waitForReplyAndTurnEnd("OVERFLOW_STEER_DONE", TIMEOUT);
      await session.waitForComposer(TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("changed since you trusted it");
      expect(scrollback).not.toContain("Compaction stopped");
      expect(overflowRefusals).toBe(1);
      expect(summaryRequests).toBe(1);
      expect(steerInTurnRequest).toBe(true);
    } finally {
      if (hookPid !== undefined && processGroupAlive(hookPid)) process.kill(-hookPid, "SIGKILL");
    }
  },
  TEST_TIMEOUT * 2,
);
