import { expect, test } from "bun:test";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule, testEnvironment } from "../lib/context";

const { parseEndedJsonlLines } = await targetModule("saved-sessions.ts");

const TIMEOUT = 30_000;
const RESUMED_TEXT = "ASK_TURN_RESUMED";

function tmuxAvailable(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

function within<T>(event: Promise<T>, label: string, ms = TIMEOUT): Promise<T> {
  return Promise.race([
    event,
    new Promise<T>((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label}`)), ms)),
  ]);
}

function sessionWithPrompt(saved: any, home: string, prompt: string): string | null {
  if (!existsSync(saved.storeRoot(home))) return null;
  for (const id of saved.savedSessionIds(home)) {
    const text = readFileSync(join(saved.sessionDir(home, id), "log.jsonl"), "utf8");
    if (text.includes(prompt)) return id;
  }
  return null;
}

type Record = { phase: number; clean: boolean; deaths: number };

function newestRecord(log: string): Record | null {
  let found: Record | null = null;
  for (const match of log.matchAll(/"record":(null|"([0-9a-f]{64})")/g)) {
    if (match[2] === undefined) {
      found = null;
      continue;
    }
    const bytes = Buffer.from(match[2], "hex");
    found = { phase: bytes[1], clean: (bytes[2] & 1) === 1, deaths: bytes[7] };
  }
  return found;
}

function turnEnd(log: string): string | null {
  let end: string | null = null;
  for (const entry of parseEndedJsonlLines(log) as any[]) {
    if (entry.kind === "turn_started") end = null;
    if (entry.kind === "turn_interrupted") end = entry.reason;
    if (entry.kind === "turn_completed") end = "completed";
  }
  return end;
}

async function modelVerdicts() {
  const dir = join(artifacts, "headless-close-tlc");
  const files = (cfg: string) => ["HeadlessClose.tla", cfg];
  const design = await runTlc(join(dir, "ask"), "HeadlessClose", "headless-close-ask.cfg", files("headless-close-ask.cfg"), join(TLA_ROOT, "recovery"));
  expect(design.exitCode).toBe(0);
  expect(design.violated).toBeNull();
  const term = await runTlc(join(dir, "term"), "HeadlessClose", "headless-close-ask-current-term.cfg", files("headless-close-ask-current-term.cfg"), join(TLA_ROOT, "recovery"));
  expect(term.violated).toBe("CloseResumes");
  const hup = await runTlc(join(dir, "hup"), "HeadlessClose", "headless-close-ask-current-hup.cfg", files("headless-close-ask-current-hup.cfg"), join(TLA_ROOT, "recovery"));
  expect(hup.violated).toBe("NoFalseCrash");
}

type Run = {
  root: string;
  home: string;
  workspace: string;
  env: Record<string, string | undefined>;
  prompt: string;
  requests: () => number;
  held: Promise<void>;
  resumed: Promise<void>;
  stop: () => void;
};

async function startRun(name: string): Promise<Run> {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-headless-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
  const prompt = `Headless ask task held at ${name}.`;
  let count = 0;
  let heldNow = () => {};
  const held = new Promise<void>((resolve) => (heldNow = resolve));
  let resumedNow = () => {};
  const resumed = new Promise<void>((resolve) => (resumedNow = resolve));
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(prompt)) {
      count += 1;
      if (count === 1) {
        heldNow();
        return new Promise<Response>(() => {});
      }
      resumedNow();
      return helpers.fakeGatewayFinalText(RESUMED_TEXT);
    }
    return helpers.fakeGatewayFinalText("UNRELATED");
  });
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-headless-close-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
    FX_TRACE_LOG: join(root, "trace.log"),
  };
  return {
    root,
    home,
    workspace,
    env,
    prompt,
    requests: () => count,
    held,
    resumed,
    stop: () => gateway.stop(),
  };
}

async function askAndSignal(run: Run, signal: NodeJS.Signals) {
  const saved = await targetModule("saved-sessions.ts");
  const child = spawn(binary, ["ask", run.prompt], {
    cwd: run.workspace,
    env: testEnvironment(run.env),
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stderr = "";
  child.stderr!.on("data", (chunk: Buffer) => (stderr += chunk.toString("utf8")));
  const exited = new Promise<{ code: number | null; signal: string | null }>((resolve) =>
    child.on("exit", (code, sig) => resolve({ code, signal: sig })),
  );
  await within(run.held, "fx ask's held request");
  child.kill(signal);
  const end = await within(exited, `fx ask to end after ${signal}`);
  const id = sessionWithPrompt(saved, run.home, run.prompt);
  expect(id).not.toBeNull();
  const log = readFileSync(join(saved.sessionDir(run.home, id!), "log.jsonl"), "utf8");
  mkdirSync(join(artifacts, "headless-close"), { recursive: true });
  writeFileSync(join(artifacts, "headless-close", `${signal}.log.jsonl`), log);
  return { end, id: id!, log, stderr };
}

async function resumeSendsAgain(run: Run, id: string) {
  const helpers = await targetHelpers();
  const session = await helpers.TmuxSession.create({
    cmd: `${shellQuote(binary)} --resume ${shellQuote(id)}`,
    cwd: run.workspace,
    env: run.env,
    stderrPath: join(run.root, "resumed-stderr.log"),
    width: 100,
    height: 32,
  });
  try {
    await session.waitForComposer(TIMEOUT);
    await within(run.resumed, "the request to go out again (CloseResumes)");
    await session.waitForText(RESUMED_TEXT, TIMEOUT);
    expect(run.requests()).toBe(2);
    expect(readFileSync(join(run.root, "resumed-stderr.log"), "utf8")).toBe("");
  } finally {
    await session.kill();
  }
}

for (const signal of ["SIGTERM", "SIGHUP"] as const) {
  test.skipIf(!tmuxAvailable())(`fx ask closes on ${signal}: the turn stays open, clean, and resumes`, async () => {
    await modelVerdicts();
    const run = await startRun(signal.toLowerCase());
    try {
      const { end, id, log, stderr } = await askAndSignal(run, signal);
      expect(end.signal).toBe(signal);
      expect(stderr).not.toContain("panic");
      expect({ rule: "CloseResumes", end: turnEnd(log) }).toEqual({ rule: "CloseResumes", end: null });
      const record = newestRecord(log);
      expect(record).not.toBeNull();
      expect({ rule: "NoFalseCrash", ...record! }).toEqual({ rule: "NoFalseCrash", phase: 1, clean: true, deaths: 0 });
      await resumeSendsAgain(run, id);
    } finally {
      run.stop();
      rmSync(run.root, { recursive: true, force: true });
    }
  }, TIMEOUT * 4);
}

test("fx ask cancels on SIGINT: the turn ends and nothing resumes it", async () => {
  const run = await startRun("sigint");
  try {
    const { end, log, stderr } = await askAndSignal(run, "SIGINT");
    expect(end.code === 130 || end.signal === "SIGINT").toBe(true);
    expect(stderr).not.toContain("panic");
    expect({ rule: "InterruptCancels", end: turnEnd(log) }).toEqual({ rule: "InterruptCancels", end: "cancel" });
  } finally {
    run.stop();
    rmSync(run.root, { recursive: true, force: true });
  }
}, TIMEOUT * 2);
