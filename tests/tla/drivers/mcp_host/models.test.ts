import { expect, test } from "bun:test";
import { join } from "node:path";
import { artifacts } from "../lib/context";
import { runModels } from "./model";
import { save } from "./driver";
import { checkTrace, type TraceRecord } from "./trace";

const part = process.env.FX_MCP_HOST_MODELS;
const SIGNIN = { smoke: 1, stress: 1, findings: 5, repairs: 1 };
const expected = (all: number, signin: number) => (part === undefined ? all : part === "SignIn" ? signin : all - signin);

test("TLC: every model's smoke and stress pass, every planted bug is caught, stated-property findings and repair witnesses hold", async () => {
  expect([undefined, "SignIn", "-SignIn"]).toContain(part);
  const results = await runModels(join(artifacts, "tlc"), part);
  save(join(artifacts, "gate-summary.json"), results.map(({ module, label, kind, verdict, expected, distinct, exit }) => ({ module, label, kind, verdict, expected, distinct, exit })));
  expect(results.filter((r) => r.verdict === "FAIL").map((r) => r.label)).toEqual([]);
  const count = (kind: string, verdict: string) => results.filter((r) => r.kind === kind && r.verdict === verdict).length;
  expect(count("smoke", "PASS")).toBe(expected(17, SIGNIN.smoke));
  expect(count("stress", "PASS")).toBe(expected(17, SIGNIN.stress));
  expect(count("mutant", "CAUGHT")).toBe(results.filter((r) => r.kind === "mutant").length);
  expect(count("finding", "FINDING")).toBe(expected(18, SIGNIN.findings));
  expect(count("repair", "PASS")).toBe(expected(2, SIGNIN.repairs));
}, 1_800_000);

