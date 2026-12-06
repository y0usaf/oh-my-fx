import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { replayGrids } from "./info-panel";
import { readTapeFrames } from "./render-lab/tape";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  composerContains,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  tmuxRawPasteFlags,
} from "./tmux-helpers";

export const TIMEOUT = 30_000;
export const PROMPT = "Read the three files.";
export const PROMPT_ROW = `┃ ${PROMPT}`;
export const SECOND = "Then list them.";
export const DONE = "RESUME_FILL_DONE_7d1";
export const FRAME_BYTES = 160 * 1024;
const LINE_FILL = "alpha beta gamma delta ".repeat(15).trimEnd();
const HISTORY_ROW = /^ {2}history line (\d{5}) /;
const SYNC_END = "\x1b[?2026l";
const RECOVERY_START = "\x18\x1b]8;;\x1b\\\x1b[0m";
export const TRANSCRIPT_VIEW_HINT = "esc close · pgup/pgdn scroll";
export const BUSY_REDRAW_MESSAGE = "the terminal was too busy to take a full redraw, so fx stopped";

export type Scenario = {
  lines: number;
  send: "launch" | "typed" | "picker";
  tool?: "read" | "storm";
  duringFill?: (terminal: TmuxSession, trace: () => string, steps: FillSteps) => Promise<void>;
  escThenSecond?: boolean;
  afterFill?: (terminal: TmuxSession) => Promise<void>;
  sliceBytes?: number;
  bin?: string;
  busyTerminal?: boolean;
  stopReader?: "at_start" | "after_turn_starts";
  toolWhileStopped?: boolean;
  textWhileStopped?: string;
  resizeWhileStopped?: { cols: number; rows: number };
  clearAfterRecovery?: boolean;
  progressWhileStopped?: { reports: number };
  expectExit?: boolean;
};

function cpuSeconds(pid: number): number {
  try {
    const fields = readFileSync(`/proc/${pid}/stat`, "utf8").split(") ")[1]!.split(" ");
    return (Number(fields[11]) + Number(fields[12])) / 100;
  } catch {
    const time = execFileSync("ps", ["-o", "time=", "-p", String(pid)], { encoding: "utf8" }).trim();
    return time.split(":").reduce((total, part) => total * 60 + Number(part), 0);
  }
}

const NONBLOCKING_TTY = "use Fcntl; my $f = fcntl(STDOUT, F_GETFL, 0) or die; fcntl(STDOUT, F_SETFL, $f | O_NONBLOCK) or die; exec @ARGV or die";

export function partialFrames(trace: string) {
  const recoveries = [...trace.matchAll(/transcript_transition_plan source_state=recovering .*?attempt_total_visual_rows=(\d+) target_total_visual_rows=(\d+)/g)];
  return {
    cut: trace.split("transcript_transition_commit state=recovering").length - 1,
    inside_append: trace.split("append_interrupted=true").length - 1,
    cleanup_owed: trace.split("cleanup=owed").length - 1,
    live_while_recovering: recoveries.filter((match) => Number(match[2]) > Number(match[1])).length,
  };
}

export type FillSteps = {
  switchTheme: () => void;
};

let socketCounter = 0;

export async function waitFor(predicate: () => boolean, what: string, timeout = TIMEOUT * 4) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await Bun.sleep(25);
  }
  throw new Error(`Timed out waiting for ${what}.`);
}

export function resetFrames(trace: string) {
  const parts = trace.split("transcript_transition_plan source_state=reset");
  return { planned: parts.length - 1, committed: parts.at(-1)!.includes("transcript_transition_commit") };
}

export function historyWritten(trace: string): boolean {
  const commits = [...trace.matchAll(/transcript_transition_commit state=stable start=\d+ visual_offset=(\d+) history_visual_offset=(\d+)/g)];
  const last = commits.at(-1);
  return last !== undefined && last[1] === last[2];
}

export function scrollbackFacts(scrollback: string, lines: number) {
  const numbers: number[] = [];
  for (const row of scrollback.split("\n")) {
    const match = HISTORY_ROW.exec(row);
    if (match) numbers.push(Number(match[1]));
  }
  const seen = new Set(numbers);
  const missing: number[] = [];
  for (let n = 1; n <= lines && missing.length < 5; n++) if (!seen.has(n)) missing.push(n);
  let outOfOrder = 0;
  for (let i = 1; i < numbers.length; i++) if (numbers[i]! <= numbers[i - 1]!) outOfOrder++;
  return { history_rows: numbers.length, repeats: numbers.length - seen.size, out_of_order: outOfOrder, first_missing: missing };
}

