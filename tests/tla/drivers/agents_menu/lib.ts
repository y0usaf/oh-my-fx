import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTeardown } from "../../../evals/eval-helpers";
import { binary, targetHelpers, worktree } from "../lib/context";

export const NONE = "none";
export const LIST_HINT = "enter switch";
export const ARMED_HINT = "press delete again to close this";
export const SEARCH_HINT = "esc clear";

export type State = {
  order: string[];
  onScreen: string;
  open: boolean;
  sel: string;
  armed: string;
  origin: string;
  searching: boolean;
  hidden: string[];
  run: string;
  pressed: string;
  act: string;
};

export type CloseKey = "bs" | "del";
export const CLOSE_KEYS: CloseKey[] = ["bs", "del"];
const KEY_NAMES: Record<CloseKey, string> = { bs: "BSpace", del: "DC" };

export const SEARCH_LETTERS = ["a", "b", "e", "f", "g", "l", "m", "p", "t", "x", "z"];

export type WorldOptions = { instances: number; subs: string[]; width?: number; height?: number; label: string };

export function seeded(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function held() {
  let release!: () => void;
  const promise = new Promise<void>((resolve) => (release = resolve));
  return { promise, release };
}

function userTexts(body: string): string[] {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (request.prompt ?? []).filter((message) => message.role === "user").map((message) => {
    if (typeof message.content === "string") return message.content;
    if (!Array.isArray(message.content)) return "";
    return message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("");
  });
}

export function listRows(paneEscapes: string): Array<{ name: string; instance: boolean; selected: boolean }> {
  const rows: Array<{ name: string; instance: boolean; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const row = /^ {2}(?:(fx \d+|main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(plain);
    if (row) rows.push({ name: (row[1] ?? row[2])!, instance: row[1] !== undefined, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

export function listStates(paneEscapes: string): Array<{ name: string; instance: boolean; state: "working" | "idle" }> {
  const rows: Array<{ name: string; instance: boolean; state: "working" | "idle" }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const row = /^ {2}(?:(fx \d+|main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S(.*)$/.exec(plain);
    if (!row) continue;
    const shown = /(?: {2,})(working(?: \d+(?:h\d+m\d+s|m\d+s|s))?|idle|finished|failed|stopped|needs approval|has a question|needs you)(?: {2,}|$)/.exec(row[3] ?? "")?.[1];
    const state = shown?.startsWith("working") ? "working" : shown;
    if (state === undefined) continue;
    if (state !== "working" && state !== "idle" && state !== "finished") throw new Error(`the list shows a row in state "${state}": ${plain}`);
    rows.push({ name: (row[1] ?? row[2])!, instance: row[1] !== undefined, state: state === "working" ? "working" : "idle" });
  }
  return rows;
}

export class World {
  readonly instances: string[];
  readonly subs: string[];
  alive: string[];
  working: Set<string>;
  ids = new Map<string, string>();
  names = new Map<string, string>();
  state!: State;
  readonly log: string;
  private session: any;
  private gateway: any;
  private home = "";
  private workspace = "";
  private holds = new Map<string, ReturnType<typeof held>>();
  private traceMark = 0;
  private drafts = new Map<string, number>();
  steps: State[] = [];
  searchLength = 0;

  constructor(readonly options: WorldOptions, readonly out: string) {
    this.instances = Array.from({ length: options.instances }, (_, i) => `i${i + 1}`);
    this.subs = options.subs;
    this.alive = [...this.instances];
    this.working = new Set(options.subs);
    for (const sub of options.subs) this.holds.set(sub, held());
    mkdirSync(out, { recursive: true });
    this.log = join(out, `${options.label}.log`);
  }

  note(line: string) {
    appendFileSync(this.log, `${line}\n`);
  }

  get tracePath() {
    return join(this.home, "fx-trace.log");
  }

  async start() {
    const helpers = await targetHelpers();
    const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
    const { fakeGatewaySse, startDynamicFakeGateway, FAKE_GATEWAY_MODEL, TmuxSession } = helpers;
    const text = (id: string, delta: string) => fakeGatewaySse([
      { type: "text-delta", id, delta },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
    const toolCall = (id: string, input: object) => fakeGatewaySse([
      { type: "tool-call", toolCallId: id, toolName: "subagent", input },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
    try {
      this.gateway = startDynamicFakeGateway(async (body: string) => {
        const users = userTexts(body);
        if (users.some((user) => user.includes("AM_USER"))) {
          if ((users.at(-1) ?? "").includes('"child_id"')) return text("am_saw", "AM_MAIN_SAW");
          for (const sub of this.subs) {
            if (!body.includes(`"am_spawn_${sub}"`)) {
              return toolCall(`am_spawn_${sub}`, { request: { action: "message", agent: sub, message: `AM_TASK_${sub} wait` } });
            }
          }
          return text("am_ready", "AM_SEEN_i1");
        }
        for (const sub of this.subs) {
          if (users.some((user) => user.includes(`AM_TASK_${sub}`))) {
            await this.holds.get(sub)!.promise;
            return text(`am_done_${sub}`, `AM_DONE_${sub}`);
          }
        }
        return text("am_other", "AM_OTHER");
      });
      this.home = evals.createIsolatedTestHome();
      this.workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-agents-menu-")));
      mkdirSync(join(this.home, ".fx"), { recursive: true });
      this.session = await TmuxSession.create({
        cmd: binary,
        cwd: this.workspace,
        env: {
          HOME: this.home,
          AI_GATEWAY_API_KEY: "fake-agents-menu-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: this.gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: this.gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "auto",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TRACE_LOG: this.tracePath,
          ...(this.options.instances > 1 ? { FX_TEST_INSTANCES: String(this.options.instances) } : {}),
        },
        width: this.options.width ?? 120,
        height: this.options.height ?? 50,
      });
      await this.session.waitForComposer(30_000);
      if (this.subs.length > 0) {
        await this.session.sendText("AM_USER start your subagents");
        await this.session.waitForText("AM_SEEN_i1", 60_000);
        await this.session.waitForComposer(30_000);
      }
    } catch (err) {
      await this.stop(true);
      throw err;
    }
  }

  async stop(bodyFailed = false) {
    for (const hold of this.holds.values()) hold.release();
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

  private trace(): string[] {
    return existsSync(this.tracePath) ? readFileSync(this.tracePath, "utf8").split("\n") : [];
  }

  private switchedIds(lines = this.trace()): string[] {
    const ids: string[] = [];
    for (const line of lines) {
      const match = /event=agent_switched agent=(\S+)/.exec(line);
      if (match) ids.push(match[1]!);
    }
    return ids;
  }

  private onScreen(): string {
    const last = this.switchedIds().at(-1);
    if (last === undefined) return "i1";
    const name = this.names.get(last);
    if (!name) throw new Error(`fx switched to agent ${last}, which no row named`);
    return name;
  }

  async keys(...keys: string[]) {
    for (const key of keys) await this.session.sendKeys(key);
  }

  async settle(events: string[], ms = 3_000) {
    const deadline = Date.now() + ms;
    while (events.length > 0 && Date.now() < deadline) {
      const lines = this.trace();
      if (lines.slice(this.traceMark).some((line) => events.some((event) => line.includes(`event=${event}`)))) break;
      await Bun.sleep(20);
    }
    let last = "";
    for (let quiet = 0; quiet < 3 && Date.now() < deadline + 3_000;) {
      const now = await this.session.capturePaneEscapes();
      quiet = now === last ? quiet + 1 : 0;
      last = now;
      await Bun.sleep(40);
    }
  }

  mark() {
    this.traceMark = this.trace().length;
  }

  private instanceOf(name: string): string {
    const number = name === "main" ? 1 : Number(name.slice(3));
    const id = this.alive[number - 1];
    if (!id) throw new Error(`no open instance for the row ${name}; open: ${this.alive.join(", ")}`);
    return id;
  }

  async observe(act: string): Promise<State> {
    const escapes: string = await this.session.capturePaneEscapes();
    const plain = escapes.replace(/\x1b\[[0-9;]*m/g, "");
    const open = plain.includes(LIST_HINT) || plain.includes(ARMED_HINT);
    const searching = open && plain.includes(SEARCH_HINT);
    const onScreen = this.onScreen();
    let order = this.state?.order ?? [];
    let sel = NONE;
    let hidden: string[] = [];
    if (open) {
      const rows = listRows(escapes);
      const shown = rows.map((row) => (row.instance ? this.instanceOf(row.name) : row.name));
      if (searching) {
        if (shown.some((name) => !order.includes(name)) || shown.join() !== order.filter((name) => shown.includes(name)).join()) {
          throw new Error(`the search shows ${JSON.stringify(shown)}, not a part of ${JSON.stringify(order)}:\n${plain}`);
        }
        hidden = order.filter((name) => !shown.includes(name));
      } else {
        const instanceRows = rows.filter((row) => row.instance).length;
        if (instanceRows !== this.alive.length) {
          throw new Error(`the list shows ${instanceRows} instance rows while ${this.alive.length} are open:\n${plain}`);
        }
        order = shown;
      }
      const selected = rows.findIndex((row) => row.selected);
      if (selected >= 0) sel = shown[selected]!;
      else if (shown.length === 0) sel = onScreen;
    }
    const armed = open && plain.includes(ARMED_HINT) ? sel : NONE;
    const before = this.state?.origin ?? NONE;
    const origin = !open ? NONE : act === "open" ? onScreen : order.includes(before) ? before : NONE;
    const run = open ? (this.state?.run ?? NONE) : NONE;
    return { order, onScreen, open, sel, armed, origin, searching, hidden, run, pressed: NONE, act };
  }

  async calibrate(): Promise<string[]> {
    this.names.set("main", "i1");
    this.ids.set("i1", "main");
    await this.keys("C-x");
    await this.session.waitForText(LIST_HINT, 10_000);
    const first = listRows(await this.session.capturePaneEscapes());
    let k = 0;
    const order = first.map((row) => (row.instance ? this.alive[k++]! : row.name));
    await this.keys("Escape");
    await this.session.waitForPane((pane: string) => !pane.includes(LIST_HINT), 10_000);
    for (let index = 1; index < order.length; index += 1) {
      const before = this.switchedIds().length;
      await this.keys("C-x");
      await this.session.waitForText(LIST_HINT, 10_000);
      await this.moveTo(index);
      await this.keys("Enter");
      const deadline = Date.now() + 10_000;
      for (;;) {
        const ids = this.switchedIds();
        if (ids.length > before) {
          const id = ids.at(-1)!;
          this.ids.set(order[index]!, id);
          this.names.set(id, order[index]!);
          break;
        }
        if (Date.now() > deadline) throw new Error(`no agent_switched after Enter on ${order[index]}`);
        await Bun.sleep(20);
      }
      await this.session.waitForPane((pane: string) => !pane.includes(LIST_HINT), 10_000);
    }
    await this.keys("C-x");
    await this.session.waitForText(LIST_HINT, 10_000);
    await this.moveTo(0);
    await this.keys("Enter");
    await this.session.waitForPane((pane: string) => !pane.includes(LIST_HINT), 10_000);
    await this.settle([], 1_000);
    this.note(`calibrated ids: ${JSON.stringify(Object.fromEntries(this.ids))}`);
    this.state = { order, onScreen: "i1", open: false, sel: NONE, armed: NONE, origin: NONE, searching: false, hidden: [], run: NONE, pressed: NONE, act: "init" };
    if (this.onScreen() !== "i1") throw new Error(`calibration left ${this.onScreen()} on screen`);
    this.steps = [this.state];
    return order;
  }

  private async moveTo(index: number) {
    const from = listRows(await this.session.capturePaneEscapes()).findIndex((row) => row.selected);
    if (from < 0) throw new Error("the open list highlights no row");
    for (let step = from; step < index; step += 1) await this.keys("Down");
    for (let step = from; step > index; step -= 1) await this.keys("Up");
    await this.waitSelectedIndex(index);
  }

  private async waitSelectedIndex(index: number) {
    const deadline = Date.now() + 10_000;
    for (;;) {
      const rows = listRows(await this.session.capturePaneEscapes());
      if (rows.findIndex((row) => row.selected) === index) return;
      if (Date.now() > deadline) {
        const pane = (await this.session.capturePane()) as string;
        throw new Error(`the list never highlighted row ${index + 1}; rows ${JSON.stringify(rows)}:\n${pane}`);
      }
      await Bun.sleep(20);
    }
  }

  release(sub: string) {
    this.holds.get(sub)?.release();
    this.working.delete(sub);
  }

  async waitIdle(sub: string, ms = 15_000) {
    const deadline = Date.now() + ms;
    for (;;) {
      const plain = (await this.session.capturePane()) as string;
      const row = plain.split("\n").find((line) => new RegExp(`^ {2}[\\u251c\\u2514] ${sub} {2,}`).test(line));
      if (row && !/ {2,}working(?: \d+(?:h\d+m\d+s|m\d+s|s))?(?: {2,}|$)/.test(row)) return;
      if (!row && !plain.includes(LIST_HINT) && !plain.includes(ARMED_HINT)) return;
      if (Date.now() > deadline) throw new Error(`${sub} never finished:\n${plain}`);
      await Bun.sleep(40);
    }
  }

  record(next: State) {
    const same = JSON.stringify({ ...next, act: "" }) === JSON.stringify({ ...this.state, act: "" });
    this.state = next;
    if (!same || next.act !== this.steps.at(-1)!.act) this.steps.push(next);
    this.note(`${next.act.padEnd(11)} ${JSON.stringify({ order: next.order, onScreen: next.onScreen, open: next.open, sel: next.sel, armed: next.armed, origin: next.origin, searching: next.searching, hidden: next.hidden, run: next.run, pressed: next.pressed })}`);
  }

  async capture(): Promise<string> {
    return (await this.session.capturePane()) as string;
  }

  async captureEscapes(): Promise<string> {
    return (await this.session.capturePaneEscapes()) as string;
  }

  async paste(text: string) {
    await this.session.pasteText(text);
    this.drafts.set(this.state.onScreen, (this.drafts.get(this.state.onScreen) ?? 0) + text.length);
  }

  async type(text: string) {
    await this.session.sendLiteral(text);
  }

  async command(text: string) {
    for (let left = this.drafts.get(this.state.onScreen) ?? 0; left > 0; left -= 1) await this.session.sendKeys("BSpace");
    this.drafts.delete(this.state.onScreen);
    await this.session.waitForPane((pane: string) => !/\u00b7 ctrl\+x/.test(pane), 10_000);
    await this.session.sendText(text);
  }

  hasDraft(): boolean {
    return (this.drafts.get(this.state.onScreen) ?? 0) > 0;
  }
}

export const STEP_EVENTS: Record<string, string[]> = {
  open: ["agents_menu_opened"],
  down: ["agents_menu_previewed"],
  up: ["agents_menu_previewed", "agents_menu_closed"],
  enter: ["agents_menu_chosen"],
  back: ["agents_menu_back"],
  close: ["agents_menu_closed"],
  search: ["agents_menu_search"],
  arm: ["agents_menu_close_armed"],
  delete: ["subagent_closed", "instance_closed"],
  ignored: ["agents_menu_close_ignored", "agents_menu_close_armed"],
  run: ["agents_menu_search"],
  slash_close: ["instance_closed"],
};

function closeInstance(world: World, target: string) {
  world.alive = world.alive.filter((id) => id !== target);
  if (target === "i1") world.working.clear();
}

function burst(key: string, count: number): string {
  return Array.from({ length: count }, () => key).join(" ");
}

function freshCloseKey(world: World, random: () => number): CloseKey {
  const keys = CLOSE_KEYS.filter((key) => key !== world.state.run);
  return keys[Math.floor(random() * keys.length)]!;
}

export async function perform(world: World, act: string, random: () => number): Promise<State> {
  world.mark();
  const before = world.state;
  let pressed: CloseKey | null = null;
  let run: string | null = null;
  switch (act) {
    case "open": await world.keys(random() < 0.5 || world.hasDraft() ? "C-x" : "Down"); break;
    case "down": await world.keys("Down"); break;
    case "up": await world.keys("Up"); break;
    case "enter": await world.keys("Enter"); break;
    case "back": await world.keys(random() < 0.5 && !world.state.searching ? "Escape" : "C-x"); break;
    case "close": await world.paste("am-paste "); break;
    case "search": {
      const roll = random();
      if (world.state.searching && roll < 0.25) {
        await world.keys("BSpace");
        pressed = "bs";
        run = "bs";
        world.searchLength = Math.max(0, world.searchLength - 1);
      } else if (world.state.searching && roll < 0.4) {
        await world.keys("Escape");
        world.searchLength = 0;
      } else {
        await world.type(SEARCH_LETTERS[Math.floor(random() * SEARCH_LETTERS.length)]!);
        world.searchLength += 1;
      }
      break;
    }
    case "run": {
      const key: CloseKey = random() < 0.5 ? "bs" : "del";
      const extra = 1 + Math.floor(random() * 4);
      if (key === "del") await world.keys(burst("Left", world.searchLength));
      await world.keys(burst(KEY_NAMES[key], world.searchLength + extra));
      pressed = key;
      run = key;
      world.searchLength = 0;
      break;
    }
    case "ignored": {
      const key = before.run as CloseKey;
      await world.keys(KEY_NAMES[key]);
      pressed = key;
      run = key;
      break;
    }
    case "arm": {
      pressed = freshCloseKey(world, random);
      await world.keys(KEY_NAMES[pressed]);
      break;
    }
    case "delete": {
      const target = world.state.sel;
      pressed = freshCloseKey(world, random);
      await world.keys(KEY_NAMES[pressed]);
      if (world.instances.includes(target)) closeInstance(world, target);
      world.working.delete(target);
      break;
    }
    case "slash_close": {
      const target = world.state.onScreen;
      await world.command("/close");
      closeInstance(world, target);
      const gone = target === "i1" ? [target, ...world.subs] : [target];
      world.state = { ...world.state, order: world.state.order.filter((name) => !gone.includes(name)) };
      break;
    }
    default: throw new Error(`no binary step for ${act}`);
  }
  await world.settle(STEP_EVENTS[act] ?? []);
  const shown = await world.observe(act === "run" ? "search" : act);
  if (!shown.searching) world.searchLength = 0;
  if (pressed === null) return { ...shown, run: NONE, pressed: NONE };
  const left = run ?? (before.run === pressed ? pressed : NONE);
  return { ...shown, run: shown.open ? left : NONE, pressed };
}

export function traceModule(world: World, traces: State[][]): string {
  const str = (value: string) => JSON.stringify(value);
  const seq = (items: string[]) => `<<${items.map(str).join(", ")}>>`;
  const state = (s: State) =>
    `[order |-> ${seq(s.order)}, onScreen |-> ${str(s.onScreen)}, open |-> ${s.open ? "TRUE" : "FALSE"}, sel |-> ${str(s.sel)}, armed |-> ${str(s.armed)}, origin |-> ${str(s.origin)}, searching |-> ${s.searching ? "TRUE" : "FALSE"}, hidden |-> {${s.hidden.map(str).join(", ")}}, run |-> ${str(s.run)}, pressed |-> ${str(s.pressed)}, act |-> ${str(s.act)}]`;
  return [
    "---- MODULE TraceData ----",
    "\\* Written by tests/tla/drivers/agents_menu/binary-to-spec.ts for one run.",
    "EXTENDS Sequences",
    `TraceInstanceOrder == ${seq(world.instances)}`,
    `TraceSubs == {${world.subs.map(str).join(", ")}}`,
    `TraceParent == [s \\in TraceSubs |-> "i1"]`,
    `TraceInitOrder == ${seq(traces[0]![0]!.order)}`,
    "Traces == <<",
    traces.map((trace) => `  <<\n${trace.map((s) => `    ${state(s)}`).join(",\n")}\n  >>`).join(",\n"),
    ">>",
    "====",
    "",
  ].join("\n");
}
