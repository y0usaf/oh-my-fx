
import { existsSync } from "node:fs";
import { FX_BIN } from "../../../evals/eval-helpers";
import { BUSY_REDRAW_MESSAGE, FRAME_BYTES, TIMEOUT, TRANSCRIPT_VIEW_HINT, resetFrames, resumeWithLiveTurn, waitFor, type Scenario } from "../../../e2e/resume-fill-harness";
import type { TmuxSession } from "../../../e2e/tmux-helpers";
import type { FillSteps } from "../../../e2e/resume-fill-harness";

type Action = "ctrl_o" | "resize" | "keys" | "theme";
type Walk = {
  send: Scenario["send"];
  tool: NonNullable<Scenario["tool"]>;
  during: Action[];
  esc: boolean;
};

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  if (at < 0) return fallback;
  const value = Number(process.argv[at + 1]);
  if (!Number.isInteger(value) || value < 0) fail(2, `${name} takes a whole number`);
  return value;
}

const walks = option("--walks", 12);
const seed = option("--seed", 1);
const lines = option("--lines", 2000);
const only = option("--only", 0);
const selfCheck = process.argv.includes("--self-check");
const bin = process.argv.includes("--bin") ? process.argv[process.argv.indexOf("--bin") + 1] : undefined;
const busy = process.argv.includes("--busy");

function generator(start: number) {
  let state = start >>> 0 || 1;
  return (n: number) => {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    return (state >>> 0) % n;
  };
}

function pick<T>(next: (n: number) => number, values: readonly T[]): T {
  return values[next(values.length)]!;
}

function planWalk(next: (n: number) => number): Walk {
  const during: Action[] = [];
  const steps = next(4);
  for (let i = 0; i < steps; i++) during.push(pick(next, ["ctrl_o", "resize", "keys", "theme"] as const));
  return {
    send: pick(next, ["launch", "typed", "picker"] as const),
    tool: pick(next, ["read", "storm"] as const),
    during,
    esc: next(3) === 0,
  };
}

async function changeAndSettle(trace: () => string, change: () => void | Promise<void>, what: string) {
  const before = resetFrames(trace()).planned;
  await change();
  await waitFor(() => {
    const frames = resetFrames(trace());
    return frames.planned > before && frames.committed;
  }, `the replay after ${what}`, TIMEOUT);
}

async function resizeAndSettle(terminal: TmuxSession, trace: () => string, width: number, height: number) {
  await changeAndSettle(trace, () => terminal.resizeWindow(width, height), `a resize to ${width}x${height}`);
}

async function runAction(terminal: TmuxSession, trace: () => string, steps: FillSteps, action: Action) {
  await terminal.waitForComposer(TIMEOUT);
  switch (action) {
    case "ctrl_o":
      await terminal.sendKeys("C-o");
      await terminal.waitForText(TRANSCRIPT_VIEW_HINT, TIMEOUT);
      await terminal.sendKeys("C-o");
      break;
    case "resize":
      await resizeAndSettle(terminal, trace, 70, 30);
      await resizeAndSettle(terminal, trace, 100, 40);
      break;
    case "keys":
      await terminal.sendLiteral("abc");
      await terminal.sendKeys("C-u");
      break;
    case "theme":
      await changeAndSettle(trace, steps.switchTheme, "a theme change");
      break;
  }
  await terminal.waitForComposer(TIMEOUT);
}

const redraws: readonly Action[] = ["resize", "theme"];

async function startRedraw(terminal: TmuxSession, steps: FillSteps, action: Action) {
  await terminal.waitForComposer(TIMEOUT);
  if (action === "resize") await terminal.resizeWindow(70, 30);
  else if (action === "theme") steps.switchTheme();
}

