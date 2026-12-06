import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  barrier,
  seededRandom,
  spawnSharedAsk,
  startSharedLoginWorld,
  type IssuerOptions,
  type SharedHoldResult,
  type SharedLoginEvent,
  type SharedLoginWorld,
  type SharedProvider,
} from "../../../e2e/shared-login-fakes";
import { artifacts, binary } from "../lib/context";
import { checkTrace, type Verdict } from "./trace";

const TIMEOUT = 180_000;

type Hold = (label: string, attempt: number) => Promise<SharedHoldResult> | SharedHoldResult;
type Scenario = {
  name: string;
  procs: number;
  issuer?: IssuerOptions;
  provider?: SharedProvider;
  drive: (world: SharedLoginWorld, setHold: (hold: Hold) => void, labels: string[]) => Promise<void>;
};

async function runAll(world: SharedLoginWorld, labels: string[]): Promise<void> {
  await Promise.all(labels.map((label) => spawnSharedAsk(world, label, {}, binary).done));
}

async function waitUntil(what: string, condition: () => boolean): Promise<void> {
  const deadline = Date.now() + 30_000;
  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(10);
  }
}

function together(name: string, procs: number, issuer?: IssuerOptions, answerDelayMs?: () => number, provider?: SharedProvider): Scenario {
  return {
    name,
    procs,
    issuer,
    provider,
    drive: async (world, setHold, labels) => {
      const allSent = barrier(labels.length);
      setHold(async (_label, attempt) => {
        if (attempt !== 0) return;
        await allSent();
        if (answerDelayMs) await Bun.sleep(answerDelayMs());
      });
      world.revoke(0);
      await runAll(world, labels);
    },
  };
}

function replaced(name: string, expiresInMs?: number, provider?: SharedProvider): Scenario {
  return {
    name,
    procs: 1,
    provider,
    drive: async (world, setHold, labels) => {
      setHold((_label, attempt) => {
        if (attempt === 0) world.replaceOutside(expiresInMs === undefined ? undefined : Date.now() + expiresInMs);
      });
      await runAll(world, labels);
    },
  };
}

const named: Scenario[] = [
  together("together-2", 2),
  replaced("replaced"),
  replaced("past-deadline", 30_000),
  replaced("before-deadline", 90_000),
  together("slow-issuer-3", 3, { beforeAnswer: () => Bun.sleep(1_500) }),
  together("issuer-500", 2, { failWith: (index) => (index === 0 ? 500 : null) }),
  together("stress-6", 6),
  together("codex-together-3", 3, undefined, undefined, "codex"),
  together("grok-together-3", 3, undefined, undefined, "grok"),
  together("codex-kept-refresh-2", 2, { keepRefreshToken: true }, undefined, "codex"),
  replaced("codex-replaced", undefined, "codex"),
  replaced("grok-replaced", undefined, "grok"),
  replaced("grok-past-deadline", 30_000, "grok"),
  {
    name: "killed-after-save",
    procs: 2,
    drive: async (world, setHold) => {
      const bothSent = barrier(2);
      let markKilled = () => {};
      const killed = new Promise<void>((resolve) => {
        markKilled = resolve;
      });
      setHold(async (label, attempt) => {
        if (attempt === 0) {
          await bothSent();
          if (label === "p2") await killed;
        } else if (label === "p1") {
          await killed;
          return "drop";
        }
      });
      world.revoke(0);
      const p1 = spawnSharedAsk(world, "p1", {}, binary);
      const p2 = spawnSharedAsk(world, "p2", {}, binary);
      await waitUntil("p1's retry", () => world.events.some((e) => e.event === "send" && e.data.p === "p1" && e.data.tok === 1));
      p1.kill();
      world.noteKill("p1");
      await p1.done;
      markKilled();
      await p2.done;
    },
  },
  {
    name: "killed-mid-refresh",
    procs: 2,
    issuer: { reuseGrace: true },
    drive: async (world, setHold) => {
      const bothSent = barrier(2);
      let markKilled = () => {};
      const killed = new Promise<void>((resolve) => {
        markKilled = resolve;
      });
      issuerHold = (index) => (index === 0 ? killed : Promise.resolve());
      setHold(async (label, attempt) => {
        if (attempt !== 0) return;
        await bothSent();
        if (label === "p2") await killed;
      });
      world.revoke(0);
      const p1 = spawnSharedAsk(world, "p1", {}, binary);
      const p2 = spawnSharedAsk(world, "p2", {}, binary);
      await waitUntil("p1's refresh", () => world.tokenRequests.length === 1);
      p1.kill();
      world.noteKill("p1");
      await p1.done;
      markKilled();
      await p2.done;
    },
  },
];

