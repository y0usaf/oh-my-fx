import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync, watch } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTeardown } from "../../../evals/eval-helpers";
import { binary, targetHelpers, worktree } from "../lib/context";

const TIMEOUT = 120_000;
const SECOND_MODEL = "openai/gpt-5-mini";
const CARD_LENT = "event=wait_card_lent";
const CARD_ANSWERED = "event=wait_card_answered";
const TRACE_FILE_NAME = "fx-trace.log";
const TRACE_SCOPES = "host,subagent,worker,mailbox,input";

type Helpers = Awaited<ReturnType<typeof targetHelpers>>;
type Session = Awaited<ReturnType<Helpers["TmuxSession"]["create"]>>;
type Gateway = ReturnType<Helpers["startDynamicFakeGateway"]>;
type Obs = { event: string; line: string };
type Seen = { body: string; model: string; role: string | null; users: string[] };

function sse(helpers: Helpers, events: object[]): Response {
  return helpers.fakeGatewaySse(events);
}

function text(helpers: Helpers, id: string, delta: string): Response {
  return sse(helpers, [
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function spawnTool(helpers: Helpers, id: string, agent: string, message: string): Response {
  return sse(helpers, [
    { type: "tool-call", toolCallId: id, toolName: "subagent", input: { request: { action: "message", agent, message } } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function refused(): Response {
  return new Response(JSON.stringify({
    error: {
      type: "invalid_request_error",
      message: "Gateway-executed tool(s) are not available for this team: gateway.exa_search.",
    },
  }), { status: 400, headers: { "content-type": "application/json" } });
}

function outOfCredits(): Response {
  return new Response(JSON.stringify({
    error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." },
  }), { status: 402, headers: { "content-type": "application/json" } });
}

function roleOf(body: string): string | null {
  const match = /You are the subagent \\?"([^"\\]+)\\?"/.exec(body);
  return match ? match[1]! : null;
}

function usersOf(body: string): string[] {
  const parsed = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (parsed.prompt ?? [])
    .filter((message) => message.role === "user")
    .map((message) => {
      if (typeof message.content === "string") return message.content;
      if (!Array.isArray(message.content)) return "";
      return message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("");
    });
}

function isMain(body: string): boolean {
  return roleOf(body) === null && usersOf(body).some((text) => text.includes("VW_MAIN"));
}

function seenRequests(gateway: Gateway): Seen[] {
  return (gateway.requests ?? []).map((entry) => ({
    body: entry.body,
    model: entry.headers.get("ai-language-model-id") ?? "",
    role: roleOf(entry.body),
    users: usersOf(entry.body),
  }));
}

function cardDigit(pane: string, label: string): string {
  const row = pane.split("\n").find((line) => line.includes(label));
  const digit = row ? /([1-9])/.exec(row) : null;
  if (!digit) throw new Error(`no choice "${label}" in:\n${pane}`);
  return digit[1]!;
}

const cardShows = (pane: string, name: string) => pane.includes(`${name}: The provider rejected this request`);

function rule(name: string, check: () => void): void {
  try {
    check();
  } catch (err) {
    throw new Error(`${name}: ${(err as Error).message}`, { cause: err });
  }
}

class View {
  home = "";
  workspace = "";
  tracePath = "";
  session: Session | null = null;
  gateway: Gateway | null = null;
  mark = 0;

  constructor(readonly helpers: Helpers, readonly respond: (body: string) => Response | Promise<Response>, readonly instances = 1) {}

  async start() {
    const helpers = this.helpers;
    const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
    try {
      this.home = evals.createIsolatedTestHome();
      this.workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-view-ws-")));
      this.tracePath = join(this.home, TRACE_FILE_NAME);
      this.gateway = helpers.startDynamicFakeGateway((body: string) => this.respond(body), {
        models: [
          { id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: SECOND_MODEL, type: "language", tags: ["tool-use"] },
        ],
      });
      this.session = await helpers.TmuxSession.create({
        cmd: binary,
        cwd: this.workspace,
        env: {
          HOME: this.home,
          AI_GATEWAY_API_KEY: "fake-view-waits-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: this.gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: this.gateway.chatUrl,
          FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "auto",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TRACE_LOG: this.tracePath,
          FX_TRACE_SCOPES: TRACE_SCOPES,
          ...(this.instances > 1 ? { FX_TEST_INSTANCES: String(this.instances) } : {}),
        },
        width: 120,
        height: 40,
      });
      await this.session.waitForComposer(30_000);
    } catch (err) {
      await this.stop(true);
      throw err;
    }
  }

  async stop(bodyFailed = false) {
    const session = this.session;
    const gateway = this.gateway;
    const home = this.home;
    const workspace = this.workspace;
    this.session = undefined;
    this.gateway = undefined;
    this.home = "";
    this.workspace = "";
    await runTeardown(
      [
        ["session.kill", () => session?.kill()],
        ["gateway.stop", () => gateway?.stop()],
        [
          "cleanupIsolatedTestHome",
          async () => {
            if (!home) return;
            const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
            evals.cleanupIsolatedTestHome(home);
          },
        ],
        ["rmSync(workspace)", () => { if (workspace) rmSync(workspace, { recursive: true, force: true }); }],
      ],
      bodyFailed,
    );
  }

  seen(): Seen[] {
    return this.gateway ? seenRequests(this.gateway) : [];
  }

  modelsOfChild(name: string): string[] {
    return this.seen().filter((request) => request.role === name).map((request) => request.model);
  }

  mainModels(): string[] {
    return this.seen().filter((request) => isMain(request.body)).map((request) => request.model);
  }

  lines(): string[] {
    return existsSync(this.tracePath) ? readFileSync(this.tracePath, "utf8").split("\n") : [];
  }

  sinceMark(): string[] {
    return this.lines().slice(this.mark);
  }

  async watch(names: string[], label = names.join(", "), ms = 30_000): Promise<Obs[]> {
    const found = () => this.sinceMark().flatMap((line) =>
      names.filter((name) => line.includes(name)).map((event) => ({ event, line })),
    );
    const controller = AbortSignal.timeout(ms);
    const events = watch(this.home, { signal: controller });
    try {
      const already = found();
      if (already.length > 0) return already;
      for await (const event of events) {
        if (String(event.filename ?? "") !== TRACE_FILE_NAME) continue;
        const seen = found();
        if (seen.length > 0) return seen;
      }
    } catch (err) {
      if (!controller.aborted) throw err;
    } finally {
      events.close();
    }
    await this.dump(`${label}: none of ${names.join(", ")} appeared in the trace`);
    throw new Error(`${label}: none of ${names.join(", ")} appeared in the trace`);
  }

  newMark() {
    this.mark = this.lines().length;
  }

  async pane(ms = 30_000): Promise<string> {
    return await this.session!.capturePane();
  }

  async text(value: string, ms = 30_000, label = value): Promise<string> {
    try {
      return await this.session!.waitForText(value, ms);
    } catch (err) {
      throw new Error(`${label}: ${(err as Error).message}`, { cause: err });
    }
  }

  async matches(pattern: RegExp, what: string, ms = 30_000): Promise<string> {
    try {
      return await this.session!.waitForPane((pane) => pattern.test(pane), ms);
    } catch (err) {
      await this.dump(`the pane never showed ${what}`);
      throw new Error(`${what}: ${(err as Error).message}`, { cause: err });
    }
  }

  async keys(...keys: string[]) {
    for (const key of keys) await this.session!.sendKeys(key);
  }

  async dump(why: string) {
    const pane = await this.session?.capturePane().catch(() => "");
    const tail = this.lines().slice(-60).join("\n");
    console.log(`\n===== ${why} =====\n--- pane ---\n${pane ?? ""}\n--- trace tail ---\n${tail}\n===== end =====\n`);
  }
}

test("ViewWaits: a hidden wait is lent as a card, and its answer reaches that subagent", async () => {
  const helpers = await targetHelpers();
  let childCalls = 0;
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "reviewer") {
      childCalls += 1;
      return childCalls === 1 ? refused() : text(helpers, "child_done", "VW_RETRY_DONE");
    }
    if (!body.includes('"vw_spawn"')) {
      return spawnTool(helpers, "vw_spawn", "reviewer", "VW_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    view.newMark();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    const pane = await view.matches(/reviewer: The provider rejected this request/, "ShownWhenFree: the refused wait is shown as its card");
    rule("FooterQuietForShown: no needs you for the shown card", () => expect(pane).not.toContain("reviewer needs you"));
    const lent = await view.watch([CARD_LENT], "ShownWhenFree: the card's lend in the trace");
    rule("ShownWhenFree: the lend names the child", () => expect(lent.some((obs) => obs.line.includes("agent="))).toBe(true));
    await view.keys(cardDigit(pane, "Retry"));
    const answered = await view.watch([CARD_ANSWERED], "ActionReachesOwner: the card's answer reaches the child");
    rule("ActionReachesOwner: the answer is the card's retry", () => expect(answered.some((obs) => obs.line.includes("choice=retry"))).toBe(true));
    await view.matches(/reviewer finished/, "ActionReachesOwner: the child's request runs again");
    rule("ActionReachesOwner: the child asked twice", () => expect(childCalls).toBe(2));
  } catch (err) {
    await view.dump("ShownWhenFree and ActionReachesOwner: a hidden wait is lent as a card");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: the picker a subagent's answer opens holds its card, and the choice continues its request", async () => {
  const helpers = await targetHelpers();
  let childCalls = 0;
  let resolveAfterMain: () => void = () => {};
  const afterMain = new Promise<void>((resolve) => {
    resolveAfterMain = resolve;
  });
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "payer") {
      childCalls += 1;
      return childCalls === 1 ? outOfCredits() : text(helpers, "child_done", "VW_PAYER_DONE");
    }
    if (isMain(body) && usersOf(body).some((message) => message.includes("VW_MAIN after it"))) {
      resolveAfterMain();
    }
    if (!body.includes('"vw_payer"')) {
      return spawnTool(helpers, "vw_payer", "payer", "VW_PAYER_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    const question = await view.matches(/Switch to another model/, "ShownWhenFree: the out-of-credits picker is shown");
    rule("FooterQuietForShown: no needs you for the shown picker", () => expect(question).not.toContain("payer needs you"));
    view.newMark();
    await view.keys(cardDigit(question, "Switch to another model"));
    const picker = await view.text("/model", 30_000, "CardYieldsToPicker: the model picker opens");
    rule("CardYieldsToPicker: no card under the picker", () => expect(picker).not.toContain("payer: Out of credits"));
    await view.matches(/openai\/gpt-5-mini/, "CardYieldsToPicker: the picker's own list is drawn", 25_000);
    rule("CardYieldsToPicker: no card lent while the picker holds the item", () =>
      expect(view.sinceMark().some((line) => line.includes(CARD_LENT))).toBe(false));
    await view.keys("Down", "Enter");
    await view.matches(new RegExp(`payer continues with ${SECOND_MODEL}`), "ModelChosen: the payer continues with the model the picker took", 25_000);
    await view.matches(/payer finished/, "ModelChosen: the payer's request runs again");
    rule("ActionReachesOwner: the payer asked twice", () => expect(childCalls).toBe(2));
    const childModels = view.modelsOfChild("payer");
    rule("ModelChosen: the payer asked again on a model", () => expect(childModels.length).toBeGreaterThanOrEqual(2));
    rule("ModelChosen: the payer's last request names the picked model", () => expect(childModels.at(-1)).toBe(SECOND_MODEL));
    rule("ModelChosen: the payer's request changed model", () => expect(childModels.at(-1)).not.toBe(childModels[0]!));
    const mainBefore = view.mainModels().length;
    await view.session!.sendText("VW_MAIN after it");
    await afterMain;
    rule("ModelChosen: main's next turn runs", () => expect(view.mainModels().length).toBeGreaterThan(mainBefore));
    rule("ModelChosen: main's own model is untouched", () => expect(view.mainModels().at(-1)).toBe(helpers.FAKE_GATEWAY_MODEL));
  } catch (err) {
    await view.dump("CardYieldsToPicker: the picker holds the card");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: a stop while the card is lent takes it away for good", async () => {
  const helpers = await targetHelpers();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "stuck") return refused();
    if (!body.includes('"vw_stuck"')) {
      return spawnTool(helpers, "vw_stuck", "stuck", "VW_STUCK_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    const pane = await view.matches(/stuck: The provider rejected this request/, "ShownWhenFree: stuck's card is shown");
    view.newMark();
    await view.keys(cardDigit(pane, "Stop stuck"));
    const after = await view.matches(
      /^(?!.*stuck: The provider rejected this request)(?!.*Open stuck's screen).*$/s,
      "NoStaleShown: the card leaves after the stop",
    );
    rule("NoStaleShown: the stopped child's card is gone", () => expect(cardShows(after, "stuck")).toBe(false));
    await view.text("stuck was cancelled", 30_000, "NoStaleShown: the pass that closed the child has run");
    rule("NoStaleShown: no card lent again for the stopped child", () =>
      expect(view.sinceMark().some((line) => line.includes(CARD_LENT))).toBe(false));
    rule("NoStaleShown: no needs you for the stopped child", () => expect(after).not.toContain("stuck needs you"));
  } catch (err) {
    await view.dump("NoStaleShown: a stop while the card is lent");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: the alternate screen hides the card, and it comes back", async () => {
  const helpers = await targetHelpers();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "hidden") return refused();
    if (!body.includes('"vw_hidden"')) {
      return spawnTool(helpers, "vw_hidden", "hidden", "VW_HIDDEN_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    await view.matches(/hidden: The provider rejected this request/, "ShownWhenFree: hidden's card is shown");
    await view.keys("C-o");
    const transcript = await view.text("esc close · pgup/pgdn scroll", 30_000, "HeldUnderAltScreen: the transcript owns the alternate screen");
    rule("HeldUnderAltScreen: no card under the transcript", () => expect(transcript).not.toContain("Open hidden's screen"));
    rule("HeldUnderAltScreen: no card's stop under the transcript", () => expect(transcript).not.toContain("Stop hidden"));
    await view.keys("C-o");
    await view.matches(/hidden: The provider rejected this request/, "HeldUnderAltScreen: the card returns when the alternate screen closes");
  } catch (err) {
    await view.dump("HeldUnderAltScreen: the alternate screen over the card");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: an instance's child shows in that instance's view only", async () => {
  const helpers = await targetHelpers();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "scoped") return refused();
    if (!body.includes('"vw_scoped"')) {
      return spawnTool(helpers, "vw_scoped", "scoped", "VW_SCOPED_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  }, 2);
  try {
    await view.start();
    await view.keys("C-x");
    await view.text("enter switch", 10_000);
    await view.keys("Down", "Enter");
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    await view.matches(/scoped: The provider rejected this request/, "InstanceScope: fx 2 shows its child's card");
    await view.keys("C-x");
    await view.text("enter switch", 10_000);
    await view.keys("Up", "Enter");
    const first = await view.pane();
    rule("InstanceScope: fx 1 shows nothing of fx 2's item", () => expect(cardShows(first, "scoped")).toBe(false));
    await view.keys("C-x");
    await view.text("enter switch", 10_000);
    await view.keys("Down", "Enter");
    await view.matches(/scoped: The provider rejected this request/, "InstanceScope: fx 2 shows its card again");
  } catch (err) {
    await view.dump("InstanceScope: an instance's child");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);
