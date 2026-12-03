import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts, binary, testEnvironment } from "../lib/context";
import { writeJson } from "../lib/tlc";
import { checkTrace, decisions, diskObservation, diskTurn, sessionFolder, type Observation } from "./stream-bridge";

const TIMEOUT = 900_000;
const DONE = "TURN_STREAM_COMPLETE";
const MODEL = "openai/gpt-5.5";
const STRESS_STEPS = Number(process.env.FX_TLA_STRESS_STEPS ?? "200");
const WALKS = Number(process.env.FX_TLA_WALKS ?? "3");
const WALK_STEPS = Number(process.env.FX_TLA_WALK_STEPS ?? "10");
const SEED = Number(process.env.FX_TLA_SEED ?? "1");

type Call = { name: string; input: Record<string, unknown>; fails?: boolean };

type Scenario = {
  name: string;
  steps: number;
  contextWindow?: number;
  settle?: number;
  prepare(workspace: string): void;
  step(n: number, workspace: string): Call[];
};

const read = (path: string, fails = false): Call => ({ name: "read_file", input: { path }, fails });

const TRICKY = [
  "quotes \" and \\backslashes\\ and /slashes/",
  "tab\tand\rreturn and \u0001 \u001f controls",
  "caf\u00e9 \u4e2d\u6587 \u{1F600} \u{10FFFF}",
  "{\"created_at_ms\":1,\"nested\":{\"created_at_ms\":2}}",
].join("\n");

const scenarios: Scenario[] = [
  {
    name: "sequential",
    steps: 12,
    prepare() {},
    step(n, workspace) {
      writeFileSync(join(workspace, "evidence.txt"), `${n} ${"x".repeat(1024)}\n`);
      return [read("evidence.txt")];
    },
  },
  {
    name: "parallel",
    steps: 5,
    prepare(workspace) {
      for (const name of ["a", "b", "c"]) writeFileSync(join(workspace, `${name}.txt`), `${name}\n`);
    },
    step: () => [read("a.txt"), read("b.txt"), read("c.txt")],
  },
  {
    name: "failures",
    steps: 8,
    prepare(workspace) {
      writeFileSync(join(workspace, "present.txt"), "present\n");
    },
    step: (n) => [n % 2 === 0 ? read(`missing-${n}.txt`, true) : read("present.txt")],
  },
  {
    name: "escapes",
    steps: 6,
    prepare(workspace) {
      writeFileSync(join(workspace, "tricky.txt"), TRICKY);
      writeFileSync(join(workspace, "large.txt"), `${TRICKY}\n`.repeat(4096));
    },
    step: (n) => [read(n % 2 === 0 ? "large.txt" : "tricky.txt")],
  },
  {
    name: "unchanged",
    steps: 8,
    prepare(workspace) {
      writeFileSync(join(workspace, "same.txt"), "the same output every time\n");
    },
    step: () => [read("same.txt")],
  },
  {
    name: "files",
    steps: 6,
    prepare(workspace) {
      writeFileSync(join(workspace, "notes.txt"), "line 0\n");
    },
    step: (n) => n % 2 === 1
      ? [{ name: "write_file", input: { path: `new-${n}.txt`, content: `file ${n}\n` } }, read("notes.txt")]
      : [{ name: "edit_file", input: { path: "notes.txt", old_string: `line ${n - 2}`, new_string: `line ${n}` } }],
  },
];

const compaction: Scenario = {
  name: "compaction",
  steps: 80,
  contextWindow: 24_000,
  settle: 2,
  prepare() {},
  step(n, workspace) {
    writeFileSync(join(workspace, "evidence.txt"), `${n} ${"y".repeat(8 * 1024)}\n`);
    return [read("evidence.txt")];
  },
};

const stress: Scenario = {
  name: "stress",
  steps: STRESS_STEPS,
  prepare() {},
  step(n, workspace) {
    writeFileSync(join(workspace, "evidence.txt"), `${n} ${"x".repeat(1024)}\n`);
    return [read("evidence.txt")];
  },
};

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = state;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randomWalk(seed: number, walk: number): Scenario {
  const random = mulberry32(seed * 1000 + walk);
  const compacting = random() < 1 / 3;
  const steps = compacting ? Math.max(WALK_STEPS, 40) : WALK_STEPS;
  const kinds = ["changing", "same", "tricky", "large", "missing"] as const;
  const plan = Array.from({ length: steps }, () =>
    Array.from({ length: 1 + Math.floor(random() * 3) }, () => kinds[Math.floor(random() * kinds.length)]!));
  return {
    name: `walk-${seed}-${walk}`,
    steps,
    contextWindow: compacting ? 24_000 : undefined,
    prepare(workspace) {
      writeFileSync(join(workspace, "same.txt"), "the same output every time\n");
      writeFileSync(join(workspace, "tricky.txt"), TRICKY);
      writeFileSync(join(workspace, "large.txt"), `${TRICKY}\n`.repeat(4096));
    },
    step(n, workspace) {
      return plan[n - 1]!.map((kind, index) => {
        if (kind === "changing") {
          writeFileSync(join(workspace, `changing-${index}.txt`), `${n} ${"x".repeat(compacting ? 8 * 1024 : 1024)}\n`);
          return read(`changing-${index}.txt`);
        }
        if (kind === "missing") return read(`missing-${n}-${index}.txt`, true);
        return read(`${kind}.txt`);
      });
    },
  };
}

