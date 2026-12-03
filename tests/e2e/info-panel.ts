import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fxChildEnv } from "../evals/eval-helpers";
import { readTapeFrames } from "./render-lab/tape";

const STDOUT = 1;
const STDIN = 2;

export const STATUS_PANEL_LABELS = [
  "Session",
  "Model",
  "Provider",
  "Endpoint",
  "Connected",
  "Auth",
  "Auth help",
  "Team",
  "Settings",
  "Permissions",
  "Workspace",
  "Turns",
  "Session grants",
  "Step limit",
  "Ultrafast",
  "Updates",
  "Build",
] as const;

export const PERMISSIONS_PANEL_LABELS = [
  "Mode",
  "Configured rules",
  "Session grants",
  "Saved rules",
  "Change mode",
  "Remember",
  "Revoke",
] as const;

const PANELS = {
  Status: { command: "/status", labels: STATUS_PANEL_LABELS },
  Permissions: { command: "/permissions", labels: PERMISSIONS_PANEL_LABELS },
} as const;

export type PanelTitle = keyof typeof PANELS;

export type InfoPanel = {
  rows: string[];
  labels: string[];
  fields: Partial<Record<string, string>>;
  items: Partial<Record<string, string[]>>;
};

export type PanelView = InfoPanel & {
  frame: number;
  grid: string[];
};

export type PanelReport = PanelView & {
  views: PanelView[];
  before: string[];
  closed: string[];
};

export type StatusPanel = InfoPanel;
export type StatusPanelView = PanelView;
export type StatusReport = PanelReport;

function frames(tapePath: string) {
  return readTapeFrames(tapePath, { ignoreTruncatedTail: true });
}