let issuerHold: (index: number) => Promise<void> = () => Promise.resolve();

function randomRounds(): Scenario[] {
  const rounds = Number(process.env.FX_TLA_AUTH_ROUNDS ?? "4");
  const seed = Number(process.env.FX_TLA_AUTH_SEED ?? String(Date.now() % 2_147_483_647));
  console.log(`shared login driver: seed=${seed} rounds=${rounds}`);
  const random = seededRandom(seed);
  const scenarios: Scenario[] = [];
  for (let round = 0; round < rounds; round += 1) {
    const procs = 2 + Math.floor(random() * 3);
    const issuerDelay = Math.floor(random() * 200);
    const failFirst = random() < 0.25;
    const outside = random() < 0.35;
    const delays = Array.from({ length: 16 }, () => Math.floor(random() * 120));
    let next = 0;
    const issuer: IssuerOptions = {
      beforeAnswer: () => Bun.sleep(issuerDelay),
      failWith: (index) => (failFirst && index === 0 ? 503 : null),
    };
    scenarios.push({
      name: `random-${seed}-${round}`,
      procs,
      issuer,
      drive: async (world, setHold, labels) => {
        const allSent = barrier(labels.length);
        let replacedOnce = false;
        setHold(async (_label, attempt) => {
          if (attempt !== 0) return;
          await allSent();
          if (outside && !replacedOnce) {
            replacedOnce = true;
            world.replaceOutside();
          }
          await Bun.sleep(delays[next++ % delays.length]!);
        });
        if (!outside) world.revoke(0);
        await runAll(world, labels);
      },
    });
  }
  return scenarios;
}

const runs = new Map<string, { events: SharedLoginEvent[]; procs: string[]; verdict: Verdict }>();

const live = new Map<string, SharedLoginWorld | null>();
function cleanupLive(): void {
  const entries = [...live];
  live.clear();
  let failed = false;
  let firstError: unknown;
  const attempt = (step: () => void) => {
    try {
      step();
    } catch (error) {
      if (!failed) firstError = error;
      failed = true;
    }
  };
  for (const [home, world] of entries) {
    attempt(() => world?.stop());
    attempt(() => rmSync(home, { recursive: true, force: true }));
  }
  if (failed) throw firstError;
}

let onAbandoned: (name: string) => void = () => {};
function abandon(name: string): Promise<never> {
  onAbandoned(name);
  return new Promise<never>(() => {});
}
let traceCheck: typeof checkTrace = checkTrace;

function cleanUpAfterTest(): void {
  try {
    cleanupLive();
  } finally {
    onAbandoned = () => {};
    traceCheck = checkTrace;
  }
}
afterEach(cleanUpAfterTest);

