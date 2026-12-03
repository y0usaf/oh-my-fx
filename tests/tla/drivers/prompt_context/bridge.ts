import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { TLA_ROOT, runTlc, type TlcRun } from "../lib/tlc";
import type { CapturedRequest } from "./scenarios";

export type Design = "current" | "proposed";
export type Family = "anthropic" | "openai";
export type Verdict = "ACCEPTED" | "REJECTED" | "INCONCLUSIVE" | "TOOL_ERROR";
export type PropertyVerdict = "HOLDS" | "VIOLATED" | "TOOL_ERROR";

export const PROPERTIES = ["Budget", "SessionReuse", "CrossRepoReuse", "SameWorktreeReuse", "WorktreeReuse", "ContextChangeKeepsStable"] as const;
export const MID_PROPERTIES = ["MidSessionKeepsHistory", "PreviousFullyReused"] as const;
export type Property = (typeof PROPERTIES)[number] | (typeof MID_PROPERTIES)[number];

export interface Block { k: string; v: string }

export interface ObservedRequest {
  seq: number;
  w: string;
  repo: string;
  s: number;
  req: Block[];
  manual: number[];
}

export interface Abstraction {
  blocks: Block[];
  manual: number[];
  sources: number[][];
  errors: string[];
}

export interface RuntimeResult {
  version: 1;
  design: Design;
  family: Family;
  verdict: Verdict;
  detail: string;
  requests: number;
  coverage: Record<Property, number>;
  properties: Partial<Record<Property, { verdict: PropertyVerdict; detail?: string; log?: string }>>;
  conformanceLog?: string;
  hashes: Record<string, string>;
}

const tlaDir = join(TLA_ROOT, "prompt_context");
const SPECS = ["PromptCache.tla", "PromptCacheTrace.tla"];
const ORDER = ["base", "menu", "project", "ctx", "rt"] as const;

const sha = (text: string) => createHash("sha256").update(text).digest("hex");
const short = (text: string) => sha(text).slice(0, 16);

const INSERTED = ["scoped", "skill"] as const;
const SKILL_TEXT = "Explicitly invoked skill content for this query:";
const SKILL_USED = "<fx-skill-used>";

type SystemKind = (typeof ORDER)[number] | (typeof INSERTED)[number] | "catalog" | "other";

function systemKind(content: string): SystemKind {
  if (content.includes("<scoped-rules") && !content.includes("<project-rules")) return "scoped";
  if (content.startsWith(SKILL_TEXT)) return "skill";
  if (content.startsWith("<project-instructions-guidance>")) return "project";
  if (content.includes("<toolbox>\n")) return "menu";
  if (content.startsWith("Skills provide task instructions") || content.includes("<available_skills>") || content.startsWith("Configured MCP servers")) return "catalog";
  if (content.includes("<project-rules")) return "project";
  if (content.startsWith("<fx-turn-context>")) return "ctx";
  if (content.startsWith("Runtime context:") || content.startsWith("<response_language_control>")) return "rt";
  return "other";
}

const MARKER: Record<Family, (providerOptions: any) => unknown> = {
  anthropic: (options) => options?.anthropic?.cacheControl,
  openai: (options) => options?.openai?.promptCacheBreakpoint,
};

function hasMarker(message: any, family: Family): boolean {
  const marker = MARKER[family];
  if (marker(message?.providerOptions)) return true;
  if (Array.isArray(message?.content)) {
    return message.content.some((part: any) => marker(part?.providerOptions));
  }
  return false;
}

function noteKind(content: string): "note" | "skilltext" | "skillnote" | null {
  if (content.startsWith("<fx-context-update>") || content.includes("<scoped-rules")) return "note";
  if (content.startsWith(SKILL_TEXT)) return "skilltext";
  if (content.startsWith("<fx-skill-used")) return "skillnote";
  return null;
}

export const STALE_SHELL_NOTE = "Runtime context: fx restarted since this session was last active";

export const RUNTIME_UPDATE = "<fx-context-update>";

function text(message: any): string {
  return typeof message.content === "string" ? message.content : JSON.stringify(message.content);
}