export function frameFacts(tapePath: string, framesRoot: string) {
  const writes = readTapeFrames(tapePath, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1);
  const largestWrite = writes.reduce((most, write) => Math.max(most, write.payload.length), 0);
  let grids: Map<number, string[]>;
  try {
    grids = replayGrids(FX_BIN, tapePath, framesRoot);
  } catch (err) {
    return { shown: false, hidden: -1, first_hidden: `replay refused: ${String(err).slice(0, 200)}`, largest_write: largestWrite };
  }
  let shown = false;
  let ended = false;
  let hidden = 0;
  let firstHidden = "";
  let largest = 0;
  for (const write of writes) {
    largest = Math.max(largest, write.payload.length);
    const payload = write.payload.toString("latin1");
    if (!payload.includes(SYNC_END)) continue;
    if (payload.includes(RECOVERY_START)) continue;
    const grid = grids.get(write.index) ?? [];
    if (grid.some((row) => row.includes(DONE))) ended = true;
    if (grid.some((row) => row.includes(TRANSCRIPT_VIEW_HINT))) continue;
    const hasPrompt = grid.some((row) => row.trimEnd() === PROMPT_ROW);
    if (hasPrompt) shown = true;
    else if (shown && !ended) {
      hidden++;
      if (!firstHidden) firstHidden = grid.filter((row) => row.trim()).slice(-6).join(" | ");
    }
  }
  return { shown, hidden, first_hidden: firstHidden, largest_write: largest };
}

function progressSent(tapePath: string, from: number, to: number): number {
  const start = Number(readFileSync(tapePath).readBigInt64LE(9));
  let at = start;
  let reports = 0;
  for (const frame of readTapeFrames(tapePath, { ignoreTruncatedTail: true })) {
    at += frame.deltaMs;
    if (frame.kind !== 1 || at < from || at > to) continue;
    reports += frame.payload.toString("latin1").split("\x1b]9;4;").length - 1;
  }
  return reports;
}

