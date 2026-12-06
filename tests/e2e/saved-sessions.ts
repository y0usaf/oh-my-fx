import { expect } from "bun:test";
import { chmodSync, cpSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../evals/eval-helpers";

export type SavedSession = {
  kind: "session_detail";
  id: string;
  created_at_ms: number;
  updated_at_ms: number;
  history_len: number;
  conversation_language: string;
  history: any[];
};

export async function savedSession(home: string, id: string): Promise<SavedSession> {
  const result = await runFx(["session", "--id", id, "--json"], {
    cwd: home,
    env: { HOME: home, FX_SOUND: "0", FX_AUTO_UPGRADE: "0" },
  });
  if (result.code !== 0) throw new Error(`fx session --id ${id} exited ${result.code}: ${result.stderr}`);
  return JSON.parse(result.stdout);
}

export function storeRoot(home: string): string {
  return join(home, ".fx", "sessions", "v2");
}

export function sessionDir(home: string, id: string): string {
  return join(storeRoot(home), id);
}

export function savedText(home: string, id: string): string {
  const dir = sessionDir(home, id);
  const blobs = join(dir, "blobs");
  const log = readFileSync(join(dir, "log.jsonl"), "utf8");
  const blobTexts = readdirSync(blobs).flatMap((name) => unlessGone(() => [readFileSync(join(blobs, name), "utf8")], []));
  return [log, ...blobTexts].join("\n");
}

export function unlessGone<T>(read: () => T, gone: T): T {
  try {
    return read();
  } catch (err) {
    if ((err as NodeJS.ErrnoException).code === "ENOENT") return gone;
    throw err;
  }
}

export type LogLine = { seq: number; kind: string; role?: string; type?: string; reason?: string; key?: string };

export function parseCompleteJsonlLines<T = LogLine>(text: string): T[] {
  return text.slice(0, text.lastIndexOf("\n") + 1).split("\n").filter((line) => line.trim().length > 0).map((line) => JSON.parse(line));
}

export function endedJsonlLineTexts(text: string): string[] {
  if (text.length > 0 && !text.endsWith("\n")) {
    const tail = text.slice(text.lastIndexOf("\n") + 1);
    throw new Error(`torn last line in a log fx ended: ${JSON.stringify(tail.slice(0, 80))}`);
  }
  const lines = text.split("\n").slice(0, -1);
  lines.forEach((line, index) => {
    if (line.trim().length === 0) throw new Error(`blank line in a log fx ended: line ${index + 1}`);
  });
  return lines;
}

export function parseEndedJsonlLines<T = LogLine>(text: string): T[] {
  return endedJsonlLineTexts(text).map((line) => JSON.parse(line));
}

export function firstCompleteJsonlLine<T = LogLine>(text: string): T | null {
  return parseCompleteJsonlLines<T>(text.slice(0, text.indexOf("\n") + 1))[0] ?? null;
}

function readLog(home: string, id: string): LogLine[] {
  return parseCompleteJsonlLines<LogLine>(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8"));
}

export function logLines(home: string, id: string): LogLine[] {
  const lines = readLog(home, id);
  expect(lines.filter((line) => line.type === "superseded")).toEqual([]);
  return lines;
}

export function endedLogLines(home: string, id: string): LogLine[] {
  const lines = parseEndedJsonlLines<LogLine>(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8"));
  expect(lines.filter((line) => line.type === "superseded")).toEqual([]);
  return lines;
}

const crcTable = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1;
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32c(bytes: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of bytes) crc = crcTable[(crc ^ byte) & 0xff]! ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}

export function rewriteLogLines(home: string, id: string, edit: (head: string) => string) {
  const path = join(sessionDir(home, id), "log.jsonl");
  const marker = ',"crc":"';
  const lines = endedJsonlLineTexts(readFileSync(path, "utf8"));
  const sealed = lines.map((text) => {
    const before = text.slice(0, text.lastIndexOf(marker));
    const head = edit(before);
    expect(Buffer.byteLength(head)).toBe(Buffer.byteLength(before));
    return `${head}${marker}${crc32c(Buffer.from(head)).toString(16).padStart(8, "0")}"}\n`;
  });
  writeFileSync(path, sealed.join(""));
}

export function saveAsOlderFx(home: string, id: string) {
  const counted = /("request_estimate":\{[^}]*?),"compaction_count":(\d+)/g;
  expect(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8")).toMatch(counted);
  rewriteLogLines(home, id, (head) => head.replace(counted, (_match, estimate: string, count: string) => estimate + " ".repeat(`,"compaction_count":${count}`.length)));
  expect(readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8")).not.toMatch(counted);
}

export function logLinesWithCopies(home: string, id: string): LogLine[] {
  return readLog(home, id);
}

export function rebuildLog(home: string, id: string, edit: (line: any) => any | any[] | null) {
  const path = join(sessionDir(home, id), "log.jsonl");
  const kept = parseEndedJsonlLines<any>(readFileSync(path, "utf8")).flatMap((record) => {
    const { crc: _crc, ...line } = record;
    if (line.kind === "snapshot") return [];
    const edited = edit(line);
    return edited === null ? [] : Array.isArray(edited) ? edited : [edited];
  });
  const sealed = kept.map((line, index) => {
    const head = JSON.stringify({ ...line, seq: index + 1 }).slice(0, -1);
    return `${head},"crc":"${crc32c(Buffer.from(head)).toString(16).padStart(8, "0")}"}\n`;
  });
  writeFileSync(path, sealed.join(""));
}

export function savedSessionIds(home: string): string[] {
  return readdirSync(storeRoot(home)).filter((name) => !name.startsWith(".") && !name.startsWith("index"));
}

export function onlySessionId(home: string): string {
  const ids = savedSessionIds(home);
  expect(ids.length).toBe(1);
  return ids[0]!;
}

export function rootSessionIds(home: string): string[] {
  return savedSessionIds(home).filter((id) => {
    const first = readLog(home, id)[0];
    return first !== undefined && first.role !== "child";
  });
}

function notCreatedYet(error: unknown): boolean {
  return (error as NodeJS.ErrnoException | undefined)?.code === "ENOENT";
}

export function committedRootTurns(home: string): number {
  let ids: string[];
  try {
    ids = savedSessionIds(home);
  } catch (error) {
    if (notCreatedYet(error)) return 0;
    throw error;
  }
  let sum = 0;
  for (const id of ids) {
    let first: LogLine | undefined;
    try {
      first = readLog(home, id)[0];
    } catch (error) {
      if (notCreatedYet(error)) continue;
      throw error;
    }
    if (!first || first.role === "child") continue;
    sum += logLines(home, id).filter((line) => line.kind === "turn_committed").length;
  }
  return sum;
}

export async function waitForRootTurnCommitted(home: string, after = 0, timeoutMs = 10_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (committedRootTurns(home) > after) return;
    await Bun.sleep(20);
  }
  throw new Error(`no root session committed more than ${after} turns`);
}

export function holdChildAnswer(home: string, waitMs?: number) {
  let committedBefore = 0;
  let failed: unknown;
  return {
    mark() {
      committedBefore = committedRootTurns(home);
    },
    async wait(): Promise<Response | undefined> {
      if (failed === undefined) {
        try {
          await waitForRootTurnCommitted(home, committedBefore, waitMs);
          return undefined;
        } catch (error) {
          failed = error;
        }
      }
      return new Response("the parent's turn was not saved", { status: 500 });
    },
    check() {
      if (failed !== undefined) throw failed;
    },
  };
}

export function childLines(home: string, id: string): any[] {
  return (readLog(home, id) as any[])
    .filter((line) => line.kind === "child_spawned" || line.kind === "child_finished")
    .map((line) => ({ ...line, data: typeof line.data === "string" ? JSON.parse(line.data) : line.data }));
}

export function childWork(home: string, parent: string) {
  const lines = childLines(home, parent);
  const spawned = lines.filter((line) => line.kind === "child_spawned");
  const current = spawned.at(-1);
  const finished = current ? lines.find((line) => line.kind === "child_finished" && line.work_id === current.work_id) : undefined;
  return { spawns: spawned.length, child: current?.child, work: current?.work_id, outcome: finished?.outcome ?? null };
}

export function compactionRecordPath(home: string, id: string, name: string): string | undefined {
  const line = (readLog(home, id) as any[]).filter((l) => l.kind === "set" && l.key === "compaction_records").at(-1);
  if (!line) return undefined;
  expect(line.blobs).toContain(line.value.map);
  const blobs = join(sessionDir(home, id), "blobs");
  const hash = JSON.parse(readFileSync(join(blobs, line.value.map), "utf8"))[name];
  return hash ? join(blobs, hash) : undefined;
}

export function commandReplays(home: string, id: string): { name: string; path: string }[] {
  const names = [...new Set(savedText(home, id).match(commandReplayHandles) ?? [])];
  return names.map((name) => ({ name, path: join(sessionDir(home, id), "blobs", commandReplayHash(name)) }));
}

const commandReplayHandles = /fx-command-replay-(?:[0-9a-f]{12}-)?[0-9a-f]{64}\.bin/g;

export function commandReplayHash(handle: string): string {
  return /([0-9a-f]{64})\.bin$/.exec(handle)![1]!;
}

export function savedToolCallIds(history: any[]): string[] {
  return history.flatMap((turn) => [
    ...(turn.execution?.tool_steps ?? []).flatMap((step: any) => (step.tool_calls ?? []).map((call: any) => call.id)),
    ...(turn.tool_call ? [turn.tool_call.id] : []),
  ]);
}

export function savedToolResults(history: any[]): any[] {
  return history.flatMap((turn) => (turn.execution?.tool_steps ?? []).flatMap((step: any) => step.tool_results ?? []));
}

const V1_FIXTURES = join(import.meta.dirname, "..", "fixtures", "v1-sessions");

export function copyV1Fixture(home: string, kind: string, count = 1, workspace?: string): string[] {
  const manifest = JSON.parse(readFileSync(join(V1_FIXTURES, "manifest.json"), "utf8"));
  const ids: string[] = manifest.kinds[kind].slice(0, count);
  expect(ids).toHaveLength(count);
  const sessions = join(home, ".fx", "sessions");
  mkdirSync(sessions, { recursive: true, mode: 0o700 });
  for (const id of ids) {
    const to = join(sessions, id);
    cpSync(join(V1_FIXTURES, kind, "sessions", id), to, { recursive: true });
    const privatize = (path: string) => {
      if (statSync(path).isDirectory()) {
        chmodSync(path, 0o700);
        for (const name of readdirSync(path)) privatize(join(path, name));
      } else chmodSync(path, 0o600);
    };
    if (workspace) {
      const metadata = join(to, "session.json");
      writeFileSync(metadata, JSON.stringify({ ...JSON.parse(readFileSync(metadata, "utf8")), workspace_root: workspace }));
    }
    privatize(to);
    const log = join(to, "events.jsonl");
    const saved = JSON.parse(readFileSync(join(to, "session.json"), "utf8")).updated_at_ms;
    if (typeof saved === "number" && existsSync(log)) utimesSync(log, saved / 1000, saved / 1000);
  }
  return ids;
}

const SLOW_CONVERSION_NOTICE = "fx ask: Converting this session from the previous session format…\n";

export function withoutConversionNotice(stderr: string): string {
  return stderr.startsWith(SLOW_CONVERSION_NOTICE) ? stderr.slice(SLOW_CONVERSION_NOTICE.length) : stderr;
}