type Run = {
  scenario: string;
  code: number;
  killed: boolean;
  stdout: string;
  stderr: string;
  result: any;
  issued: Array<{ id: string; fails: boolean; at: number }>;
  summaries: number;
  progress: Array<{ decisions: number; issued: number }>;
  trace: string;
  folder: string;
  cpuMs: number;
  wallMs: number;
};

function sse(events: unknown[], reason: string, inputTokens = 3): Response {
  const all = [...events, { type: "finish", finishReason: { unified: reason, raw: reason }, usage: { inputTokens: { total: inputTokens }, outputTokens: { total: 5 } } }];
  const body = all.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n";
  return new Response(body, { headers: { "Content-Type": "text/event-stream" } });
}

async function runTurn(scenario: Scenario, bin: string, traced: boolean): Promise<Run> {
  const root = mkdtempSync(join(artifacts, `${scenario.name}-`));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "gateway", model: MODEL, max_agent_steps: 0, session_titles: false }));
  scenario.prepare(workspace);

  const issued: Run["issued"] = [];
  let requests = 0;
  let summaries = 0;
  let lastTokens = 0;
  let sinceCut: number | null = null;
  const progress: Run["progress"] = [];
  const tracePath = join(root, "session-trace.log");
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.method === "GET") {
        return Response.json({ object: "list", data: [{ id: MODEL, type: "language", tags: ["tool-use"], context_window: scenario.contextWindow ?? 1_000_000 }] });
      }
      if (traced) {
        const sofar = existsSync(tracePath) ? decisions(readFileSync(tracePath, "utf8")).length : 0;
        progress.push({ decisions: sofar, issued: issued.length });
      }
      const text = await request.text();
      const sent = JSON.parse(text);
      const inputTokens = Math.ceil(text.length / 4);
      const summaryAsked = text.includes("This request comes from fx, not from the user");
      if ((sent.tools?.length === 0 && sent.toolChoice?.type === "none") || summaryAsked) {
        summaries += 1;
        return sse([{ type: "text-delta", id: "summary", delta: `Summary ${summaries}: the files were read.` }], "stop", inputTokens);
      }
      requests += 1;
      if (sinceCut !== null) sinceCut += 1;
      if (inputTokens < lastTokens && requests > scenario.steps) sinceCut = 0;
      lastTokens = inputTokens;
      const more = requests <= scenario.steps ||
        (scenario.settle !== undefined && (sinceCut === null || sinceCut < scenario.settle) && requests <= 2 * scenario.steps);
      const calls = more ? scenario.step(requests, workspace) : [];
      await Bun.sleep(2);
      const at = Date.now();
      const events: unknown[] = calls.map((call, index) => {
        const id = `call_${requests}_${index + 1}`;
        issued.push({ id, fails: call.fails ?? false, at });
        return { type: "tool-call", toolCallId: id, toolName: call.name, input: call.input };
      });
      if (calls.length === 0) events.push({ type: "text-delta", id: "answer", delta: DONE });
      return sse(events, calls.length > 0 ? "tool-calls" : "stop", inputTokens);
    },
  });
  const base = `http://127.0.0.1:${server.port}`;
  const env = testEnvironment({
    HOME: home,
    AI_GATEWAY_API_KEY: "fixture-key",
    FX_GATEWAY_BASE_URL: base,
    FX_TEST_GATEWAY_CHAT_URL: `${base}/chat`,
    FX_TEST_GATEWAY_MODELS_URL: `${base}/coding-agent/v1/models`,
    FX_MODEL: MODEL,
    FX_MAX_AGENT_STEPS: "0",
    ...(traced ? { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" } : {}),
  });
  const started = performance.now();
  const proc = Bun.spawn([bin, "ask", "--json", "--yolo", "Read the files until the fixture finishes."], {
    cwd: workspace, env, stdout: "pipe", stderr: "pipe",
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill("SIGKILL");
  }, TIMEOUT - 60_000);
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  clearTimeout(timer);
  const wallMs = Math.round(performance.now() - started);
  const usage = proc.resourceUsage();
  server.stop(true);
  const cpuMs = usage ? Math.round((Number(usage.cpuTime.user) + Number(usage.cpuTime.system)) / 1000) : -1;
  let result: any = null;
  try {
    result = JSON.parse(stdout);
  } catch {}
  const trace = traced ? readFileSync(tracePath, "utf8") : "";
  const run: Run = { scenario: scenario.name, code, killed: timedOut || proc.signalCode === "SIGKILL", stdout, stderr, result, issued, summaries, progress, trace, folder: sessionFolder(home), cpuMs, wallMs };
  writeJson(join(root, "run.json"), { ...run, trace: undefined, stdout: undefined });
  return run;
}

function expectFinishedTurn(run: Run) {
  expect(run.code).toBe(0);
  expect(run.stderr).not.toMatch(/panic|reached unreachable|Segmentation fault|error\(/);
  expect(run.result?.final_output).toBe(DONE);
  const calls = run.result?.tool_calls ?? [];
  expect(calls.length).toBe(run.issued.length);
  const failed = (list: boolean[]) => list.filter(Boolean).length;
  expect(failed(calls.map((call: any) => call.status === "error"))).toBe(failed(run.issued.map((call) => call.fails)));
  const disk = diskTurn(run.folder, run.killed);
  expect(disk.ended).toBe(true);
  expect(disk.superseded).toBe(0);
  expect(disk.calls).toEqual(run.issued.map((call) => call.id));
  expectStampsAreMadeTimes(run);
}

function expectStampsAreMadeTimes(run: Run) {
  const sent = new Map(run.issued.map((call) => [call.id, call.at]));
  const disk = diskTurn(run.folder, run.killed);
  disk.calls.forEach((id, index) => {
    const at = sent.get(id);
    expect(at).toBeDefined();
    expect({ id, stamp: disk.stamps[index]! >= at! }).toEqual({ id, stamp: true });
    expect({ id, stamp: disk.stamps[index]! <= disk.written[index]! }).toEqual({ id, stamp: true });
  });
}

function logShape(run: Run) {
  const disk = diskTurn(run.folder, run.killed);
  const compacted = readFileSync(join(run.folder, "log.jsonl"), "utf8").split("\n").filter((line) => line.includes('"kind":"compacted"')).length;
  return { superseded: disk.superseded, calls: disk.calls, ended: disk.ended, compacted, summaries: run.summaries, tools: run.result?.tool_calls?.length, final: run.result?.final_output };
}

function observationsOf(run: Run): Observation[] {
  const decided = decisions(run.trace).map((decision, index) => ({
    ...decision,
    least: Math.max(0, ...run.progress.filter((point) => point.decisions <= index).map((point) => point.issued)),
    arrived: run.progress.find((point) => point.decisions > index)?.issued ?? run.issued.length,
  }));
  const disk = diskObservation(run.folder, run.killed);
  return [...decided, { ...disk, least: 0, arrived: run.issued.length }];
}

const kept = new Map<string, { observations: Observation[]; order: string[] }>();

for (const scenario of scenarios) {
  test(`${scenario.name}: the turn is a behavior of TurnStream, and no rebuild reparses`, async () => {
    const run = await runTurn(scenario, binary, true);
    expectFinishedTurn(run);
    const observations = observationsOf(run);
    const order = run.issued.map((call) => call.id);
    kept.set(scenario.name, { observations, order });
    const verdict = await checkTrace(observations, order, join(artifacts, `${scenario.name}-tlc`));
    expect({ verdict: verdict.verdict, detail: verdict.detail }).toMatchObject({ verdict: "ACCEPTED" });
    expect(observations.reduce((sum, o) => sum + o.reparsed, 0)).toBe(0);
  }, TIMEOUT);
}

test("planted changes to a kept run are rejected, and no decisions are no evidence", async () => {
  const run = kept.get("sequential");
  expect(run).toBeDefined();
  const { observations, order } = run!;
  const decided = observations.filter((o) => o.phase !== "disk");
  const middle = decided.findIndex((o, index) => index > 2 && o.phase === "stream" && o.results > 0);
  expect(middle).toBeGreaterThan(0);
  const disk = observations.length - 1;
  const commit = observations.findIndex((o) => o.phase === "commit");
  const plant = (name: string, change: (copy: Observation[]) => Observation[]) => ({
    name,
    observations: change(observations.map((o) => ({ ...o, calls: [...o.calls] }))),
  });
  const planted = [
    plant("a rebuild that needed the parser", (copy) => (copy[middle]!.reparsed = 1, copy)),
    plant("a stream that did not stand", (copy) => (copy[middle]!.stood = false, copy)),
    plant("a result that never arrived", (copy) => (copy[middle]!.results += order.length, copy)),
    plant("a superseded marker on disk", (copy) => (copy[disk]!.superseded = 1, copy)),
    plant("two results swapped on disk", (copy) => {
      const calls = copy[disk]!.calls;
      [calls[0], calls[1]] = [calls[1]!, calls[0]!];
      return copy;
    }),
    plant("a result missing on disk", (copy) => (copy[disk]!.calls.pop(), copy)),
    plant("no commit", (copy) => copy.filter((_, index) => index !== commit)),
  ];
  const verdicts: Record<string, string> = {};
  for (const { name, observations: changed } of planted) {
    const verdict = await checkTrace(changed, order, join(artifacts, `planted-${name.replaceAll(" ", "-")}`));
    verdicts[name] = verdict.verdict;
  }
  writeJson(join(artifacts, "planted.json"), verdicts);
  for (const name of Object.keys(verdicts)) expect(`${name}: ${verdicts[name]}`).toBe(`${name}: REJECTED`);

  const empty = await checkTrace([observations[disk]!], order, join(artifacts, "planted-empty"));
  expect(empty.verdict).toBe("TOOL_ERROR");
}, TIMEOUT);

test(`a ${STRESS_STEPS}-step turn is a behavior of TurnStream, and no rebuild reparses`, async () => {
  const run = await runTurn(stress, binary, true);
  expectFinishedTurn(run);
  const observations = observationsOf(run);
  const order = run.issued.map((call) => call.id);
  const verdict = await checkTrace(observations, order, join(artifacts, "stress-tlc"));
  expect({ verdict: verdict.verdict, detail: verdict.detail }).toMatchObject({ verdict: "ACCEPTED" });
  expect(observations.reduce((sum, o) => sum + o.reparsed, 0)).toBe(0);

  const report: Record<string, unknown> = { steps: STRESS_STEPS };
  const untraced = await runTurn(stress, binary, false);
  expectFinishedTurn(untraced);
  report.candidate = { binary, cpuMs: untraced.cpuMs, wallMs: untraced.wallMs };
  const baseBin = process.env.FX_TLA_BASE_BIN;
  if (baseBin) {
    const base = await runTurn(stress, baseBin, false);
    expectFinishedTurn(base);
    report.base = { binary: baseBin, cpuMs: base.cpuMs, wallMs: base.wallMs };
    report.cpuRatio = Number((untraced.cpuMs / base.cpuMs).toFixed(3));
    report.wallRatio = Number((untraced.wallMs / base.wallMs).toFixed(3));
  }
  writeJson(join(artifacts, "stress.json"), report);
  console.log(JSON.stringify(report));
}, TIMEOUT);

test("a turn that compacts mid-turn keeps every result in its log, supersedes nothing, and never reparses", async () => {
  const run = await runTurn(compaction, binary, true);
  expectFinishedTurn(run);
  let cuts = 0;
  for (const line of run.trace.split("\n")) {
    if (line.includes("event=sessions_v2_compaction_cut ")) cuts += 1;
    const [decision] = decisions(line);
    if (!decision) continue;
    expect(decision.stood).toBe(true);
    expect(decision.reparsed).toBe(0);
  }
  expect(cuts).toBeGreaterThan(0);
  const shape = logShape(run);
  expect(shape.compacted).toBeGreaterThan(0);
  const ids = run.issued.map((call) => call.id);
  const verdict = await checkTrace(observationsOf(run), ids, join(artifacts, "compaction-tlc"));
  expect({ verdict: verdict.verdict, detail: verdict.detail }).toMatchObject({ verdict: "ACCEPTED" });
  writeJson(join(artifacts, "compaction.json"), { cuts, shape });

  const baseBin = process.env.FX_TLA_BASE_BIN;
  if (baseBin) {
    const base = await runTurn(compaction, baseBin, false);
    expect(base.code).toBe(0);
    expect(logShape(base)).toEqual(shape);
  }
}, TIMEOUT);

for (let walk = 1; walk <= WALKS; walk++) {
  const scenario = randomWalk(SEED, walk);
  test(`random walk ${walk} from seed ${SEED} is a behavior of TurnStream, and no rebuild reparses`, async () => {
    const run = await runTurn(scenario, binary, true);
    expect(run.code).toBe(0);
    expect(run.stderr).not.toMatch(/panic|reached unreachable|Segmentation fault|error\(/);
    expect(run.result?.final_output).toBe(DONE);
    expectFinishedTurn(run);
    const observations = observationsOf(run);
    expect(observations.reduce((sum, o) => sum + o.reparsed, 0)).toBe(0);
    const verdict = await checkTrace(observations, run.issued.map((call) => call.id), join(artifacts, `${scenario.name}-tlc`));
    writeJson(join(artifacts, `${scenario.name}.json`), { compacting: scenario.contextWindow !== undefined, steps: scenario.steps, summaries: run.summaries, verdict: verdict.verdict });
    expect({ verdict: verdict.verdict, detail: verdict.detail }).toMatchObject({ verdict: "ACCEPTED" });
  }, TIMEOUT);
}