export function abstractRequest(body: string, family: Family): Abstraction {
  const errors: string[] = [];
  let parsed: any;
  try {
    parsed = JSON.parse(body);
  } catch {
    return { blocks: [], manual: [], sources: [], errors: ["body is not JSON"] };
  }
  const prompt: any[] = Array.isArray(parsed.prompt) ? parsed.prompt : [];
  const blocks: Block[] = [{ k: "tools", v: short(JSON.stringify(parsed.tools ?? []) + "\u0000" + String(parsed.reasoning ?? "")) }];
  const sources: number[][] = [[]];
  const marked: boolean[] = [false];
  if (Array.isArray(parsed.tools) && parsed.tools.some((tool: any) => tool?.providerOptions)) {
    errors.push("a tool carries providerOptions; tool markers are not modeled");
  }
  const other: Family = family === "anthropic" ? "openai" : "anthropic";
  prompt.forEach((message, n) => {
    if (hasMarker(message, other)) errors.push(`message ${n} carries an ${other} marker on an ${family} request`);
  });

  let group = 0;
  let i = 0;
  const groups: { kind: string; messages: number[] }[] = [{ kind: "base", messages: [] }];
  for (; i < prompt.length && prompt[i].role === "system"; i += 1) {
    const kind = systemKind(text(prompt[i]));
    if (kind === "other") {
      if (groups.at(-1)!.kind === "ctx" || groups.at(-1)!.kind === "rt") {
        errors.push(`unclassified system message ${i} after the turn context`);
      }
      groups.at(-1)!.messages.push(i);
      continue;
    }
    if (kind === "catalog") {
      errors.push(`system message ${i} is a skill or MCP catalog, which the toolbox menu replaced`);
      groups.push({ kind, messages: [i] });
      continue;
    }
    if (kind === "scoped" || kind === "skill") {
      const after = groups.at(-1)!.kind;
      const allowed = kind === "scoped" ? ["project"] : ["project", "scoped"];
      if (!allowed.includes(after)) errors.push(`system message ${i} (${kind}) follows ${after}`);
      groups.push({ kind, messages: [i] });
      continue;
    }
    const at = ORDER.indexOf(kind as (typeof ORDER)[number]);
    if (kind === "rt" && groups.at(-1)!.kind === "rt") {
      groups.at(-1)!.messages.push(i);
      continue;
    }
    if (at <= group) {
      errors.push(`system message ${i} (${kind}) is out of order after ${ORDER[group]}`);
      groups.at(-1)!.messages.push(i);
      continue;
    }
    group = at;
    groups.push({ kind, messages: [i] });
  }
  const kinds = groups.map((g) => g.kind).filter((k) => !(INSERTED as readonly string[]).includes(k));
  if (JSON.stringify(kinds) !== JSON.stringify(ORDER)) {
    errors.push(`instruction groups ${kinds.join(",")} differ from ${ORDER.join(",")}`);
  }
  for (const g of groups) {
    if (g.messages.length === 0) {
      errors.push(`empty ${g.kind} group`);
      continue;
    }
    blocks.push({ k: g.kind, v: short(g.messages.map((m) => text(prompt[m])).join("\u0000")) });
    sources.push(g.messages);
    g.messages.forEach((m, n) => {
      if (hasMarker(prompt[m], family) && n !== g.messages.length - 1) errors.push(`marker inside the ${g.kind} group (message ${m})`);
    });
    marked.push(hasMarker(prompt[g.messages.at(-1)!], family));
  }

  for (; i < prompt.length; i += 1) {
    const role = prompt[i].role;
    if (role === "system") {
      const update = prompt[i]?.providerOptions?.openai?.reasoningEffortUpdate;
      if (typeof update === "string") {
        blocks.push({ k: "eff", v: short(update) });
        sources.push([i]);
        marked.push(hasMarker(prompt[i], family));
        continue;
      }
      const kind = noteKind(text(prompt[i]));
      if (kind === null) {
        errors.push(`system message ${i} after the conversation started`);
        continue;
      }
      blocks.push({ k: kind, v: short(text(prompt[i])) });
      sources.push([i]);
      marked.push(hasMarker(prompt[i], family));
      continue;
    }
    if (role === "user") {
      const content = text(prompt[i]);
      const skill = content.includes(SKILL_TEXT);
      const carries = skill || content.includes(SKILL_USED) || content.includes(STALE_SHELL_NOTE) || content.includes(RUNTIME_UPDATE);
      blocks.push({ k: carries ? "userc" : "user", v: short(content) });
      sources.push([i]);
      marked.push(hasMarker(prompt[i], family));
      continue;
    }
    const last = blocks.at(-1)!;
    if ((last.k === "asst" || last.k === "asstc") && role !== "assistant") {
      sources.at(-1)!.push(i);
      last.v = short(sources.at(-1)!.map((m) => text(prompt[m])).join("\u0000"));
      if (role === "tool" && (text(prompt[i]).includes("<scoped-rules") || text(prompt[i]).includes(RUNTIME_UPDATE))) last.k = "asstc";
      if (marked.at(-1)) errors.push(`marker inside an assistant run (before message ${i})`);
      marked[marked.length - 1] = hasMarker(prompt[i], family);
    } else {
      blocks.push({ k: "asst", v: short(text(prompt[i])) });
      sources.push([i]);
      marked.push(hasMarker(prompt[i], family));
    }
  }
  if (!blocks.some((b) => b.k === "user" || b.k === "userc")) errors.push("no user message");
  const manual = marked.flatMap((m, n) => (m ? [n + 1] : []));
  return { blocks, manual, sources, errors };
}