async function checkBusyRedrawWalk(walk: Walk): Promise<string[]> {
  const result = await resumeWithLiveTurn({
    bin,
    busyTerminal: true,
    lines,
    send: walk.send,
    tool: walk.tool,
    expectExit: true,
    duringFill: async (terminal, trace, steps) => {
      for (const action of walk.during) {
        if (redraws.includes(action)) return startRedraw(terminal, steps, action);
        await runAction(terminal, trace, steps, action);
      }
    },
  });
  const problems: string[] = [];
  if (result.exit?.ended !== true) problems.push("ResizeCut: fx did not end after a redraw the busy terminal cut");
  if ((result.exit?.reset_cuts ?? 0) === 0) problems.push("ResizeCut: no redraw was cut");
  if (!result.exit?.stderr.startsWith(`fx: ${BUSY_REDRAW_MESSAGE}\n`)) {
    problems.push(`ResizeCut: fx said ${JSON.stringify(result.exit?.stderr.slice(0, 200))}`);
  }
  return problems;
}

function describeWalk(walk: Walk): string {
  return `send=${walk.send} tool=${walk.tool} during=[${walk.during.join(",")}] esc=${walk.esc}`;
}

async function checkWalk(walk: Walk, hiddenExpected: number): Promise<string[]> {
  if (busy && walk.during.some((action) => redraws.includes(action))) return checkBusyRedrawWalk(walk);
  const result = await resumeWithLiveTurn({
    bin,
    busyTerminal: busy,
    lines,
    send: walk.send,
    tool: walk.tool,
    escThenSecond: walk.esc,
    duringFill: walk.during.length === 0 ? undefined : async (terminal, trace, steps) => {
      for (const action of walk.during) await runAction(terminal, trace, steps, action);
    },
  });
  const problems: string[] = [];
  const { scrollback, frames } = result;
  if (scrollback.history_rows !== lines || scrollback.repeats !== 0 || scrollback.out_of_order !== 0 || scrollback.first_missing.length > 0) {
    problems.push(`ScrollbackOrdered: ${JSON.stringify(scrollback)}`);
  }
  if (result.prompt_rows !== 1) problems.push(`ScrollbackOrdered: the prompt row is in scrollback ${result.prompt_rows} times`);
  if (walk.esc && result.second_rows !== 1) problems.push(`ScrollbackOrdered: the second prompt row is in scrollback ${result.second_rows} times`);
  if (!frames.shown || frames.hidden !== hiddenExpected) {
    problems.push(`LiveShown: shown=${frames.shown} hidden=${frames.hidden} first=${frames.first_hidden}`);
  }
  if (!walk.during.includes("resize") && !walk.during.includes("theme") && frames.largest_write > FRAME_BYTES) {
    problems.push(`FrameBudget: a frame wrote ${frames.largest_write} bytes`);
  }
  return problems;
}

if (!existsSync(FX_BIN)) fail(2, `no fx build at ${FX_BIN}; run zig build first`);

const next = generator(seed);
let mismatches = 0;
const planned: Walk[] = [];
for (let i = 0; i < walks; i++) planned.push(planWalk(next));
for (const [index, walk] of planned.entries()) {
  if (only > 0 && index + 1 !== only) continue;
  const started = performance.now();
  let problems: string[];
  try {
    problems = await checkWalk(walk, 0);
  } catch (err) {
    problems = [`Completes or setup: ${String(err).slice(0, 300)}`];
  }
  const seconds = ((performance.now() - started) / 1000).toFixed(1);
  if (problems.length === 0) {
    console.log(`walk ${index + 1}/${walks} ok ${seconds}s ${describeWalk(walk)}`);
  } else {
    mismatches++;
    console.log(`walk ${index + 1}/${walks} MISMATCH ${seconds}s ${describeWalk(walk)}`);
    for (const problem of problems) console.log(`  ${problem}`);
  }
}

const selfCheckWalk = planned.find((walk) => !(busy && walk.during.some((action) => redraws.includes(action))));
if (selfCheck && selfCheckWalk) {
  let rejected = false;
  try {
    rejected = (await checkWalk(selfCheckWalk, 1)).length > 0;
  } catch {
    rejected = true;
  }
  console.log(`self-check: the planted expectation was ${rejected ? "rejected" : "accepted"}`);
  if (!rejected) mismatches++;
}

const ran = only > 0 ? 1 : walks;
console.log(`${ran - Math.min(mismatches, ran)} of ${ran} walks matched (seed ${seed}, ${lines} lines)`);
process.exit(mismatches === 0 ? 0 : 1);