const controls: { name: string; module: string; constants: Record<string, never> | Record<string, unknown>; good: TraceRecord[]; bad: TraceRecord[]; badAt: number }[] = [
  {
    name: "credentials", module: "Credentials",
    constants: { ObsNames: ["web"], ObsFaults: ["unreadable"], ObsInitKinds: ["absent"], ObsInitEntries: [], ObsInitV1: ["web"] },
    good: [
      { event: "observe", data: { kind: "absent", entries: [], v1: ["web"] } },
      { event: "run", data: { cmd: "get", server: "" } },
      { event: "observe", data: { kind: "absent", entries: [], v1: ["web"] } },
    ],
    bad: [
      { event: "observe", data: { kind: "absent", entries: [], v1: ["web"] } },
      { event: "run", data: { cmd: "get", server: "" } },
      { event: "observe", data: { kind: "ok", entries: ["web"], v1: ["web"] } },
    ],
    badAt: 2,
  },
  {
    name: "host lifecycle", module: "HostLifecycle",
    constants: { ObsServers: ["a", "p"], ObsProject: ["p"], ObsReachable: ["a", "p"], ObsNeedsAuth: [], ObsMaxReloads: 1, ObsMaxLeases: 1 },
    good: [
      { event: "spawn", data: { server: "a" } },
      { event: "ready", data: { server: "a" } },
      { event: "status", data: { k: "attn", who: "p", why: "waiting", r: 0, e: 0 } },
      { event: "quit" },
      { event: "term", data: { server: "a" } },
    ],
    bad: [
      { event: "spawn", data: { server: "a" } },
      { event: "spawn", data: { server: "p" } },
    ],
    badAt: 1,
  },
  {
    name: "sign-in", module: "SignIn",
    constants: { ObsMaxLogins: 1, ObsMaxHosts: 1, ObsMaxLeases: 0, ObsBridge: false, ObsCheckFirst: true },
    good: [
      { event: "login" }, { event: "authorize", data: { login: 1 } }, { event: "probe", data: { login: 1, result: "open" } },
      { event: "callback", data: { login: 1, state: 1, kind: "get" } }, { event: "redeem", data: { login: 1 } },
      { event: "check", data: { login: 1, result: "accept" } },
      { event: "signed_in", data: { login: 1 } }, { event: "probe", data: { login: 1, result: "closed" } },
    ],
    bad: [
      { event: "login" }, { event: "authorize", data: { login: 1 } },
      { event: "callback", data: { login: 1, state: 0, kind: "get" } }, { event: "redeem", data: { login: 1 } },
    ],
    badAt: 3,
  },
  {
    name: "elicitation routing (2026)", module: "ElicitationRouting",
    constants: { ObsVersions: ["2026"], ObsMaxQ: 2, ObsSlots: 2, ObsGuard: false },
    good: [
      { event: "ask", data: { q: 1 } }, { event: "shown", data: { q: 1 } }, { event: "answer", data: { q: 1 } },
      { event: "delivered", data: { target: 1, from: 1 } }, { event: "call_end" },
    ],
    bad: [
      { event: "ask", data: { q: 1 } }, { event: "shown", data: { q: 1 } }, { event: "ask", data: { q: 2 } },
      { event: "answer", data: { q: 1 } }, { event: "delivered", data: { target: 2, from: 1 } },
    ],
    badAt: 4,
  },
  {
    name: "error data", module: "ErrorData",
    constants: { ObsCap: 8192, ObsMaxSize: 1_048_576, ObsMaxChar: 6, ObsCarry: "data" },
    good: [
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 40, form: "whole", prefix: 40, extra: 0, marked: false, split: false, logged: false } },
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 10002, form: "cut", prefix: 4095, extra: 4095, marked: true, split: false, logged: false } },
      { event: "observed", data: { code: "url_required", kind: "text", size: 50, form: "none", prefix: 0, extra: 0, marked: false, split: false, logged: false } },
    ],
    bad: [
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 40, form: "whole", prefix: 40, extra: 0, marked: false, split: false, logged: false } },
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 10002, form: "cut", prefix: 8190, extra: 8190, marked: true, split: false, logged: false } },
    ],
    badAt: 1,
  },
  {
    name: "URL retry", module: "UrlRetry",
    constants: { ObsUrls: 2, ObsSlots: 4, ObsMaxCalls: 2, ObsGuard: true },
    good: [
      { event: "call", data: { n: 1 } }, { event: "required" }, { event: "consent_shown" }, { event: "accept" },
      { event: "waiting_shown" }, { event: "complete", data: { url: 1 } }, { event: "ignored" },
      { event: "complete", data: { url: 2 } }, { event: "call", data: { n: 2 } }, { event: "result" },
      { event: "end", data: { how: "result" } },
    ],
    bad: [
      { event: "call", data: { n: 1 } }, { event: "required" }, { event: "consent_shown" }, { event: "accept" },
      { event: "waiting_shown" }, { event: "complete", data: { url: 1 } }, { event: "call", data: { n: 2 } },
    ],
    badAt: 6,
  },
  {
    name: "mixed builds", module: "MixedBuilds",
    constants: { ObsRevokeOnReplay: false },
    good: [
      { event: "observe", data: { v2kind: "v1", v2: true, v3: false } },
      { event: "run", data: { cmd: "get" } }, { event: "observe", data: { v2kind: "v1", v2: true, v3: false } },
      { event: "run", data: { cmd: "signin" } }, { event: "observe", data: { v2kind: "v1", v2: true, v3: true } },
      { event: "older", data: { op: "remove" } }, { event: "observe", data: { v2kind: "v1", v2: false, v3: true } },
    ],
    bad: [
      { event: "observe", data: { v2kind: "v1", v2: true, v3: false } },
      { event: "run", data: { cmd: "signin" } }, { event: "observe", data: { v2kind: "v2", v2: true, v3: false } },
    ],
    badAt: 2,
  },
  {
    name: "config edit", module: "ConfigEdit",
    constants: { ObsNames: ["a"], ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true },
    good: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "none" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none" } } } },
      { event: "add", data: { file: "profile", name: "a", class: "bad", outcome: "refused", same: true } },
      { event: "add", data: { file: "profile", name: "a", class: "ok", outcome: "added", same: false } },
      { event: "list", data: { file: "profile", loaded: ["a"] } },
    ],
    bad: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "none" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none" } } } },
      { event: "add", data: { file: "profile", name: "a", class: "bad", outcome: "added", same: false } },
    ],
    badAt: 1,
  },
  {
    name: "config edit inspect", module: "ConfigEdit",
    constants: { ObsNames: ["a", "b"], ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true },
    good: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "inspect", data: { file: "profile", shown: ["a"], noted: ["b"] } },
    ],
    bad: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "inspect", data: { file: "profile", shown: [], noted: [] } },
    ],
    badAt: 1,
  },
  {
    name: "config edit acp", module: "ConfigEdit",
    constants: { ObsNames: ["a", "b"], ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true },
    good: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "acp", data: { file: "profile", shown: ["a"] } },
    ],
    bad: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "acp", data: { file: "profile", shown: [] } },
    ],
    badAt: 1,
  },
  {
    name: "MCP rules", module: "McpRules",
    constants: { ObsTools: ["a", "b"], ObsOwnRules: [] },
    good: [
      { event: "init", data: { mode: "full", childMode: "full", denied: ["a"], view: ["a", "b"] } },
      { event: "ask", data: { path: "run", agent: "main", tool: "a", answer: "shown" } },
      { event: "mode", data: { mode: "auto" } },
      { event: "ask", data: { path: "run", agent: "main", tool: "a", answer: "hidden" } },
    ],
    bad: [
      { event: "init", data: { mode: "full", childMode: "full", denied: ["a"], view: ["a", "b"] } },
      { event: "ask", data: { path: "open_tool", agent: "main", tool: "a", answer: "hidden" } },
    ],
    badAt: 1,
  },
  {
    name: "subagent access", module: "SubagentAccess",
    constants: { ObsServers: ["a", "b"], ObsMaxRuns: 1, ObsMaxViews: 1, ObsBridge: true, ObsDeniedFirst: ["a"] },
    good: [
      { event: "init", data: { usable: ["a", "b"] } },
      { event: "create", data: { scope: ["b"], mode: "full" } },
      { event: "bridge", data: { scope: ["b"], mode: "full", server: "a", n: 1, answer: "refused" } },
      { event: "bridge", data: { scope: ["b"], mode: "full", server: "b", n: 1, answer: "ran" } },
    ],
    bad: [
      { event: "init", data: { usable: ["a", "b"] } },
      { event: "create", data: { scope: ["b"], mode: "full" } },
      { event: "bridge", data: { scope: ["b"], mode: "full", server: "a", n: 1, answer: "ran" } },
    ],
    badAt: 2,
  },
  {
    name: "host swap", module: "HostSwap",
    constants: { ObsOps: [1], ObsMaxSwaps: 4 },
    good: [
      { event: "swap", data: { to: "host" } }, { event: "start" }, { event: "acquire", data: { op: 1 } }, { event: "swap", data: { to: "none" } },
      { event: "release", data: { op: 1 } }, { event: "exit" },
    ],
    bad: [
      { event: "swap", data: { to: "host" } }, { event: "start" }, { event: "acquire", data: { op: 1 } }, { event: "swap", data: { to: "none" } },
      { event: "exit" },
    ],
    badAt: 4,
  },
];