export function observe(requests: CapturedRequest[], family: Family): { observed: ObservedRequest[]; errors: string[] } {
  const observed: ObservedRequest[] = [];
  const errors: string[] = [];
  for (const request of requests.filter((r) => r.kind === "agent").sort((a, b) => a.seq - b.seq)) {
    const a = abstractRequest(request.body, family);
    for (const e of a.errors) errors.push(`request ${request.seq} (session ${request.session}): ${e}`);
    observed.push({ seq: request.seq, w: request.worktree, repo: request.repo, s: request.session, req: a.blocks, manual: a.manual });
  }
  return { observed, errors };
}

function word(value: string): string {
  if (!/^[a-z0-9_]+$/.test(value)) throw new Error(`refusing unsafe TLA+ string: ${JSON.stringify(value)}`);
  return `"${value}"`;
}

export function observedModule(observed: ObservedRequest[]): string {
  const record = (o: ObservedRequest) => {
    const req = o.req.map((b) => `[k |-> ${word(b.k)}, v |-> ${word(b.v)}]`).join(", ");
    return `  [w |-> ${word(o.w)}, repo |-> ${word(o.repo)}, s |-> ${o.s}, manual |-> {${o.manual.join(", ")}},\n` +
      `   req |-> << ${req} >>]`;
  };
  return [
    "------------------------ MODULE PromptCacheObserved ------------------------",
    "(* Written by tests/tla/drivers/prompt_context/bridge.ts from a real run. *)",
    "Observed == <<",
    observed.map(record).join(",\n"),
    ">>",
    "=============================================================================",
    "",
  ].join("\n");
}

interface Derived { first: boolean; prev: ObservedRequest | null; changed: boolean; worktreeSeen: boolean; worktreeCtxChanged: boolean; repoSeen: boolean; anySeen: boolean }

export function derive(observed: ObservedRequest[]): Derived[] {
  return observed.map((o, n) => {
    const earlier = observed.slice(0, n);
    const sameSession = earlier.filter((e) => e.s === o.s);
    const prev = sameSession.at(-1) ?? null;
    const ctx = (r: ObservedRequest) => r.req.find((b) => b.k === "ctx")?.v;
    const carried = (r: ObservedRequest) => r.req.filter((b) => b.k === "asstc" || b.k === "userc" || b.k === "eff").length;
    const sameWorktree = earlier.filter((e) => e.w === o.w);
    return {
      first: prev === null,
      prev,
      changed: prev !== null && (ctx(prev) !== ctx(o) || carried(o) > carried(prev)),
      worktreeSeen: sameWorktree.length > 0,
      worktreeCtxChanged: sameWorktree.length > 0 && ctx(sameWorktree.at(-1)!) !== ctx(o),
      repoSeen: earlier.some((e) => e.repo === o.repo),
      anySeen: n > 0,
    };
  });
}