export function holdsKeystroke(input: string): boolean {
  for (let at = 0; at < input.length;) {
    if (input[at] !== "\x1b") return true;
    const osc = /^\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/.exec(input.slice(at));
    if (osc) {
      at += osc[0].length;
      continue;
    }
    const csi = /^\x1b\[([0-?]*)([ -/]*)([@-~])/.exec(input.slice(at));
    if (!csi) return true;
    const reply = /^[?>]/.test(csi[1]!) || "RIOcnty".includes(csi[3]!) || csi[2] === "$";
    if (!reply) return true;
    at += csi[0].length;
  }
  return false;
}

export function replayGrids(fxBin: string, tapePath: string, framesRoot: string): Map<number, string[]> {
  execFileSync(fxBin, ["replay", tapePath, "--frames-dir", framesRoot], {
    stdio: "pipe",
    env: fxChildEnv({ FX_SOUND: "0" }),
  });
  const grids = new Map<number, string[]>();
  for (const frame of frames(tapePath)) {
    if (frame.kind !== STDOUT) continue;
    const path = join(framesRoot, "frames", `${String(frame.index).padStart(4, "0")}.grid.txt`);
    const text = readFileSync(path, "utf8");
    grids.set(frame.index, text.replace(/\n$/, "").split("\n").map((line) => line.replace(/^\|(.*)\|$/, "$1")));
  }
  return grids;
}

export function keystrokeFrames(tapePath: string): number[] {
  return frames(tapePath)
    .filter((frame) => frame.kind === STDIN && holdsKeystroke(frame.payload.toString("latin1")))
    .map((frame) => frame.index);
}

export function submittedFrames(tapePath: string, command: string): { typed: number; submitted: number }[] {
  const submits: { typed: number; submitted: number }[] = [];
  let line = "";
  let typed = -1;
  const enter = (index: number) => {
    if (line.trim() === command) submits.push({ typed, submitted: index });
    line = "";
  };
  for (const frame of frames(tapePath)) {
    if (frame.kind !== STDIN) continue;
    const bytes = frame.payload.toString("latin1");
    for (let at = 0; at < bytes.length; at++) {
      const byte = bytes[at]!;
      if (byte === "\x1b") {
        const csi = /^\x1b(?:\[[0-?]*[ -/]*[@-~]|O.)/.exec(bytes.slice(at));
        const sequence = csi?.[0] ?? "\x1b";
        if (/^\x1b\[13(?:;1)?u$/.test(sequence)) enter(frame.index);
        at += sequence.length - 1;
        continue;
      }
      if (byte === "\r" || byte === "\n") {
        enter(frame.index);
      } else if (byte === "\x15") {
        line = "";
      } else if (byte === "\x7f" || byte === "\b") {
        line = line.slice(0, -1);
      } else if (byte >= " ") {
        if (line === "") typed = frame.index;
        line += byte;
      }
    }
  }
  return submits;
}

export function infoPanel(grid: string[], title: PanelTitle, width = Math.max(...grid.map((row) => [...row].length))): InfoPanel | null {
  const top = grid.findIndex((row, at) => row.trimEnd() === title && /^(?: *| {2,}\S.*)$/.test(grid[at + 1] ?? ""));
  if (top < 0) return null;
  const known = [...PANELS[title].labels].sort((a, b) => b.length - a.length);
  const rows: string[] = [];
  const labels: string[] = [];
  const fields: Partial<Record<string, string>> = {};
  const items: Partial<Record<string, string[]>> = {};
  let label: string | null = null;
  let inItem = false;
  let valueColumn = 0;
  let previousFilled = false;
  const join = (joined: string, more: string) => joined + (previousFilled || joined.endsWith("/") ? "" : " ") + more;
  const first = (grid[top + 1] ?? "").trim() === "" ? top + 2 : top + 1;
  for (let row = first; row < grid.length; row++) {
    const text = grid[row]!.trimEnd();
    const named = known.find((candidate) => new RegExp(`^ {2}${candidate} {2,}\\S`).test(text));
    let value: string;
    if (!label && !named && /^ {3,}\S/.test(text)) {
      rows.push(text);
      continue;
    }
    if (named) {
      label = named;
      inItem = false;
      labels.push(named);
      value = text.slice(2 + named.length).trimStart();
      valueColumn = text.length - value.length;
      fields[named] = value;
    } else if (label && text.length > valueColumn && /^ +$/.test(text.slice(0, valueColumn))) {
      const rest = text.slice(valueColumn);
      const list = (items[label] ??= []);
      if (rest.startsWith("• ")) {
        inItem = true;
        value = rest;
        list.push(rest.slice(2));
      } else if (inItem && rest.startsWith("  ") && rest[2] !== " ") {
        value = rest;
        list[list.length - 1] = join(list.at(-1)!, rest.slice(2));
      } else if (!inItem && rest[0] !== " ") {
        value = rest;
        fields[label] = join(fields[label]!, rest);
      } else {
        break;
      }
    } else {
      break;
    }
    previousFilled = valueColumn + [...value].length >= width;
    rows.push(text);
  }
  return rows.length > 0 ? { rows, labels, fields, items } : null;
}

export function statusPanel(grid: string[], width?: number): InfoPanel | null {
  return infoPanel(grid, "Status", width);
}

export function permissionsPanel(grid: string[], width?: number): InfoPanel | null {
  return infoPanel(grid, "Permissions", width);
}

export function showsPanel(grid: string[], title: PanelTitle): boolean {
  const own = title === "Status" ? /^ {2}Session grants {2,}\S/ : /^ {2}Change mode {2,}\S/;
  return infoPanel(grid, title) !== null || grid.some((row) => own.test(row));
}

export function showsStatusPanel(grid: string[]): boolean {
  return showsPanel(grid, "Status");
}

export function panelAuth(panel: InfoPanel): string | undefined {
  return panel.fields.Auth?.split(" · ")[0];
}

export function panelSession(panel: InfoPanel): { id: string | null; saved: boolean } {
  const value = panel.fields.Session;
  if (value === undefined) throw new Error(`the /status panel shows no Session line:\n${panel.rows.join("\n")}`);
  if (value === "none · this shell can't save sessions") return { id: null, saved: false };
  const match = /^(\S+) · (saved|not saved yet)$/.exec(value);
  if (!match) throw new Error(`the /status panel's Session line did not parse: ${value}`);
  return { id: match[1]!, saved: match[2] === "saved" };
}

function transcriptRows(grid: string[]): string[] {
  const all = grid.map((row) => row.trimEnd());
  const composer = all.findLastIndex((row) => row.startsWith("┃"));
  if (composer < 0) throw new Error(`no composer row in the grid:\n${all.join("\n")}`);
  const rows = all.slice(0, composer).map((row) => (/^[• ] [A-Z][^()]* \(\d+s\)/.test(row) ? "<activity>" : row));
  while (rows.length > 0 && rows.at(-1) === "") rows.pop();
  return rows;
}

export function lastTranscriptRow(grid: string[]): string {
  const row = transcriptRows(grid).at(-1);
  if (row === undefined) throw new Error(`no transcript row above the composer:\n${grid.join("\n")}`);
  return row;
}

export function closedAsBefore(report: PanelReport): boolean {
  const before = transcriptRows(report.before);
  const closed = transcriptRows(report.closed);
  if (closed.length > before.length) return false;
  return closed.every((row, at) => row === before[before.length - closed.length + at]);
}

export function panelReports(fxBin: string, tapePath: string, framesRoot: string, title: PanelTitle): PanelReport[] {
  const command = PANELS[title].command;
  const grids = replayGrids(fxBin, tapePath, framesRoot);
  const keystrokes = keystrokeFrames(tapePath);
  const paintedBetween = (after: number, before: number) =>
    [...grids.keys()].filter((index) => index > after && index < before).sort((a, b) => b - a);
  return submittedFrames(tapePath, command).map(({ typed, submitted }) => {
    const beforeFrame = paintedBetween(-1, typed)[0];
    if (beforeFrame === undefined) throw new Error(`${command} typed at tape frame ${typed} before fx painted anything`);
    const before = grids.get(beforeFrame)!;
    if (showsPanel(before, title)) throw new Error(`a ${command} panel was already showing when ${command} was typed at tape frame ${typed}`);

    const views: PanelView[] = [];
    let start = submitted;
    for (const end of keystrokes.filter((index) => index > submitted)) {
      const painted = paintedBetween(start, end);
      const view = painted.flatMap((frame) => {
        const panel = infoPanel(grids.get(frame)!, title);
        return panel ? [{ frame, grid: grids.get(frame)!, ...panel }] : [];
      })[0];
      if (views.length === 0 && !view) {
        throw new Error(`${command} submitted at tape frame ${submitted} painted no panel before the next keystroke`);
      }
      if (view && painted[0] === view.frame) {
        views.push(view);
      } else if (painted.length > 0) {
        return { ...views[0]!, views, before, closed: grids.get(painted[0]!)! };
      }
      start = end;
    }
    throw new Error(`${command} submitted at tape frame ${submitted} has no keystroke after the one that closed its panel`);
  });
}

export function statusReports(fxBin: string, tapePath: string, framesRoot: string): PanelReport[] {
  return panelReports(fxBin, tapePath, framesRoot, "Status");
}

type Pane = {
  sendText(text: string): Promise<void>;
  sendKeys(keys: string): Promise<void>;
  capturePane(): Promise<string>;
  paneSize(): { cols: number; rows: number };
};

export async function waitForPanel(
  pane: Pane,
  title: PanelTitle,
  timeout: number,
  ready?: (panel: InfoPanel) => boolean,
): Promise<InfoPanel> {
  const deadline = Date.now() + timeout;
  while (true) {
    const first = await settledView(pane, title, deadline, () => true);
    let panel = first.panel;
    const overflows = first.grid.some((row) => /^↑↓ scroll\b/.test(row));
    if (overflows && !(ready?.(panel) ?? false)) panel = await readScrolledPanel(pane, title, first.panel);
    if (ready?.(panel) ?? true) return panel;
    if (Date.now() >= deadline) {
      throw new Error(`the ${title} panel never showed what the test waited for:\n${(await pane.capturePane()).trimEnd()}`);
    }
    await Bun.sleep(25);
  }
}

async function readScrolledPanel(pane: Pane, title: PanelTitle, first: InfoPanel): Promise<InfoPanel> {
  const lines = [...first.rows];
  let shown = first;
  let scrolled = 0;
  while (true) {
    await pane.sendKeys("Down");
    const next = await settledView(pane, title, Date.now() + 1_000, (view) =>
      view.rows.join("\n") !== shown.rows.join("\n") &&
      view.rows.length === shown.rows.length &&
      view.rows.slice(0, -1).join("\n") === shown.rows.slice(1).join("\n")).catch(() => null);
    if (!next) break;
    lines.push(next.panel.rows.at(-1)!);
    shown = next.panel;
    scrolled++;
  }
  for (let up = 0; up < scrolled; up++) await pane.sendKeys("Up");
  await settledView(pane, title, Date.now() + 5_000, (view) => view.rows.join("\n") === first.rows.join("\n"));
  return infoPanel([title, "", ...lines], title, pane.paneSize().cols)!;
}

async function settledView(
  pane: Pane,
  title: PanelTitle,
  deadline: number,
  accept: (panel: InfoPanel) => boolean,
): Promise<{ panel: InfoPanel; grid: string[] }> {
  const cols = pane.paneSize().cols;
  let previous = "";
  while (true) {
    const text = await pane.capturePane();
    const grid = text.split("\n");
    const panel = infoPanel(grid, title, cols);
    if (panel && text === previous && accept(panel)) return { panel, grid };
    if (Date.now() >= deadline) throw new Error(`the ${title} panel did not settle:\n${text.trimEnd()}`);
    previous = text;
    await Bun.sleep(25);
  }
}

export async function closePanel(pane: Pane, title: PanelTitle, timeout: number): Promise<void> {
  await pane.sendKeys("Escape");
  const deadline = Date.now() + timeout;
  let text: string;
  while (showsPanel((text = await pane.capturePane()).split("\n"), title)) {
    if (Date.now() >= deadline) throw new Error(`the ${title} panel did not close on Esc:\n${text.trimEnd()}`);
    await Bun.sleep(25);
  }
}

export async function readPanel(
  pane: Pane,
  title: PanelTitle,
  timeout: number,
  ready?: (panel: InfoPanel) => boolean,
): Promise<InfoPanel> {
  await pane.sendText(PANELS[title].command);
  const panel = await waitForPanel(pane, title, timeout, ready);
  await closePanel(pane, title, timeout);
  return panel;
}

export function waitForStatusPanel(pane: Pane, timeout: number, ready?: (panel: InfoPanel) => boolean): Promise<InfoPanel> {
  return waitForPanel(pane, "Status", timeout, ready);
}

export function closeStatusPanel(pane: Pane, timeout: number): Promise<void> {
  return closePanel(pane, "Status", timeout);
}

export function readStatusPanel(pane: Pane, timeout: number, ready?: (panel: InfoPanel) => boolean): Promise<InfoPanel> {
  return readPanel(pane, "Status", timeout, ready);
}

export function readPermissionsPanel(pane: Pane, timeout: number, ready?: (panel: InfoPanel) => boolean): Promise<InfoPanel> {
  return readPanel(pane, "Permissions", timeout, ready);
}
