import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts, binary } from "../lib/context";
import { cliLogin, credDir, fixture, fxEnv, olderStorePath, runFx, save, startFake, storePath, waitFor, writeProfile, type Fixture } from "./driver";
import { checkTrace, type TraceRecord } from "./trace";

function olderWrite(f: Fixture, url: string, access: string | null) {
  mkdirSync(credDir(f), { recursive: true, mode: 0o700 });
  const servers = access === null ? [] : [{ name: "web", url, credential: JSON.stringify({ access, refresh: `${access}-refresh`, expires_at_ms: null, token_endpoint: `${new URL(url).origin}/token`, revocation_endpoint: null, resource: url, client_id: "older", client_secret: null, method: "none" }) }];
  const text = JSON.stringify({ version: 1, imported_v1: true, servers });
  writeFileSync(olderStorePath(f), text, { mode: 0o600 });
  return text;
}

function holdsWeb(path: string): boolean {
  if (!existsSync(path)) return false;
  return (JSON.parse(readFileSync(path, "utf8")).servers ?? []).some((s: { name: string }) => s.name === "web");
}

function observe(f: Fixture) {
  let v2kind = "absent";
  if (existsSync(olderStorePath(f))) v2kind = `v${JSON.parse(readFileSync(olderStorePath(f), "utf8")).version}`;
  return { v2kind, v2: holdsWeb(olderStorePath(f)), v3: holdsWeb(storePath(f)) };
}

const bytes = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : null);

test("an older build beside this one: its login isn't taken, its writes never reach this build's, and this build never writes its store (trace ACCEPTED)", async () => {
  const f = fixture(artifacts, "mixed-builds");
  const fake = await startFake(f);
  writeProfile(f, { web: { type: "http", url: fake.url } });
  const records: TraceRecord[] = [];
  const look = () => {
    const o = observe(f);
    records.push({ event: "observe", data: o, at: Date.now() });
    return o;
  };
  const run = async (cmd: "get" | "logout", args: string[]) => {
    records.push({ event: "run", data: { cmd }, at: Date.now(), note: `fx ${args.join(" ")}` });
    return runFx(binary, f, args, fxEnv(f), 30_000);
  };
  const older = (op: "save" | "remove", access: string | null) => {
    records.push({ event: "older", data: { op }, at: Date.now() });
    return olderWrite(f, fake.url, access);
  };
  try {
    let olderText = olderWrite(f, fake.url, "older-1");
    expect(look()).toEqual({ v2kind: "v1", v2: true, v3: false });

    const first = await run("get", ["mcp", "list", "--json"]);
    expect(first.code).toBe(0);
    expect(JSON.parse(first.stdout).servers[0].status).not.toBe("saved_login");
    expect(look()).toEqual({ v2kind: "v1", v2: true, v3: false });
    expect(bytes(olderStorePath(f))).toBe(olderText);

    olderText = older("save", "older-2");
    expect(look()).toEqual({ v2kind: "v1", v2: true, v3: false });

    records.push({ event: "run", data: { cmd: "signin" }, at: Date.now(), note: "fx mcp login --no-browser web" });
    const login = await cliLogin(binary, f);
    const url = await waitFor("the authorization URL", () => /\n\s+(http\S+)\n/.exec(login.out())?.[1], 30_000);
    const redirect = await fetch(url, { redirect: "manual" });
    await fetch(redirect.headers.get("location")!);
    expect(await login.done()).toBe(0);
    expect(login.out()).toContain("Signed in to web.");
    expect(look()).toEqual({ v2kind: "v1", v2: true, v3: true });
    expect(bytes(olderStorePath(f))).toBe(olderText);
    const signedIn = bytes(storePath(f));

    olderText = older("remove", null);
    expect(look()).toEqual({ v2kind: "v1", v2: false, v3: true });
    expect(bytes(storePath(f))).toBe(signedIn);

    const again = await run("get", ["mcp", "list", "--json"]);
    expect(again.code).toBe(0);
    expect(JSON.parse(again.stdout).servers[0].status).toBe("saved_login");
    expect(look()).toEqual({ v2kind: "v1", v2: false, v3: true });

    const out = await run("logout", ["mcp", "logout", "web"]);
    expect(out.stdout).toBe("Signed out of web here, but the login wasn't revoked at its server, so its tokens stay valid until they expire.\n");
    expect(look()).toEqual({ v2kind: "v1", v2: false, v3: false });
    expect(bytes(olderStorePath(f))).toBe(olderText);

    save(join(f.base, "http-fake-entries.json"), fake.entries());
    const verdict = await checkTrace({ module: "MixedBuilds", records, dir: join(f.base, "trace"), constants: { ObsRevokeOnReplay: false } });
    save(join(f.base, "verdict.json"), verdict);
    expect(verdict.verdict).toBe("ACCEPTED");
  } finally { fake.stop(); }
}, 180_000);