export function coverage(observed: ObservedRequest[]): Record<Property, number> {
  const d = derive(observed);
  const rt = (r: ObservedRequest) => r.req.find((b) => b.k === "rt")?.v;
  const tools = (r: ObservedRequest) => r.req[0]?.v;
  const rtChanged = (x: Derived, n: number) => x.prev !== null && (rt(x.prev) !== rt(observed[n]!) || tools(x.prev) !== tools(observed[n]!));
  return {
    Budget: observed.length,
    SessionReuse: d.filter((x) => !x.first && !x.changed).length,
    CrossRepoReuse: d.filter((x, n) => x.first && x.anySeen && observed.slice(0, n).some((e) => e.w !== observed[n]!.w)).length,
    SameWorktreeReuse: d.filter((x) => x.first && x.worktreeCtxChanged).length,
    WorktreeReuse: d.filter((x) => x.first && !x.worktreeSeen && x.repoSeen).length,
    ContextChangeKeepsStable: d.filter((x) => x.changed).length,
    MidSessionKeepsHistory: d.filter((x, n) => !x.first && (x.changed || rtChanged(x, n) ||
      [observed[n]!, x.prev!].some((r) => r.req.some((b) => MID_KINDS.has(b.k))))).length,
    PreviousFullyReused: d.filter((x, n) => !x.first && (x.changed || rtChanged(x, n) ||
      [observed[n]!, x.prev!].some((r) => r.req.some((b) => MID_KINDS.has(b.k))))).length,
  };
}

const MID_KINDS = new Set(["scoped", "skill", "note", "skilltext", "skillnote", "asstc", "userc", "eff"]);
const USER_KINDS = new Set(["user", "userc"]);
const MESSAGE_KINDS = new Set(["user", "userc", "asst", "asstc"]);

export interface TimelineRow {
  seq: number; s: number; w: string; first: boolean; changed: boolean;
  blocks: number; manual: number[]; breakpoints: number[]; read: number;
}

export function simulate(observed: ObservedRequest[], family: Family): TimelineRow[] {
  const cache = new Set<string>();
  const key = (req: Block[], n: number) => JSON.stringify(req.slice(0, n));
  const d = derive(observed);
  return observed.map((o, n) => {
    const sorted = (xs: number[]) => [...new Set(xs)].sort((a, b) => a - b);
    const lastUser = Math.max(...o.req.flatMap((b, j) => (USER_KINDS.has(b.k) ? [j + 1] : [])));
    let bps: number[];
    let read = 0;
    if (family === "anthropic") {
      bps = sorted([...o.manual, o.req.length, lastUser - 1]);
      for (let m = 1; m <= Math.max(...bps); m += 1) if (cache.has(key(o.req, m))) read = m;
      for (const bp of bps) cache.add(key(o.req, bp));
    } else {
      const instr = o.req.findIndex((b) => b.k === "rt") + 1;
      const eligible = o.req.flatMap((b, j) => (j + 1 > instr && MESSAGE_KINDS.has(b.k) ? [j + 1] : []));
      bps = sorted([...o.manual, Math.max(instr, ...eligible)]);
      for (const m of sorted([...bps, ...eligible, instr])) if (cache.has(key(o.req, m))) read = m;
      for (const bp of [...bps, instr]) cache.add(key(o.req, bp));
    }
    return { seq: o.seq, s: o.s, w: o.w, first: d[n]!.first, changed: d[n]!.changed, blocks: o.req.length, manual: o.manual, breakpoints: bps, read };
  });
}

