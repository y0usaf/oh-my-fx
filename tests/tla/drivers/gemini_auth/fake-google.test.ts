import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { startFakeGoogleWorld } from "./fake-google";

const afterTest: Array<() => void> = [];
function runAfterTest(): void {
  let failed = false;
  let firstError: unknown;
  for (const cleanup of afterTest.splice(0).reverse()) {
    try {
      cleanup();
    } catch (error) {
      if (!failed) firstError = error;
      failed = true;
    }
  }
  if (failed) throw firstError;
}
afterEach(runAfterTest);

test("the cleanup after each test runs every step, newest first, also when steps throw, and throws the first error", () => {
  const ran: string[] = [];
  afterTest.push(() => ran.push("first"));
  afterTest.push(() => {
    ran.push("throws second");
    throw new Error("the second cleanup to fail");
  });
  afterTest.push(() => {
    ran.push("throws first");
    throw new Error("the first cleanup to fail");
  });
  afterTest.push(() => ran.push("last"));
  expect(() => runAfterTest()).toThrow("the first cleanup to fail");
  expect(ran).toEqual(["last", "throws first", "throws second", "first"]);
  expect(afterTest).toEqual([]);
});

test("the fake Google server's stop ends a token reply onTokenRequest still holds", async () => {
  const reached = Promise.withResolvers<void>();
  const home = mkdtempSync(join(tmpdir(), "fx-held-fake-google-"));
  afterTest.push(() => rmSync(home, { recursive: true, force: true }));
  const world = startFakeGoogleWorld({
    home,
    onTokenRequest: async () => {
      reached.resolve();
      return await new Promise<never>(() => {});
    },
  });
  afterTest.push(() => world.stop());
  const call = fetch(`${world.baseUrl}/held/token`, { method: "POST", body: "grant_type=refresh_token&refresh_token=held" }).then(
    (response) => ({ status: response.status }),
    (error: Error) => ({ error: error.name }),
  );
  await reached.promise;
  expect(world.heldReplyCount()).toBe(1);
  world.stop();
  expect(world.heldReplyCount()).toBe(0);
  const outcome = await call;
  expect(outcome).not.toHaveProperty("status");
  expect(outcome).toHaveProperty("error");
});

test("a fake Google world whose server fails to start leaves no watcher open", async () => {
  const home = mkdtempSync(join(tmpdir(), "fx-fake-google-start-"));
  afterTest.push(() => rmSync(home, { recursive: true, force: true }));
  mkdirSync(join(home, ".fx"));
  const script = `
    import { startFakeGoogleWorld } from ${JSON.stringify(join(import.meta.dir, "fake-google.ts"))};
    Bun.serve = () => {
      throw new Error("planted: the server fails to start");
    };
    try {
      startFakeGoogleWorld({ home: ${JSON.stringify(home)} });
      console.log("started");
    } catch {
      console.log("threw");
    }
  `;
  const child = Bun.spawn([process.execPath, "-e", script], { stdout: "pipe", stderr: "inherit" });
  afterTest.push(() => child.kill());
  const exitCode = await child.exited;
  expect({ out: (await new Response(child.stdout).text()).trim(), exit: child.signalCode ?? exitCode }).toEqual({ out: "threw", exit: 0 });
}, 15_000);
