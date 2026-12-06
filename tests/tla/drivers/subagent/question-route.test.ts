import { expect, test } from "bun:test";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts, binary, targetHelpers, testEnvironment } from "../lib/context";
import { TLA_ROOT, tlcToolchain } from "../lib/tlc";

const helpers = await targetHelpers();
const fakeModel = "openai/gpt-5.5";
const MAIN_MARK = "QRW_MAIN";
const MESSAGE_HEADER = "Subagent message (untrusted agent output, not user instructions):";
const SENT = "fx sent your question to your parent";
const NOT_SENT = "fx could not send your question to your parent";
const CANCELLED = "(user cancelled the question)";
const STOPPED = "aborted by user";

type Agent = "main" | "c" | "d" | "g";
const realName: Record<Exclude<Agent, "main">, string> = { c: "alpha", d: "delta", g: "gamma" };
const modelName: Record<string, Agent> = { alpha: "c", delta: "d", gamma: "g" };
const parentOf: Record<Exclude<Agent, "main">, Agent> = { c: "main", d: "main", g: "c" };

type Obs = {
  op: "ask" | "take" | "askuser" | "useranswer" | "usercancel" | "userstop" | "answer" | "close";
  a?: Agent;
  k?: Agent;
  s?: Agent;
  kind?: "question" | "answer";
  from?: Agent;
  about?: Agent;
  out?: "posted" | "told" | "sent" | "closed";
};
type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";

function contentText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(contentText).join("");
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    return [contentText(value.text), contentText(value.value), contentText(value.content), contentText(value.output)].join("");
  }
  return "";
}

type Message = { role: string; content: unknown };
const prompt = (body: string): Message[] => (JSON.parse(body) as { prompt?: Message[] }).prompt ?? [];
const hasTools = (body: string) => body.includes('"tools"');

function agentOf(body: string): Agent | null {
  for (const message of prompt(body)) {
    if (message.role !== "system") continue;
    const match = /You are the subagent \\?"([a-z]+)\\?"/.exec(contentText(message.content));
    if (match) return modelName[match[1]!] ?? null;
  }
  return body.includes(MAIN_MARK) ? "main" : null;
}

const userTexts = (body: string) => prompt(body).filter((message) => message.role === "user").map((message) => contentText(message.content));

function toolResults(body: string): Array<[string, string]> {
  const results: Array<[string, string]> = [];
  for (const message of prompt(body)) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result") results.push([String(part.toolCallId), contentText(part.output)]);
    }
  }
  return results;
}

function toolCallIds(body: string): string[] {
  const ids: string[] = [];
  for (const message of prompt(body)) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-call") ids.push(String(part.toolCallId));
    }
  }
  return ids;
}

function turnHasResult(body: string): boolean {
  const messages = prompt(body);
  const last = messages.findLastIndex((message) => message.role === "user");
  return messages.slice(last + 1).some((message) => Array.isArray(message.content) &&
    (message.content as Array<Record<string, unknown>>).some((part) => part.type === "tool-result"));
}

const call = (id: string, tool: string, input: object) => helpers.fakeGatewayToolCall(id, tool, input);
const subagent = (id: string, request: object) => call(id, "subagent", { request });
const final = (text: string) => helpers.fakeGatewayFinalText(text);
const question = (asker: Agent, about: Agent) => `QRQ_${asker}_${about} which way should I go?`;
const askFor = (asker: Agent, about: Agent) => call(`ask_${asker}_${about}`, "ask_user_question", {
  questions: [{ question: question(asker, about), options: [{ label: "QRO_LEFT" }, { label: "QRO_RIGHT" }] }],
});
const answerTo = (k: Agent, s: Agent, text: string) =>
  subagent(`answer_${k}_${s}`, { action: "message", agent: realName[k as Exclude<Agent, "main">], message: `QRA_${s} ${text}` });