async function drive(scenario: Scenario): Promise<Verdict> {
  const home = mkdtempSync(join(tmpdir(), `fx-tla-auth-${scenario.name}-`));
  live.set(home, null);
  try {
    let hold: Hold | undefined;
    issuerHold = () => Promise.resolve();
    const before = scenario.issuer?.beforeAnswer;
    const world = startSharedLoginWorld({
      home,
      provider: scenario.provider,
      issuer: {
        ...scenario.issuer,
        beforeAnswer: async (index) => {
          await before?.(index);
          await issuerHold(index);
        },
      },
      hold: (label, attempt) => hold?.(label, attempt),
    });
    live.set(home, world);
    const labels = Array.from({ length: scenario.procs }, (_, i) => `p${i + 1}`);
    let caseFailure: { error: unknown } | null = null;
    try {
      await scenario.drive(world, (h) => {
        hold = h;
      }, labels);
    } catch (error) {
      caseFailure = { error };
    } finally {
      world.stop();
    }
    if (!live.has(home)) return abandon(scenario.name);
    live.set(home, null);
    if (caseFailure) throw caseFailure.error;
    const events = [...world.events];
    let verdict: Verdict;
    try {
      verdict = await traceCheck(events, labels, join(artifacts, scenario.name));
    } catch (error) {
      if (!live.has(home)) return abandon(scenario.name);
      throw error;
    }
    if (!live.has(home)) return abandon(scenario.name);
    runs.set(scenario.name, { events, procs: labels, verdict });
    return verdict;
  } finally {
    rmSync(home, { recursive: true, force: true });
    live.delete(home);
  }
}

for (const ending of ["returns", "throws"] as const) {
  test(`the cleanup after a timed-out drive stops its world, removes its home, and ends the run when its case ${ending}`, async () => {
    const name = `abandoned-case-${ending}`;
    const started = Promise.withResolvers<SharedLoginWorld>();
    const release = Promise.withResolvers<void>();
    const abandoned = Promise.withResolvers<string>();
    onAbandoned = abandoned.resolve;
    let settled = "";
    try {
      drive({
        name,
        procs: 1,
        drive: async (world) => {
          started.resolve(world);
          await release.promise;
          if (ending === "throws") throw new Error("released after the cleanup");
        },
      }).then(() => (settled = "resolved"), () => (settled = "rejected"));
      const world = await started.promise;
      try {
        cleanupLive();
        expect(await fetch(world.issuerUrl).then(() => "LISTENING", () => "CLOSED")).toBe("CLOSED");
        expect(existsSync(world.home)).toBe(false);
      } finally {
        release.resolve();
      }
      expect(await abandoned.promise).toBe(name);
      await new Promise<void>((done) => setImmediate(done));
      expect({ settled, traced: runs.has(name) }).toEqual({ settled: "", traced: false });
    } finally {
      onAbandoned = () => {};
    }
  });
}

for (const ending of ["returns", "throws"] as const) {
  test(`the cleanup during a timed-out drive's trace check ends the run when the check ${ending}`, async () => {
    const name = `abandoned-check-${ending}`;
    const checking = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    const abandoned = Promise.withResolvers<string>();
    onAbandoned = abandoned.resolve;
    traceCheck = async () => {
      checking.resolve();
      await release.promise;
      if (ending === "throws") throw new Error("the check failed after the cleanup");
      return { verdict: "ACCEPTED" } as Verdict;
    };
    let settled = "";
    drive({ name, procs: 1, drive: async () => {} }).then(() => (settled = "resolved"), () => (settled = "rejected"));
    try {
      await checking.promise;
      cleanupLive();
    } finally {
      release.resolve();
    }
    expect(await abandoned.promise).toBe(name);
    await new Promise<void>((done) => setImmediate(done));
    expect({ settled, traced: runs.has(name) }).toEqual({ settled: "", traced: false });
  });
}

test("a trace check stub from an earlier test is gone in the next one", () => {
  expect(traceCheck).toBe(checkTrace);
});

test("a drive case that throws with no timeout rejects with its own error and removes its home", async () => {
  let home = "";
  const run = drive({
    name: "case-throws",
    procs: 1,
    drive: async (world) => {
      home = world.home;
      throw new Error("the case failed");
    },
  });
  await expect(run).rejects.toThrow("the case failed");
  expect({ homeExists: existsSync(home), live: live.has(home), traced: runs.has("case-throws") }).toEqual({ homeExists: false, live: false, traced: false });
});