export function timelineMarkdown(rows: TimelineRow[]): string {
  const lines = [
    "Diagnostic timeline, computed by bridge.ts simulate(); TLC gives the verdicts.",
    "Block order: tools, base, toolbox menu, project, turn context, runtime notes, then the conversation. Rules delivered",
    "mid-session ride on the tool result that reached them (asstc); before P6 they and a named skill's text added blocks before the turn context.",
    "",
    "| request | session | worktree | first | context changed | blocks | manual markers | all markers | blocks read |",
    "|---|---|---|---|---|---|---|---|---|",
  ];
  for (const r of rows) {
    lines.push(`| ${r.seq} | ${r.s} | ${r.w} | ${r.first ? "yes" : "no"} | ${r.changed ? "yes" : "no"} | ${r.blocks} | ` +
      `${r.manual.join(",") || "none"} | ${r.breakpoints.join(",")} | ${r.read} |`);
  }
  return `${lines.join("\n")}\n`;
}

function cfg(design: Design, family: Family, notes: boolean, invariants: string[]): string {
  return ["SPECIFICATION Spec", "CONSTANTS", `  Design = "${design}"`, `  Family = "${family}"`, `  Notes = ${notes ? "TRUE" : "FALSE"}`,
    `  Carrier = "message"`, "INVARIANTS",
    ...invariants.map((x) => `  ${x}`), ""].join("\n");
}

async function trace(dir: string, observed: ObservedRequest[], design: Design, family: Family, notes: boolean, invariants: string[]): Promise<TlcRun> {
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "PromptCacheObserved.tla"), observedModule(observed));
  writeFileSync(join(dir, "PromptCacheTrace.cfg"), cfg(design, family, notes, invariants));
  return runTlc(dir, "PromptCacheTrace", "PromptCacheTrace.cfg", SPECS, tlaDir, ["-deadlock"]);
}

export interface CheckOptions {
  notes?: boolean;
  properties?: readonly Property[];
}

export async function checkRuntime(
  observed: ObservedRequest[], design: Design, family: Family, reports: string, options: CheckOptions = {},
): Promise<RuntimeResult> {
  const notes = options.notes ?? false;
  const properties = options.properties ?? PROPERTIES;
  const cover = coverage(observed);
  const hashes: Record<string, string> = {};
  for (const spec of SPECS) hashes[spec] = sha(readFileSync(join(tlaDir, spec), "utf8"));
  const base: RuntimeResult = { version: 1, design, family, verdict: "INCONCLUSIVE", detail: "", requests: observed.length, coverage: cover, properties: {}, hashes };
  const missing = properties.filter((p) => cover[p] === 0);
  if (observed.length === 0 || missing.length > 0) {
    return { ...base, detail: observed.length === 0 ? "no requests" : `no request exercises ${missing.join(", ")}` };
  }
  hashes["PromptCacheObserved.tla"] = sha(observedModule(observed));
  const tag = notes ? `${design}-notes` : design;
  const conformance = await trace(join(reports, tag, "conforms"), observed, design, family, notes, ["Conforms", "ReplayIncomplete"]);
  base.conformanceLog = join(reports, tag, "conforms", "tlc.log");
  if (conformance.violated === "Conforms") return { ...base, verdict: "REJECTED", detail: `requests do not match the ${design} layout and markers` };
  if (conformance.violated !== "ReplayIncomplete") {
    return { ...base, verdict: "TOOL_ERROR", detail: `TLC exit ${conformance.exitCode}: ${conformance.output.slice(-400)}` };
  }
  for (const property of properties) {
    const dir = join(reports, tag, property);
    const run = await trace(dir, observed, design, family, notes, ["Conforms", property, "ReplayIncomplete"]);
    const verdict: PropertyVerdict = run.violated === "ReplayIncomplete" ? "HOLDS" : run.violated === property ? "VIOLATED" : "TOOL_ERROR";
    base.properties[property] = { verdict, log: join(dir, "tlc.log"), ...(verdict === "TOOL_ERROR" ? { detail: run.output.slice(-400) } : {}) };
  }
  return { ...base, verdict: "ACCEPTED", detail: `${observed.length} requests replayed` };
}