export async function resumeWithLiveTurn(scenario: Scenario) {
  const root = mkdtempSync(join(tmpdir(), "fx-resume-fill-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(workspace, "seed-notes.txt"), "seed notes\n");
  writeFileSync(join(workspace, "a.txt"), "alpha\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false }));
  const history = Array.from({ length: scenario.lines }, (_, i) => `history line ${String(i + 1).padStart(5, "0")} ${LINE_FILL}`);
  const bin = scenario.bin ?? FX_BIN;
  const hold = heldFakeGatewayFinalText();
  let seeding = true;
  let steps = 0;
  let held = false;
  let terminalRefused: () => void = () => {};
  const refused = new Promise<void>((resolve) => { terminalRefused = resolve; });
  const gateway = startDynamicFakeGateway((raw) => {
    if (seeding) {
      if (!raw.includes('"seed-read"')) return fakeGatewayToolCall("seed-read", "read_file", { path: "seed-notes.txt" });
      return fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: `${history.join("\n")}\nSEED_DONE` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }
    steps++;
    if (steps === 1) {
      const toolCall = () => scenario.tool === "storm"
        ? fakeShellRun("storm", "i=0; while [ $i -lt 300 ]; do i=$((i+1)); echo storm $i; sleep 0.005; done")
        : fakeGatewayToolCall("read_a", "read_file", { path: "a.txt" });
      if (scenario.toolWhileStopped) return refused.then(toolCall);
      return toolCall();
    }
    if (steps === 2) {
      held = true;
      return hold.response;
    }
    return fakeGatewaySse([
      { type: "text-delta", id: "answer_2", delta: DONE },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }, { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 8_000_000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root, TERM: "xterm-256color",
    AI_GATEWAY_API_KEY: "fake-resume-fill-key", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "full-access",
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  const tracePath = join(root, "resume.trace");
  const tapePath = join(root, "resume.fxtape");
  const stderrPath = join(root, "resume.stderr");
  writeFileSync(tracePath, "");
  let terminal: TmuxSession | undefined;
  let passed = false;
  try {
    const seed = Bun.spawn([bin, "ask", "--json", "--auto", "Seed one turn."], { cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const [code, out] = await Promise.all([seed.exited, new Response(seed.stdout).text()]);
    if (code !== 0) throw new Error(`Seeding the session exited with ${code}.`);
    seeding = false;
    const sessionId = JSON.parse(out).session_id;
    const terminalEnv = {
      ...env,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: process.env.FX_RESUME_FILL_TRACE_SCOPES ?? `scroll,input,session${scenario.busyTerminal ? ",frame_commit" : ""}${scenario.textWhileStopped ? ",transcript" : ""}${scenario.clearAfterRecovery ? ",native_clear" : ""}${scenario.progressWhileStopped ? ",terminal" : ""}`,
      ...(scenario.progressWhileStopped ? { WT_SESSION: "fx-resume-fill" } : {}),
      FX_RECORD: tapePath,
      ...(scenario.sliceBytes !== undefined ? { FX_TEST_HISTORY_SLICE_BYTES: String(scenario.sliceBytes) } : {}),
    };
    const args = scenario.send === "picker"
      ? " -r"
      : ` --resume ${shellQuote(sessionId)}${scenario.send === "launch" ? ` ${shellQuote(PROMPT)}` : ""}`;
    const launcher = scenario.busyTerminal ? `/usr/bin/perl -e ${shellQuote(NONBLOCKING_TTY)} ` : "";
    const command = `/usr/bin/env -i ${Object.entries(terminalEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${launcher}${shellQuote(bin)}${args}`;
    const socketName = `fx-resume-fill-${process.pid}-${++socketCounter}-${Date.now()}`;
    terminal = await TmuxSession.create({
      cmd: command, cwd: workspace, env: { HOME: home, FX_SOUND: "0" }, isolated: true, socketName,
      width: 100, height: 40, startupWaitMs: 0, minimumHistoryLines: scenario.lines * 5 + 5000, stderrPath,
    });
    const trace = () => readFileSync(tracePath, "utf8");
    if (scenario.send === "picker") {
      await terminal.waitForText("enter resume", TIMEOUT);
      await terminal.sendKeys("Enter");
      await waitFor(() => /transcript_transition_commit state=stable start=\d+ visual_offset=[1-9]/.test(trace()), "the opened session's first frame", TIMEOUT);
    }
    if (scenario.send !== "launch") {
      await terminal.waitForComposer(TIMEOUT);
      if (historyWritten(trace())) throw new Error("The history was written before the prompt could land in it.");
      await terminal.sendText(PROMPT);
    }
    const session = terminal;
    let light = false;
    await scenario.duringFill?.(terminal, trace, {
      switchTheme: () => {
        light = !light;
        const tmux = (args: string[], input?: Buffer) =>
          execFileSync("tmux", ["-L", socketName, ...args], { input, stdio: ["pipe", "pipe", "pipe"] });
        tmux(["set-option", "-p", "-t", session.name, "window-style", light ? "bg=#ffffff" : "bg=#000000"]);
        const buffer = `${session.name}-theme`;
        tmux(["load-buffer", "-b", buffer, "-"], Buffer.from(light ? "\x1b[?997;2n" : "\x1b[?997;1n"));
        tmux(["paste-buffer", ...tmuxRawPasteFlags(), "-d", "-b", buffer, "-t", session.name]);
      },
    });
    let stop: { cpu_seconds: number; owed_at_stop: boolean; frames_while_stopped: number; frames_taking_nothing: number } | undefined;
    let resumedAt = 0;
    let drainedAt = 0;
    let stoppedTraceEnd = 0;
    let progressWhileStopped: { owed_reports: number; most_owed_progress: number; most_owed_bytes: number } | undefined;
    if (scenario.stopReader !== undefined) {
      const tmux = (args: string[]) => execFileSync("tmux", ["-L", socketName, ...args], { encoding: "utf8" }).trim();
      const serverPid = Number(tmux(["display-message", "-p", "#{pid}"]));
      const fxPid = Number(tmux(["display-message", "-p", "-t", terminal.name, "#{pane_pid}"]));
      const fxTty = tmux(["display-message", "-p", "-t", terminal.name, "#{pane_tty}"]);
      if (scenario.stopReader === "after_turn_starts") {
        await waitFor(() => trace().includes("event=pending_prompt_adopted"), "the turn to start", TIMEOUT);
      }
      const owedAtStop = !historyWritten(trace());
      const before = cpuSeconds(fxPid);
      process.kill(serverPid, "SIGSTOP");
      try {
        const cutCommitted = /err=WouldBlock[\s\S]*transcript_transition_commit state=recovering/;
        await waitFor(() => cutCommitted.test(trace()), "a write the stopped terminal refused", TIMEOUT);
        const refusedAt = trace().lastIndexOf("transcript_transition_commit state=recovering");
        terminalRefused();
        if (scenario.toolWhileStopped) await waitFor(() => held, "the turn's tool rows while the terminal is stopped", TIMEOUT);
        if (scenario.resizeWhileStopped) {
          const { cols, rows } = scenario.resizeWhileStopped;
          execFileSync("sh", ["-c", `stty cols ${cols} rows ${rows} < ${shellQuote(fxTty)}`]);
        }
        if (scenario.textWhileStopped !== undefined) {
          hold.send(scenario.textWhileStopped);
          await waitFor(() => trace().includes("assistant tail applied"), "the reply's rows in fx's transcript while the terminal is stopped", TIMEOUT);
        }
        if (scenario.progressWhileStopped) {
          const owedReports = () => trace().slice(refusedAt).split("progress owed bytes=").length - 1;
          await waitFor(() => owedReports() >= scenario.progressWhileStopped!.reports, "progress reports the stopped terminal could not take", TIMEOUT * 4);
        }
        const whileStopped = trace().slice(refusedAt);
        stoppedTraceEnd = trace().length;
        const owedLines = whileStopped.split("\n").filter((row) => row.includes("progress owed bytes="));
        progressWhileStopped = {
          owed_reports: owedLines.length,
          most_owed_progress: Math.max(0, ...owedLines.map((row) => Number(/owed_progress=(\d+)/.exec(row)?.[1] ?? 0))),
          most_owed_bytes: Math.max(0, ...owedLines.map((row) => Number(/owed_total=(\d+)/.exec(row)?.[1] ?? 0))),
        };
        stop = {
          cpu_seconds: cpuSeconds(fxPid) - before,
          owed_at_stop: owedAtStop,
          frames_while_stopped: whileStopped.split("transcript_transition_plan").length - 1,
          frames_taking_nothing: [...whileStopped.matchAll(/wire_frame bytes=\d+ accepted_bytes=0 .*err=WouldBlock/g)].length,
        };
      } finally {
        resumedAt = Date.now();
        process.kill(serverPid, "SIGCONT");
      }
      if (scenario.progressWhileStopped) {
        const sinceResume = () => trace().slice(stoppedTraceEnd);
        await waitFor(() => sinceResume().includes("owed bytes drained"), "the owed bytes to go out once the terminal reads", TIMEOUT);
        const line = sinceResume().split("\n").find((row) => row.includes("owed bytes drained"))!;
        drainedAt = Number(line.split(" ")[0]);
      }
    }
    if (scenario.expectExit) {
      const ended = await terminal.waitForSessionEnd(TIMEOUT * 2);
      if (ended) terminal = undefined;
      passed = ended;
      return {
        exit: {
          ended,
          stderr: readFileSync(stderrPath, "utf8"),
          reset_cuts: trace().split("reset_cut=true").length - 1,
        },
        stop,
      };
    }
    await waitFor(() => held, "the turn's request");
    if (scenario.escThenSecond) {
      const stops = () => trace().split("[input] cancel active operation").length - 1;
      const stopsBefore = stops();
      await terminal.sendKeys("Escape");
      await terminal.waitForText("esc again to interrupt", TIMEOUT);
      await terminal.sendKeys("Escape");
      await waitFor(() => stops() > stopsBefore, "Esc to stop the turn", TIMEOUT);
      await terminal.waitForComposer(TIMEOUT);
      await terminal.sendText(SECOND);
    }
    await waitFor(() => historyWritten(trace()), "every history row in scrollback");
    let keyShown = false;
    if (scenario.busyTerminal) {
      await terminal.sendLiteral("z");
      const deadline = Date.now() + TIMEOUT;
      while (!keyShown && Date.now() < deadline) {
        keyShown = composerContains(await terminal.capturePane(), "z");
        if (!keyShown) await Bun.sleep(25);
      }
      await terminal.sendKeys("BSpace");
      await terminal.waitForComposer(TIMEOUT);
    }
    await scenario.afterFill?.(terminal);
    hold.release(DONE);
    await terminal.waitForReplyAndTurnEnd(DONE, TIMEOUT * 2);
    let nativeClear: { cuts_before_clear: number; recovering_at_clear: boolean; checks_after_clear: string[]; recovery_requested: boolean; key_shown: boolean } | undefined;
    if (scenario.clearAfterRecovery) {
      const before = trace();
      const tty = execFileSync("tmux", ["-L", socketName, "display-message", "-p", "-t", terminal.name, "#{pane_tty}"], { encoding: "utf8" }).trim();
      writeFileSync(tty, "\x1b[3J\x1b[2J\x1b[H");
      await terminal.sendLiteral("y");
      const after = () => trace().slice(before.length);
      const checks = () => [...after().matchAll(/native_clear_probe (match|mismatch|ignored_after_cut) /g)].map((m) => m[1]!);
      await waitFor(() => checks().length > 0, "fx's cursor check after the clear", TIMEOUT);
      nativeClear = {
        cuts_before_clear: partialFrames(before).cut,
        recovering_at_clear: before.lastIndexOf("transcript_transition_commit state=recovering") > before.lastIndexOf("transcript_transition_commit state=stable"),
        checks_after_clear: checks(),
        recovery_requested: after().includes("native_clear_recovery_requested"),
        key_shown: (await terminal.waitForPane((pane) => composerContains(pane, "y"), TIMEOUT).then(() => true, () => false)),
      };
    }
    const scrollback = await terminal.captureFullScrollback();
    if (process.env.FX_RESUME_FILL_KEEP) writeFileSync(join(root, "scrollback.txt"), scrollback);
    await terminal.kill();
    terminal = undefined;
    const frames = frameFacts(tapePath, join(root, "frames"));
    const progress = progressWhileStopped && {
      ...progressWhileStopped,
      sent_after_resume: progressSent(tapePath, resumedAt, drainedAt),
    };
    const stderr = readFileSync(stderrPath, "utf8");
    if (stderr !== "") throw new Error(`fx wrote to stderr: ${stderr.slice(0, 400)}`);
    passed = true;
    return {
      scrollback: scrollbackFacts(scrollback, scenario.lines),
      prompt_rows: scrollback.split("\n").filter((row) => row.trimEnd() === PROMPT_ROW).length,
      second_rows: scrollback.split("\n").filter((row) => row.trimEnd() === `┃ ${SECOND}`).length,
      frames,
      partial_frames: partialFrames(trace()),
      key_shown: keyShown,
      stop,
      native_clear: nativeClear,
      progress,
    };
  } finally {
    if (!passed) {
      if (terminal) writeFileSync(join(root, "failure.pane.txt"), await terminal.capturePane());
      console.error(`resume fill evidence kept: ${root}; steps=${steps} held=${held}`);
    }
    hold.dispose();
    await terminal?.kill();
    gateway.stop();
    if (passed && !process.env.FX_RESUME_FILL_KEEP) rmSync(root, { recursive: true, force: true });
    else if (passed) console.error(`resume fill evidence kept: ${root}`);
  }
}

export async function measureResizes(terminal: TmuxSession, sizes: Array<[number, number]>) {
  const keyMs: number[] = [];
  for (const [width, height] of sizes) {
    const start = performance.now();
    await terminal.resizeWindow(width, height);
    await terminal.sendLiteral("z");
    while (!composerContains(await terminal.capturePane(), "z")) {
      if (performance.now() - start > TIMEOUT * 2) throw new Error(`The key after a resize to ${width}x${height} never showed.`);
      await Bun.sleep(5);
    }
    keyMs.push(Math.round(performance.now() - start));
    await terminal.sendKeys("BSpace");
    await terminal.waitForComposer(TIMEOUT);
  }
  const sorted = [...keyMs].sort((a, b) => a - b);
  return { key_ms: keyMs, key_p50: sorted[Math.floor(sorted.length / 2)], key_max: sorted.at(-1) };
}