test("the cleanup removes every home and stops every world, also when stops throw, and throws the first error", async () => {
  const firstThrowing = mkdtempSync(join(tmpdir(), "fx-tla-auth-stop-throws-first-"));
  const secondThrowing = mkdtempSync(join(tmpdir(), "fx-tla-auth-stop-throws-second-"));
  const after = mkdtempSync(join(tmpdir(), "fx-tla-auth-after-"));
  const world = startSharedLoginWorld({ home: after });
  live.set(firstThrowing, { stop() { throw new Error("the first stop to fail"); } } as unknown as SharedLoginWorld);
  live.set(secondThrowing, { stop() { throw new Error("the second stop to fail"); } } as unknown as SharedLoginWorld);
  live.set(after, world);
  expect(() => cleanupLive()).toThrow("the first stop to fail");
  expect([firstThrowing, secondThrowing, after].map((home) => existsSync(home))).toEqual([false, false, false]);
  expect(live.size).toBe(0);
  expect(await fetch(world.issuerUrl).then(() => "LISTENING", () => "CLOSED")).toBe("CLOSED");
});

test("the cleanup after each test puts the real trace check and abandon hook back, also when cleanupLive throws", () => {
  const throwing = mkdtempSync(join(tmpdir(), "fx-tla-auth-reset-"));
  live.set(throwing, { stop() { throw new Error("the stop failed"); } } as unknown as SharedLoginWorld);
  const stub: typeof checkTrace = async () => ({ verdict: "ACCEPTED" }) as Verdict;
  const hook = (_name: string) => {};
  traceCheck = stub;
  onAbandoned = hook;
  expect(() => cleanUpAfterTest()).toThrow("the stop failed");
  expect({ realCheck: traceCheck === checkTrace, hookReset: onAbandoned !== hook, homeExists: existsSync(throwing) }).toEqual({ realCheck: true, hookReset: true, homeExists: false });
});

for (const scenario of [...named, ...randomRounds()]) {
  test(
    `${scenario.name}: real fx runs are behaviors of SharedLoginRefreshTrace`,
    async () => {
      const verdict = await drive(scenario);
      expect(verdict.verdict, JSON.stringify(verdict, null, 2)).toBe("ACCEPTED");
    },
    TIMEOUT,
  );
}

function recorded(name: string) {
  const run = runs.get(name);
  if (!run) throw new Error(`scenario ${name} did not run`);
  return run;
}

test(
  "controls: planted faults in a real log are not accepted",
  async () => {
    const together2 = recorded("together-2");
    const issued = together2.events.findIndex((e) => e.event === "issue");
    expect(issued).toBeGreaterThanOrEqual(0);
    const redundant = [
      ...together2.events.slice(0, issued + 1),
      { event: "redeem", data: { rt: 1, saved: 1 } } as SharedLoginEvent,
      ...together2.events.slice(issued + 1),
    ];
    const v1 = await checkTrace(redundant, together2.procs, join(artifacts, "control-redundant"));
    expect(v1.verdict).toBe("VIOLATES");
    expect(v1.broken).toContain("NoRedundantRotation");

    const replaced = recorded("replaced");
    const resend = [
      { event: "send", data: { p: "p1", tok: 0 } } as SharedLoginEvent,
      { event: "answer", data: { p: "p1", tok: 0, ok: true } } as SharedLoginEvent,
      { event: "send", data: { p: "p1", tok: 0 } } as SharedLoginEvent,
    ];
    const v2 = await checkTrace(resend, replaced.procs, join(artifacts, "control-resend"));
    expect(v2.verdict).toBe("VIOLATES");
    expect(v2.broken).toContain("ReplayAfterReject");

    const impossible = [...replaced.events, { event: "teleport", data: { p: "p1" } } as unknown as SharedLoginEvent];
    const v3 = await checkTrace(impossible, replaced.procs, join(artifacts, "control-impossible"));
    expect(v3.verdict).toBe("REJECTED");
    expect(v3.firstBad?.index).toBe(replaced.events.length);

    const v4 = await checkTrace([], ["p1"], join(artifacts, "control-empty"));
    expect(v4.verdict).toBe("INCONCLUSIVE");

    writeFileSync(join(artifacts, "summary.json"), JSON.stringify(
      Object.fromEntries([...runs].map(([name, run]) => [name, { verdict: run.verdict.verdict, broken: run.verdict.broken, records: run.events.length }])),
      null,
      2,
    ));
  },
  TIMEOUT,
);
