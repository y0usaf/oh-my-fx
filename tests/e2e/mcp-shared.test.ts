import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, readlinkSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";
import { contentText } from "./conditional-guidance-oracle";
import { fakeGatewayFinalText, fakeGatewayToolCall, startFakeGateway } from "./tmux-helpers";

const MODEL = "openai/gpt-5";
const TOOL_NAME = "mcp_fixture_echo";
const FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const OWNER_MARK = "--fx-internal-mcp-owner";
const CALL_TIMEOUT_MS = 75_000;

type Gateway = ReturnType<typeof startFakeGateway>;
type Root = {
  root: string;
  home: string;
  workspace: string;
  fxHome: string;
  profile: string;
  wire: string;
  pid: string;
};

type WireEntry = { pid: number; message: { method?: string; params?: { _meta?: Record<string, unknown> } } };

let cleanupRoot: string | null = null;
let gateways: Gateway[] = [];
let cleanupPids = new Set<number>();

afterEach(async () => {
  for (const pid of cleanupPids) if (isRunning(pid)) process.kill(pid, "SIGKILL");
  cleanupPids = new Set();
  for (const gateway of gateways) gateway.stop();
  gateways = [];
  if (cleanupRoot) rmSync(cleanupRoot, { recursive: true, force: true });
  cleanupRoot = null;
});

function createRoot(
  label: string,
  options: { shared?: boolean; callDelayMs?: number; mode?: string; profileServer?: boolean; listReply?: string } = {},
): Root {
  const root = mkdtempSync(join("/tmp", `fxs-${label}-`));
  cleanupRoot = root;
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const fxHome = join(home, ".fx");
  const profile = join(fxHome, "mcp.json");
  const wire = join(root, "mcp-wire.jsonl");
  const pid = join(root, "mcp.pid");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(fxHome, "settings.json"), "{}");
  if (options.profileServer !== false) {
    writeFileSync(
      profile,
      JSON.stringify({
        mcp: {
          fixture: {
            command: process.execPath,
            args: [FIXTURE],
            enabled: true,
            ...(options.shared === false ? { shared: false } : {}),
            environment: {
              FX_MCP_WIRE_LOG: wire,
              FX_MCP_PID_PATH: pid,
              FX_MCP_CALL_DELAY_MS: String(options.callDelayMs ?? 0),
              FX_MCP_MODE: options.mode ?? "normal",
              ...(options.listReply === undefined ? {} : { FX_MCP_LIST_REPLY: options.listReply }),
            },
          },
        },
      }),
    );
  }
  return { root, home, workspace, fxHome, profile, wire, pid };
}

function gatewayFor(finalText: string): Gateway {
  const gateway = startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "shared" } }),
    fakeGatewayFinalText(finalText),
  ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  gateways.push(gateway);
  return gateway;
}

function envFor(root: Root, gateway: Gateway) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-mcp-shared-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "auto",
    FX_DISABLE_KEYCHAIN: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: MODEL,
  };
}

function ask(root: Root, gateway: Gateway, prompt: string, cwd = root.workspace, timeoutMs = CALL_TIMEOUT_MS) {
  return runFx(["ask", "--json", "--auto", "--no-save", prompt], {
    cwd,
    env: envFor(root, gateway),
    timeoutMs,
  });
}

function readWire(path: string): WireEntry[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as WireEntry);
}

function serverPids(path: string): number[] {
  return [...new Set(readWire(path).map((entry) => entry.pid))];
}

function toolCalls(path: string): WireEntry[] {
  return readWire(path).filter((entry) => entry.message.method === "tools/call");
}

function toolResultText(body: string, callId: string): string {
  const prompt = (JSON.parse(body) as { prompt: Array<{ content?: unknown }> }).prompt;
  const part = prompt
    .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
    .find((item) => item.type === "tool-result" && item.toolCallId === callId);
  if (!part) throw new Error(`missing the tool result for ${callId}`);
  return contentText(part.output);
}

function isRunning(pid: number): boolean {
  const out = Bun.spawnSync(["ps", "-o", "stat=", "-p", String(pid)]).stdout.toString().trim();
  return out.length > 0 && !out.startsWith("Z");
}