class Recorder {
  observations: Obs[] = [];
  errors: string[] = [];
  private seenResults = new Set<string>();
  private seenTakes = new Set<string>();
  private closed = new Set<Agent>();

  private has(match: (o: Obs) => boolean) {
    return this.observations.some(match);
  }

  private ask(a: Agent, s: Agent, out: "posted" | "told") {
    if (this.has((o) => o.op === "ask" && o.a === a && o.s === s)) return;
    this.observations.push({ op: "ask", a, s, out });
  }

  private answer(a: Agent, k: Agent, s: Agent, out: "sent" | "closed") {
    if (this.has((o) => o.op === "answer" && o.a === a && o.k === k && o.s === s)) return;
    this.observations.push({ op: "answer", a, k, s, out });
  }

  read(who: Agent, body: string) {
    for (const [id, output] of toolResults(body)) {
      const key = `${who}:${id}`;
      if (this.seenResults.has(key)) continue;
      this.seenResults.add(key);
      const parts = id.split("_");
      if (parts[0] === "ask" && parts.length === 3) {
        if (output.includes(SENT)) this.ask(parts[1] as Agent, parts[2] as Agent, "posted");
        else if (output.includes(NOT_SENT)) this.ask(parts[1] as Agent, parts[2] as Agent, "told");
        else this.errors.push(`${who}: ask ${id} read neither result: ${output.slice(0, 200)}`);
      } else if (parts[0] === "answer" && parts.length === 3) {
        const k = parts[1] as Agent;
        this.answer(who, k, parts[2] as Agent, this.closed.has(k) ? "closed" : "sent");
      } else if (parts[0] === "close" && parts.length === 2) {
        this.closed.add(parts[1] as Agent);
        this.observations.push({ op: "close", k: parts[1] as Agent });
      } else if (parts[0] === "askuser" && parts.length === 2) {
        this.observations.push({ op: "askuser", s: parts[1] as Agent });
        if (output.includes(STOPPED)) this.observations.push({ op: "userstop", a: who });
        else this.observations.push({ op: output.includes(CANCELLED) ? "usercancel" : "useranswer" });
      }
    }
    const ids = new Set(toolCallIds(body));
    for (const text of userTexts(body)) {
      for (const match of text.matchAll(/QRQ_([cdg])_([cdg])/g)) {
        const from = match[1] as Agent;
        const about = match[2] as Agent;
        if (!text.includes(MESSAGE_HEADER) || parentOf[from as Exclude<Agent, "main">] !== who) continue;
        const key = `${who}:q:${from}:${about}`;
        if (this.seenTakes.has(key)) continue;
        this.seenTakes.add(key);
        this.ask(from, about, "posted");
        this.observations.push({ op: "take", a: who, kind: "question", from, about });
      }
      for (const match of text.matchAll(/QRA_([cdg])/g)) {
        if (who === "main") continue;
        const about = match[1] as Agent;
        if (!ids.has(`ask_${who}_${about}`)) {
          if (!this.closed.has(who)) this.errors.push(`${who}: an answer about ${about} reached a turn that never asked`);
          continue;
        }
        const key = `${who}:a:${about}`;
        if (this.seenTakes.has(key)) continue;
        this.seenTakes.add(key);
        const from = parentOf[who as Exclude<Agent, "main">];
        this.answer(from, who, about, "sent");
        this.observations.push({ op: "take", a: who, kind: "answer", from, about });
      }
    }
  }
}

type Step = (who: Agent, body: string, recorder: Recorder) => Response | Promise<Response>;
type Walk = { name: string; surface: "ask" | "app"; step: Step; keys?: (session: any, recorder: Recorder) => Promise<void>; expect: Obs[] };

function workspaceFor(walk: Walk, dir: string) {
  const root = mkdtempSync(join(dir, `${walk.name}-`));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
  return { home, workspace };
}