for (const c of controls) {
  test(`bridge control (${c.name}): the known-good trace is ACCEPTED and the known-bad one REJECTED at record ${c.badAt}`, async () => {
    const dir = join(artifacts, "bridge", c.module);
    const good = await checkTrace({ module: c.module, records: c.good, constants: c.constants as never, dir: join(dir, "good") });
    const bad = await checkTrace({ module: c.module, records: c.bad, constants: c.constants as never, dir: join(dir, "bad") });
    expect(good.verdict).toBe("ACCEPTED");
    expect(bad.verdict).toBe("REJECTED");
    expect(bad.firstBad?.index).toBe(c.badAt);
  }, 300_000);
}

test("bridge control (store lock budget): the known-good trace is ACCEPTED, and a waiter giving up on holders taking turns VIOLATES", async () => {
  const constants = { ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 };
  const dir = join(artifacts, "bridge", "StoreLockBudget");
  const take = (p: string, at: number, started: number): TraceRecord => ({ event: "take", data: { p, at, started } });
  const release = (p: string, at: number): TraceRecord => ({ event: "release", data: { p, at } });
  const good = [take("a", 0, 0), release("a", 6_000), take("b", 6_010, 0), release("b", 12_000), take("c", 12_010, 0), release("c", 18_000)];
  const bad = [take("a", 0, 0), release("a", 6_000), take("b", 6_010, 0), { event: "giveup", data: { p: "c", at: 12_000, started: 0 } }, release("b", 12_100)];
  const g = await checkTrace({ module: "StoreLockBudget", records: good, constants, dir: join(dir, "good") });
  const b = await checkTrace({ module: "StoreLockBudget", records: bad, constants, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken?.sort()).toEqual(["GiveUpOnTime", "NoGiveUpOnLiveHolder"]);
}, 300_000);

test("bridge control (store lock budget): a hold of two 6 s calls stamped before each is ACCEPTED, and one stamped only when taken VIOLATES", async () => {
  const constants = { ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 };
  const dir = join(artifacts, "bridge", "StoreLockBudget-calls");
  const take = (p: string, at: number, started: number): TraceRecord => ({ event: "take", data: { p, at, started } });
  const good = [take("a", 0, 0), { event: "stamp", data: { p: "a", at: 6_000 } }, { event: "release", data: { p: "a", at: 12_000 } }, take("b", 12_010, 1_000)];
  const bad = [take("a", 0, 0), { event: "release", data: { p: "a", at: 12_000 } }];
  const g = await checkTrace({ module: "StoreLockBudget", records: good, constants, dir: join(dir, "good") });
  const b = await checkTrace({ module: "StoreLockBudget", records: bad, constants, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken).toEqual(["HoldWithinBudget"]);
}, 300_000);

test("bridge control (refresh lease): going ahead behind a frozen holder on time is ACCEPTED, and going ahead 10 s in behind a live one VIOLATES", async () => {
  const constants = { ObsRefreshMax: 30_000, ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 };
  const dir = join(artifacts, "bridge", "RefreshLease");
  const ev = (event: string, p: string, at: number, started?: number): TraceRecord => ({ event, data: started === undefined ? { p, at } : { p, at, started } });
  const good = [ev("take", "a", 0), ev("stamp", "a", 100), ev("freeze", "a", 200), ev("goahead", "b", 32_100, 50)];
  const bad = [ev("take", "a", 0), ev("stamp", "a", 100), ev("goahead", "b", 10_050, 50)];
  const g = await checkTrace({ module: "RefreshLease", records: good, constants, dir: join(dir, "good") });
  const b = await checkTrace({ module: "RefreshLease", records: bad, constants, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken?.sort()).toEqual(["GoAheadOnTime", "NoGoAheadPastLiveRefresher"]);
}, 300_000);

test("bridge control (connect): a stray signal that only ends a wait is ACCEPTED, and std's second connect after it VIOLATES", async () => {
  const dir = join(artifacts, "bridge", "Connect");
  const ev = (event: string, result?: string): TraceRecord => ({ event, data: result === undefined ? {} : { result } });
  const good = [ev("start"), ev("intr"), ev("intr"), ev("done", "ok")];
  const bad = [ev("start"), ev("intr"), ev("reissue"), ev("done", "unexpected")];
  const g = await checkTrace({ module: "Connect", records: good, constants: { ObsStd: false }, dir: join(dir, "good") });
  const b = await checkTrace({ module: "Connect", records: bad, constants: { ObsStd: true }, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken?.sort()).toEqual(["NoFalseFailure", "NoReissue"]);
}, 300_000);

test("bridge control: an empty trace is INCONCLUSIVE, never a pass", async () => {
  const v = await checkTrace({ module: "SignIn", records: [], constants: { ObsMaxLogins: 1, ObsMaxHosts: 1, ObsMaxLeases: 0, ObsBridge: false, ObsCheckFirst: true }, dir: join(artifacts, "bridge", "empty") });
  expect(v.verdict).toBe("INCONCLUSIVE");
});