async function waitFor(label: string, predicate: () => boolean, timeoutMs = 20_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${label}`);
}

function isOwnerLineFor(line: string, fxHome: string): boolean {
  return line.trimEnd().endsWith(` ${OWNER_MARK} ${fxHome}`);
}

function ownerPids(fxHome: string): number[] {
  const listed = Bun.spawnSync(["ps", "-ww", "-eo", "pid,stat,args"]).stdout.toString();
  const found: number[] = [];
  for (const line of listed.split("\n")) {
    if (!isOwnerLineFor(line, fxHome)) continue;
    const [pidText, stat] = line.trim().split(/\s+/);
    const pid = Number(pidText);
    if (!Number.isInteger(pid) || pid <= 0) continue;
    if (stat.startsWith("Z")) continue;
    found.push(pid);
  }
  return found;
}

function watchOwners(fxHome: string) {
  const seen = new Set<number>();
  const poll = setInterval(() => {
    for (const pid of ownerPids(fxHome)) seen.add(pid);
  }, 50);
  return {
    stop: () => {
      clearInterval(poll);
      for (const pid of ownerPids(fxHome)) seen.add(pid);
      return [...seen];
    },
  };
}

function parentOf(pid: number): number {
  const out = Bun.spawnSync(["ps", "-o", "ppid=", "-p", String(pid)]).stdout.toString().trim();
  return Number(out);
}

async function expectExited(pids: Iterable<number>, timeoutMs = 5_000) {
  const unique = [...new Set(pids)].filter((pid) => pid > 0);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (unique.every((pid) => !isRunning(pid))) return;
    await Bun.sleep(25);
  }
  throw new Error(`processes did not exit: ${unique.filter(isRunning).join(", ")}`);
}

test("an owner line counts only for its own exact fx home", () => {
  const home = "/tmp/fx-mcp-shared-abc/.fx";
  expect(isOwnerLineFor(`  101 S    /x/fx ${OWNER_MARK} ${home}`, home)).toBe(true);
  expect(isOwnerLineFor(`  101 S    /x/fx ${OWNER_MARK} ${home}  `, home)).toBe(true);
  expect(isOwnerLineFor(`  102 S    /x/fx ${OWNER_MARK} ${home}2`, home)).toBe(false);
  expect(isOwnerLineFor(`  103 S    /x/fx ${OWNER_MARK} ${home} 2`, home)).toBe(false);
  expect(isOwnerLineFor(`  104 S    /x/fx --cwd ${home} ${OWNER_MARK} /other/.fx`, home)).toBe(false);
  expect(isOwnerLineFor(`  105 S    /x/fx ask --fx-home ${home}`, home)).toBe(false);
});

describe("shared MCP servers", () => {
  test("two fx processes share one stdio server", async () => {
    const root = createRoot("pair", { callDelayMs: 2_000 });
    const owners = watchOwners(root.fxHome);
    const first = ask(root, gatewayFor("PAIR_FIRST_DONE"), "Call the shared MCP tool.");
    const second = ask(root, gatewayFor("PAIR_SECOND_DONE"), "Call the shared MCP tool too.");
    await waitFor("the server", () => serverPids(root.wire).length >= 1);
    const [serverPid] = serverPids(root.wire);
    cleanupPids.add(serverPid!);
    const runningOwners = ownerPids(root.fxHome);
    expect(runningOwners).toHaveLength(1);
    expect(parentOf(serverPid!)).toBe(runningOwners[0]!);

    const [one, two] = await Promise.all([first, second]);
    const seenOwners = owners.stop();
    expect(one.code, one.stderr || one.stdout).toBe(0);
    expect(two.code, two.stderr || two.stdout).toBe(0);
    expect(JSON.parse(one.stdout).output).toContain("PAIR_FIRST_DONE");
    expect(JSON.parse(two.stdout).output).toContain("PAIR_SECOND_DONE");
    const calls = toolCalls(root.wire);
    expect(calls).toHaveLength(2);
    expect(new Set(calls.map((call) => call.pid)).size).toBe(1);
    expect(seenOwners).toContain(runningOwners[0]!);
    expect(runningOwners).toHaveLength(1);
    const version = (await runFx(["--version"])).stdout.trim();
    const discover = readWire(root.wire).find((entry) => entry.message.method === "server/discover");
    expect(discover?.message.params?._meta?.["io.modelcontextprotocol/clientInfo"]).toEqual({ name: "fx", version });

    await expectExited([serverPid!, ...seenOwners]);
  }, 120_000);

  test("a tool the host's reading refuses takes no name through the owner: the good tool of that name reaches the model and the server", async () => {
    const meaningless = '{"name":"a","description":"the meaningless one","inputSchema":{}}';
    const good = '{"name":"a","description":"the good one","inputSchema":{"type":"object"}}';
    const root = createRoot("same-name", { callDelayMs: 2_000, listReply: `"result":{"resultType":"complete","tools":[${meaningless},${good}]}` });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_a", "toolbox", { open: "mcp_fixture_a" }),
      fakeGatewayToolCall("call_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
      fakeGatewayFinalText("SAME_NAME_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateways.push(gateway);
    const owners = watchOwners(root.fxHome);
    const asked = ask(root, gateway, "Call tool a.");
    await waitFor("the server", () => serverPids(root.wire).length >= 1);
    const [serverPid] = serverPids(root.wire);
    cleanupPids.add(serverPid!);
    const runningOwners = ownerPids(root.fxHome);
    expect(runningOwners).toHaveLength(1);
    expect(parentOf(serverPid!)).toBe(runningOwners[0]!);

    const result = await asked;
    const seenOwners = owners.stop();
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("SAME_NAME_DONE");
    expect(gateway.requests[1]?.body ?? "").toContain("the good one");
    expect(gateway.requests[1]?.body ?? "").not.toContain("the meaningless one");
    expect(toolResultText(gateway.requests[2]?.body ?? "", "call_a")).toContain("MODERN_MCP_TOOL_RESULT");
    expect(toolCalls(root.wire).map((entry) => (entry.message as { params?: { name?: string } }).params?.name)).toEqual(["a"]);
    await expectExited([serverPid!, ...seenOwners]);
  }, 120_000);

  test("a tool the host's reading refuses takes no name in the session's own engine too: shared false still gives the model the good tool", async () => {
    const meaningless = '{"name":"a","description":"the meaningless one","inputSchema":{}}';
    const good = '{"name":"a","description":"the good one","inputSchema":{"type":"object"}}';
    const root = createRoot("same-name-private", { shared: false, listReply: `"result":{"resultType":"complete","tools":[${meaningless},${good}]}` });
    const gateway = startFakeGateway([
      fakeGatewayToolCall("select_a", "toolbox", { open: "mcp_fixture_a" }),
      fakeGatewayToolCall("call_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
      fakeGatewayFinalText("SAME_NAME_PRIVATE_DONE"),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    gateways.push(gateway);
    const owners = watchOwners(root.fxHome);
    const result = await ask(root, gateway, "Call tool a.");
    const seenOwners = owners.stop();
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("SAME_NAME_PRIVATE_DONE");
    expect(seenOwners).toEqual([]);
    expect(gateway.requests[1]?.body ?? "").toContain("the good one");
    expect(gateway.requests[1]?.body ?? "").not.toContain("the meaningless one");
    expect(toolResultText(gateway.requests[2]?.body ?? "", "call_a")).toContain("MODERN_MCP_TOOL_RESULT");
    expect(toolCalls(root.wire).map((entry) => (entry.message as { params?: { name?: string } }).params?.name)).toEqual(["a"]);
    await expectExited(serverPids(root.wire));
  }, 120_000);

  test("a project server in two repos starts one copy per repo", async () => {
    const root = createRoot("repos", { profileServer: false });
    const repos = ["alpha", "beta"].map((name) => {
      const repo = join(root.root, name);
      mkdirSync(repo, { recursive: true });
      writeFileSync(
        join(repo, ".mcp.json"),
        JSON.stringify({
          mcpServers: {
            fixture: {
              command: process.execPath,
              args: [FIXTURE],
              env: {
                FX_MCP_WIRE_LOG: root.wire,
                FX_MCP_PID_PATH: root.pid,
                FX_MCP_CALL_DELAY_MS: "3000",
              },
            },
          },
        }),
      );
      return repo;
    });
    const alphaGateway = gatewayFor("REPOS_ALPHA_DONE");
    const betaGateway = gatewayFor("REPOS_BETA_DONE");
    for (const repo of repos) {
      const approved = await runFx(["mcp", "approve", "fixture"], {
        cwd: repo,
        env: envFor(root, alphaGateway),
      });
      expect(approved.code, approved.stderr).toBe(0);
    }

    const owners = watchOwners(root.fxHome);
    const resultsPromise = Promise.all([
      ask(root, alphaGateway, "Call the project MCP tool.", repos[0]),
      ask(root, betaGateway, "Call the project MCP tool.", repos[1]),
    ]);
    await waitFor("both servers", () => serverPids(root.wire).length >= 2);
    const pids = serverPids(root.wire);
    const runningOwners = ownerPids(root.fxHome);
    expect(runningOwners).toHaveLength(1);
    for (const pid of pids) expect(parentOf(pid)).toBe(runningOwners[0]!);
    if (process.platform === "linux") {
      const cwds = pids.map((pid) => readlinkSync(`/proc/${pid}/cwd`));
      expect(cwds.sort()).toEqual(repos.map((repo) => realpathSync(repo)).sort());
    }
    const results = await resultsPromise;
    const seenOwners = owners.stop();
    for (const pid of pids) cleanupPids.add(pid);
    for (const result of results) expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(results[0]!.stdout).output).toContain("REPOS_ALPHA_DONE");
    expect(JSON.parse(results[1]!.stdout).output).toContain("REPOS_BETA_DONE");
    expect(seenOwners).toContain(runningOwners[0]!);
    expect(runningOwners).toHaveLength(1);

    await expectExited([...pids, ...seenOwners]);
  }, 120_000);

  test("shared false keeps one server per fx process", async () => {
    const root = createRoot("private", { shared: false, callDelayMs: 2_000 });
    const owners = watchOwners(root.fxHome);
    const first = ask(root, gatewayFor("PRIVATE_FIRST_DONE"), "Call the private MCP tool.");
    const second = ask(root, gatewayFor("PRIVATE_SECOND_DONE"), "Call the private MCP tool too.");
    await waitFor("both servers", () => serverPids(root.wire).length >= 2);
    const pids = serverPids(root.wire);
    for (const pid of pids) cleanupPids.add(pid);
    const [one, two] = await Promise.all([first, second]);
    const seenOwners = owners.stop();

    expect(one.code, one.stderr || one.stdout).toBe(0);
    expect(two.code, two.stderr || two.stdout).toBe(0);
    const calls = toolCalls(root.wire);
    expect(calls).toHaveLength(2);
    expect(new Set(calls.map((call) => call.pid)).size).toBe(2);
    expect(seenOwners).toEqual([]);
    await expectExited(pids);
  }, 120_000);

  test("an owner killed during a call leaves that call lost and the next call working", async () => {
    const root = createRoot("kill", { mode: "stall_operation" });
    const firstGateway = gatewayFor("KILLED_CALL_DONE");
    const first = ask(root, firstGateway, "Call the shared MCP tool.");
    await waitFor("the stuck call", () => toolCalls(root.wire).length >= 1);
    const [serverPid] = serverPids(root.wire);
    cleanupPids.add(serverPid!);
    await waitFor("the owner", () => ownerPids(root.fxHome).length > 0);
    const [owner] = ownerPids(root.fxHome);
    cleanupPids.add(owner!);
    process.kill(owner!, "SIGKILL");
    await waitFor("the owner to die", () => ownerPids(root.fxHome).length === 0);

    const lost = await first;
    expect(lost.code, lost.stderr || lost.stdout).toBe(0);
    const body = firstGateway.requests.at(-1)?.body ?? "";
    expect(toolResultText(body, "call_mcp")).toContain(
      "MCP server 'fixture' ended the call: the server went away. The tool may have run.",
    );

    const profile = JSON.parse(readFileSync(root.profile, "utf8"));
    profile.mcp.fixture.environment.FX_MCP_MODE = "normal";
    writeFileSync(root.profile, JSON.stringify(profile));
    const second = await ask(root, gatewayFor("NEXT_CALL_DONE"), "Call the shared MCP tool again.");
    expect(second.code, second.stderr || second.stdout).toBe(0);
    expect(JSON.parse(second.stdout).output).toContain("NEXT_CALL_DONE");
    const calls = toolCalls(root.wire);
    expect(calls).toHaveLength(2);
    const secondPid = calls[1]!.pid;
    cleanupPids.add(secondPid);
    expect(secondPid).not.toBe(calls[0]!.pid);

    await expectExited([serverPid!, secondPid, ...ownerPids(root.fxHome)]);
  }, 120_000);

  test("the session connects as soon as the owner signals ready on its pipe", async () => {
    const root = createRoot("ready-trace");
    const tracePath = join(root.root, "owner-trace.log");
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the shared MCP tool."], {
      cwd: root.workspace,
      env: {
        ...envFor(root, gatewayFor("READY_TRACE_DONE")),
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "mcp-owner",
      },
      timeoutMs: CALL_TIMEOUT_MS,
    });
    expect(result.code, result.stderr || result.stdout).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain("READY_TRACE_DONE");

    const lines = readFileSync(tracePath, "utf8").split("\n").filter(Boolean);
    const readyIdx = lines.findIndex((line) => /\bevent=owner_ready(?:\s|$)/.test(line));
    const connectedIdx = lines.findIndex((line) => line.includes("owner connected socket="));
    expect(readyIdx, lines.join("\n")).toBeGreaterThanOrEqual(0);
    expect(connectedIdx, lines.join("\n")).toBeGreaterThan(readyIdx);
    expect(lines.some((line) => /\bevent=owner_ready_eof(?:\s|$)/.test(line)), lines.join("\n")).toBe(false);
    expect(lines.some((line) => /\bevent=owner_ready_dropped(?:\s|$)/.test(line)), lines.join("\n")).toBe(false);

    await expectExited([...serverPids(root.wire), ...ownerPids(root.fxHome)]);
  }, 120_000);
});

describe("stdio MCP fixtures that share one pid path", () => {
  const ROUNDS = 40;
  const errorLine = (stderr: string) => stderr.split("\n").find((line) => /error/i.test(line)) ?? stderr.trim();
  const fixtures = {
    modern: FIXTURE,
    legacy: join(import.meta.dirname, "fixtures", "mcp-legacy-stdio.mjs"),
  };

  for (const [name, fixture] of Object.entries(fixtures)) {
    test(`two ${name} fixtures that start at once both start`, async () => {
      const root = mkdtempSync(join("/tmp", `fxs-pid-${name}-`));
      try {
        const pidPath = join(root, "mcp.pid");
        const failures: string[] = [];
        for (let round = 0; round < ROUNDS; round++) {
          rmSync(pidPath, { force: true });
          const copies = [0, 1].map(() =>
            Bun.spawn([process.execPath, fixture], {
              env: { PATH: process.env.PATH ?? "", FX_MCP_PID_PATH: pidPath },
              stdin: "pipe",
              stdout: "ignore",
              stderr: "pipe",
            })
          );
          for (const copy of copies) copy.stdin.end();
          const exits = await Promise.all(copies.map(async (copy) => ({
            code: await copy.exited,
            stderr: await new Response(copy.stderr).text(),
          })));
          for (const exit of exits) {
            if (exit.code !== 0) failures.push(`round ${round}: exit ${exit.code}: ${errorLine(exit.stderr)}`);
          }
          const written = existsSync(pidPath) ? readFileSync(pidPath, "utf8") : "";
          if (!copies.some((copy) => String(copy.pid) === written)) failures.push(`round ${round}: pid file holds ${JSON.stringify(written)}`);
        }
        expect(failures).toEqual([]);
        expect(readdirSync(root)).toEqual(["mcp.pid"]);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    }, 60_000);
  }
});