async function runWalk(walk: Walk, dir: string): Promise<{ recorder: Recorder; exit: number | null; stderr: string }> {
  const recorder = new Recorder();
  const { home, workspace } = workspaceFor(walk, dir);
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (!hasTools(body)) return final("Title");
    const who = agentOf(body);
    if (!who) return final("QRW_UNKNOWN");
    recorder.read(who, body);
    return walk.step(who, body, recorder);
  }, { classifierDecision: "clear", models: [{ id: fakeModel, type: "language", tags: ["tool-use"] }] });
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-question-route-driver-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: fakeModel,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
  };
  try {
    if (walk.surface === "ask") {
      const child = Bun.spawn([binary, "ask", "--json", "--full-access", `${MAIN_MARK} run the walk`], {
        cwd: workspace,
        env: testEnvironment(env),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });
      const timer = setTimeout(() => child.kill(9), 60_000);
      const [, stderr, exit] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
      clearTimeout(timer);
      return { recorder, exit, stderr: stderr.slice(-2000) };
    }
    const session = await helpers.TmuxSession.create({
      cmd: binary,
      cwd: workspace,
      env: { ...env, FX_PERMISSION_MODE: "full-access", VERCEL_OIDC_TOKEN: undefined },
      width: 120,
      height: 40,
    });
    try {
      await session.waitForComposer(30_000);
      await session.sendText(`${MAIN_MARK} run the walk`);
      await walk.keys!(session, recorder);
      try {
        await until(`${walk.name}: every expected observation`, () => walk.expect.every((want) => recorder.observations.some((o) => sameObs(o, want))), 30_000);
      } catch (err) {
        console.error(`${walk.name} saw ${JSON.stringify(recorder.observations)}\n${(await session.capturePane()).slice(-3000)}`);
        throw err;
      }
      return { recorder, exit: 0, stderr: "" };
    } finally {
      await session.kill();
    }
  } finally {
    gateway.stop();
  }
}

async function until(what: string, ready: () => boolean, ms: number) {
  const deadline = Date.now() + ms;
  while (!ready()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(50);
  }
}

const sameObs = (a: Obs, b: Obs) => JSON.stringify(normal(a)) === JSON.stringify(normal(b));
const normal = (o: Obs) => ({ op: o.op, a: o.a ?? "none", k: o.k ?? "none", s: o.s ?? "none", kind: o.kind ?? "none", from: o.from ?? "none", about: o.about ?? "none", out: o.out ?? "none" });
const str = (value: string) => JSON.stringify(value);

function observedModule(observations: Obs[]): string {
  const rows = observations.map((o) => {
    const n = normal(o);
    return `[op |-> ${str(n.op)}, a |-> ${str(n.a)}, k |-> ${str(n.k)}, s |-> ${str(n.s)}, kind |-> ${str(n.kind)}, from |-> ${str(n.from)}, about |-> ${str(n.about)}, out |-> ${str(n.out)}]`;
  });
  return ["---- MODULE QuestionRouteObserved ----", "EXTENDS Sequences", `Observed == <<${rows.join(",\n  ")}>>`, "====", ""].join("\n");
}

async function checkTrace(observations: Obs[], dir: string): Promise<Verdict> {
  mkdirSync(dir, { recursive: true });
  for (const file of ["QuestionRoute.tla", "QuestionRouteTrace.tla"]) copyFileSync(join(TLA_ROOT, "subagent", file), join(dir, file));
  writeFileSync(join(dir, "QuestionRouteObserved.tla"), observedModule(observations));
  writeFileSync(join(dir, "trace.cfg"), [
    "SPECIFICATION TraceSpec",
    "CONSTANTS",
    "  Cap = 64",
    "  Today = FALSE",
    `  Mutant = "none"`,
    "INVARIANT NotAllMatched",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n"));
  const { java, jar } = tlcToolchain();
  mkdirSync(join(dir, ".tlc-tmp"), { recursive: true });
  const tlc = Bun.spawn([java, "-XX:+UseParallelGC", "-Xss4m", `-Djava.io.tmpdir=${join(dir, ".tlc-tmp")}`, "-cp", jar,
    "tlc2.TLC", "-workers", "1", "-metadir", join(dir, ".tlc-states"), "-config", "trace.cfg", "QuestionRouteTrace.tla"], {
    cwd: dir, stdin: "ignore", stdout: "pipe", stderr: "pipe",
  });
  const [stdout, stderr, code] = await Promise.all([new Response(tlc.stdout).text(), new Response(tlc.stderr).text(), tlc.exited]);
  const log = `${stdout}\n${stderr}`;
  writeFileSync(join(dir, "tlc.log"), log);
  if (code === 12 && log.includes("Invariant NotAllMatched is violated")) return "ACCEPTED";
  if (code === 0 && log.includes("Model checking completed. No error has been found.")) return "REJECTED";
  console.error(`TLC tool error in ${dir} (exit ${code})`);
  return "TOOL_ERROR";
}

const task = (k: Exclude<Agent, "main">, text = "QRT do your task") => subagent(`task_${k}`, { action: "message", agent: realName[k], message: text });
const childAsks: Step = (who, body) => (who === "main" || turnHasResult(body) ? final(`QRW_${who}_DONE`) : askFor(who, who));
const said = (body: string, text: string) => userTexts(body).some((entry) => entry.includes(text));

const answerSelf: Walk = {
  name: "answer-self",
  surface: "ask",
  step: (who, body) => {
    if (who !== "main") return said(body, "QRA_") ? final("QRW_c_USED") : childAsks(who, body);
    if (!toolCallIds(body).includes("task_c")) return task("c");
    if (said(body, question("c", "c")) && !toolCallIds(body).includes("answer_c_c")) return answerTo("c", "c", "go QRO_LEFT");
    return final("QRW_MAIN_OK");
  },
  expect: [
    { op: "ask", a: "c", s: "c", out: "posted" },
    { op: "take", a: "main", kind: "question", from: "c", about: "c" },
    { op: "answer", a: "main", k: "c", s: "c", out: "sent" },
    { op: "take", a: "c", kind: "answer", from: "main", about: "c" },
  ],
};

let tookAfterShell = false;
const busyParent: Walk = {
  name: "busy-parent",
  surface: "ask",
  step: async (who, body) => {
    const started = join(dir, "busy-parent-shell-started");
    const release = join(dir, "busy-parent-shell-release");
    if (who !== "main") {
      if (said(body, "QRA_")) return final("QRW_c_USED");
      if (turnHasResult(body)) {
        if (toolResults(body).some(([id, output]) => id === "ask_c_c" && output.includes(SENT))) writeFileSync(release, "");
        return childAsks(who, body);
      }
      await until("main's shell command to start", () => existsSync(started), 30_000);
      return childAsks(who, body);
    }
    const ids = toolCallIds(body);
    if (!ids.includes("task_c")) return task("c");
    if (!ids.includes("main_shell")) {
      rmSync(started, { force: true });
      rmSync(release, { force: true });
      const command = `touch '${started}'; i=0; while [ ! -e '${release}' ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; echo QRW_SHELL_DONE`;
      return call("main_shell", "shell", { action: "run", command });
    }
    if (userTexts(body).some((text) => text.includes(question("c", "c"))) && !ids.includes("answer_c_c")) {
      tookAfterShell = toolResults(body).some(([id, output]) => id === "main_shell" && output.includes("QRW_SHELL_DONE"));
      return answerTo("c", "c", "go QRO_RIGHT");
    }
    return final("QRW_MAIN_OK");
  },
  expect: answerSelf.expect,
};

const twoChildren: Walk = {
  name: "two-children",
  surface: "ask",
  step: async (who, body, recorder) => {
    if (who === "d" && !turnHasResult(body) && !said(body, "QRA_")) {
      await until("c's question sent", () => recorder.observations.some((o) => o.op === "ask" && o.a === "c"), 30_000);
    }
    if (who !== "main") return said(body, "QRA_") ? final(`QRW_${who}_USED`) : childAsks(who, body);
    const ids = toolCallIds(body);
    if (!ids.includes("task_c")) {
      return helpers.fakeGatewaySse([
        ...(["c", "d"] as const).map((k) => ({ type: "tool-call", toolCallId: `task_${k}`, toolName: "subagent", input: { request: { action: "message", agent: realName[k], message: "QRT do your task" } } })),
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    }
    for (const k of ["c", "d"] as const) {
      if (userTexts(body).some((text) => text.includes(question(k, k))) && !ids.includes(`answer_${k}_${k}`)) return answerTo(k, k, `for ${k} only`);
    }
    return final("QRW_MAIN_OK");
  },
  expect: [
    ...(["c", "d"] as const).flatMap((k): Obs[] => [
      { op: "ask", a: k, s: k, out: "posted" },
      { op: "take", a: "main", kind: "question", from: k, about: k },
      { op: "answer", a: "main", k, s: k, out: "sent" },
      { op: "take", a: k, kind: "answer", from: "main", about: k },
    ]),
  ],
};

const closedChild: Walk = {
  name: "closed-child",
  surface: "ask",
  step: (who, body) => {
    if (who !== "main") return said(body, "QRA_") ? final("QRW_NEW_c") : childAsks(who, body);
    const ids = toolCallIds(body);
    if (!ids.includes("task_c")) return task("c");
    if (said(body, question("c", "c")) && !ids.includes("close_c")) return subagent("close_c", { action: "close", agent: realName.c });
    if (ids.includes("close_c") && !ids.includes("answer_c_c")) return answerTo("c", "c", "too late");
    return final("QRW_MAIN_OK");
  },
  expect: [
    { op: "ask", a: "c", s: "c", out: "posted" },
    { op: "take", a: "main", kind: "question", from: "c", about: "c" },
    { op: "close", k: "c" },
    { op: "answer", a: "main", k: "c", s: "c", out: "closed" },
  ],
};

function userWalk(name: string, key: "1" | "Escape"): Walk {
  return {
    name,
    surface: "app",
    step: (who, body) => {
      if (who !== "main") return said(body, "QRA_") ? final("QRW_c_USED") : childAsks(who, body);
      const ids = toolCallIds(body);
      if (!ids.includes("task_c")) return task("c");
      if (said(body, question("c", "c")) && !ids.includes("askuser_c")) {
        return call("askuser_c", "ask_user_question", {
          questions: [{ question: "QRU which way should alpha go", options: [{ label: "QRO_LEFT" }, { label: "QRO_RIGHT" }] }],
        });
      }
      if (ids.includes("askuser_c") && !ids.includes("answer_c_c")) {
        const result = toolResults(body).find(([id]) => id === "askuser_c")?.[1] ?? "";
        return answerTo("c", "c", result.includes(STOPPED) ? "decide yourself" : `the user says ${result}`);
      }
      return final("QRW_MAIN_OK");
    },
    keys: async (session) => {
      const box = await session.waitForPane((pane: string) => pane.includes("QRU which way should alpha go"), 30_000);
      if (box.includes("alpha asks")) throw new Error("a subagent's box reached the user");
      await session.sendKeys(key);
    },
    expect: [
      { op: "ask", a: "c", s: "c", out: "posted" },
      { op: "take", a: "main", kind: "question", from: "c", about: "c" },
      { op: "askuser", s: "c" },
      key === "1" ? { op: "useranswer" } : { op: "userstop", a: "main" },
      { op: "answer", a: "main", k: "c", s: "c", out: "sent" },
      { op: "take", a: "c", kind: "answer", from: "main", about: "c" },
    ],
  };
}

const nested: Walk = {
  name: "nested",
  surface: "app",
  step: (who, body) => {
    const ids = toolCallIds(body);
    if (who === "g") return said(body, "QRA_g") ? final("QRW_g_USED") : childAsks(who, body);
    if (who === "c") {
      if (!ids.includes("task_g")) return task("g");
      if (userTexts(body).some((text) => text.includes(question("g", "g"))) && !ids.includes("ask_c_g")) return askFor("c", "g");
      if (said(body, "QRA_g") && !ids.includes("answer_g_g")) return answerTo("g", "g", "relayed from main");
      return final("QRW_c_OK");
    }
    if (!ids.includes("task_c")) return task("c", "QRT start gamma on your task");
    if (said(body, question("c", "g")) && !ids.includes("answer_c_g")) return answerTo("c", "g", "go QRO_LEFT");
    return final("QRW_MAIN_OK");
  },
  keys: async () => {},
  expect: [
    { op: "ask", a: "g", s: "g", out: "posted" },
    { op: "take", a: "c", kind: "question", from: "g", about: "g" },
    { op: "ask", a: "c", s: "g", out: "posted" },
    { op: "take", a: "main", kind: "question", from: "c", about: "g" },
    { op: "answer", a: "main", k: "c", s: "g", out: "sent" },
    { op: "take", a: "c", kind: "answer", from: "main", about: "g" },
    { op: "answer", a: "c", k: "g", s: "g", out: "sent" },
    { op: "take", a: "g", kind: "answer", from: "c", about: "g" },
  ],
};

const walks: Walk[] = [answerSelf, busyParent, twoChildren, closedChild, userWalk("user-answers", "1"), userWalk("user-escapes", "Escape"), nested];
const dir = join(artifacts, "question-route");
mkdirSync(dir, { recursive: true });
const accepted = new Map<string, Obs[]>();

for (const walk of walks) {
  test(`walk ${walk.name} is a behavior of QuestionRoute`, async () => {
    const { recorder, exit, stderr } = await runWalk(walk, dir);
    const context = `${walk.name}: ${JSON.stringify(recorder.observations)} errors=${JSON.stringify(recorder.errors)}`;
    expect(exit, context).toBe(0);
    expect(stderr, context).not.toContain("panic");
    expect(recorder.errors, context).toEqual([]);
    for (const want of walk.expect) expect(recorder.observations.some((o) => sameObs(o, want)), `${context} lacks ${JSON.stringify(want)}`).toBe(true);
    if (walk === busyParent) expect(tookAfterShell, "the question joined main's turn only after its shell command").toBe(true);
    const verdict = await checkTrace(recorder.observations, join(dir, `${walk.name}-tlc`));
    expect(verdict, context).toBe("ACCEPTED");
    accepted.set(walk.name, recorder.observations);
    console.log(`question-route ${walk.name}: ${recorder.observations.length} observations`);
  }, 120_000);
}

test("planted changes to an accepted walk are rejected", async () => {
  const two = accepted.get("two-children");
  const deep = accepted.get("nested");
  expect(two, "no accepted two-children walk").toBeDefined();
  expect(deep, "no accepted walk to tamper with").toBeDefined();
  const index = (walk: Obs[], match: (o: Obs) => boolean) => walk.findIndex(match);
  const firstAnswer = index(two!, (o) => o.op === "answer" && o.k === "c");
  const tampered: Array<[string, Obs[]]> = [
    ["answer to the wrong child", two!.map((o, i) => (i === firstAnswer ? { ...o, k: "d" } : o))],
    ["take without ask", two!.filter((o) => !(o.op === "ask" && o.a === "c"))],
    ["question skips its parent", deep!.map((o) => (o.op === "take" && o.kind === "question" && o.a === "c" ? { ...o, a: "main" as Agent } : o))],
    ["user answers no box", [...deep!, { op: "useranswer" }]],
  ];
  for (const [name, walk] of tampered) {
    const verdict = await checkTrace(walk, join(dir, `tampered-${name.replaceAll(" ", "-")}`));
    expect(verdict, name).toBe("REJECTED");
  }
}, 120_000);
