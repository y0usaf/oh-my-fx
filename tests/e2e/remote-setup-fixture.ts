import { expect } from "bun:test";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTeardownSync } from "../evals/eval-helpers";
import { type FakeVercelApi, type FakeVercelUser, startFakeVercelApi } from "./fixtures/fake-vercel-api";

export const fakeLoginToken = "fx-test-login";

export const fakeApiToken = "fx-test-token";

export type SetupProject = { id: string; name: string };
export type SetupTeam = { id: string; slug: string; name: string; projects: SetupProject[] };

export const fakeTeam: SetupTeam = {
  id: "team_fx_test",
  slug: "fx-test-team",
  name: "fx test team",
  projects: [{ id: "prj_fx_test", name: "fx-test-project" }],
};

export const fakeSecondTeam: SetupTeam = {
  id: "team_fx_second",
  slug: "fx-second-team",
  name: "fx second team",
  projects: [{ id: "prj_fx_second", name: "fx-second-project" }],
};

export const fakeUser: FakeVercelUser = {
  id: "user_fx_test",
  username: "fx-test",
  email: "fx-test@example.com",
  defaultTeamId: fakeTeam.id,
};
export const fakeOtherUser: FakeVercelUser = {
  id: "user_fx_other",
  username: "fx-other",
  email: "fx-other@example.com",
  defaultTeamId: fakeTeam.id,
};

export type RemoteSetupFixture = {
  api: FakeVercelApi;
  env: Record<string, string>;
  remoteFor(team: SetupTeam, project: SetupProject, userId?: string): Record<string, string>;
  remote: Record<string, string>;
  stop(): void;
};

export function repoKeyFor(userId: string, repoRoot: string): string {
  const canonical = realpathSync(repoRoot);
  return createHash("sha256").update(`${userId}\n${canonical}`).digest("hex").slice(0, 16);
}

export function seedConsent(
  home: string,
  userId: string,
  repoRoot: string,
  teamId: string,
  projectId: string,
): void {
  const key = repoKeyFor(userId, repoRoot);
  const stateDir = join(realpathSync(home), ".fx", "sandbox", "state", key);
  mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  writeFileSync(
    join(stateDir, "consent.json"),
    `${JSON.stringify({
      version: 1,
      team_id: teamId,
      project_id: projectId,
      confirmed_at: "2026-11-22T10:00:00Z",
    })}\n`,
    { mode: 0o600 },
  );
}

export function writeCliLoginAndTeam(
  home: string,
  options: { token?: string; currentTeam?: string } = {},
): void {
  const token = options.token ?? fakeLoginToken;
  for (const dir of [
    join(home, ".local", "share", "com.vercel.cli"),
    join(home, "Library", "Application Support", "com.vercel.cli"),
  ]) {
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "auth.json"), JSON.stringify({ token }));
    if (options.currentTeam !== undefined) {
      writeFileSync(join(dir, "config.json"), JSON.stringify({ currentTeam: options.currentTeam }));
    }
  }
}

export function startRemoteSetupFixture(
  options: { teams?: SetupTeam[]; user?: FakeVercelUser; macRoots?: string[]; padding?: { team: number; project: number } } = {},
): RemoteSetupFixture {
  const teams = options.teams ?? [fakeTeam];
  const user = options.user ?? fakeUser;
  const privateRoot = mkdtempSync(join(tmpdir(), "fx-remote-setup-"));
  let api: FakeVercelApi | undefined;
  try {
    const activeApi = startFakeVercelApi({
      users: { [fakeApiToken]: user },
      teams: teams.map(({ id, slug, name }) => ({ id, slug, name })),
      projects: Object.fromEntries(teams.map((team) => [team.id, team.projects])),
      privateRoot,
      macRoots: options.macRoots,
      padding: options.padding,
      testToken: fakeApiToken,
    });
    api = activeApi;
    const remoteFor = (team: SetupTeam, project: SetupProject, userId = user.id) => ({
      backend: "vercel",
      team_id: team.id,
      team_slug: team.slug,
      project_id: project.id,
      project_name: project.name,
      user_id: userId,
      confirmed_at: "2026-11-22T10:00:00Z",
    });
    return {
      api: activeApi,
      env: { VERCEL_TOKEN: fakeLoginToken, FX_TEST_VERCEL_API_URL: activeApi.url },
      remoteFor,
      remote: remoteFor(teams[0]!, teams[0]!.projects[0]!),
      stop() {
        runTeardownSync([
          ["api.stop", () => activeApi.stop()],
          ["rmSync(privateRoot)", () => rmSync(privateRoot, { recursive: true, force: true })],
        ]);
      },
    };
  } catch (err) {
    runTeardownSync(
      [
        ["api.stop", () => api?.stop()],
        ["rmSync(privateRoot)", () => rmSync(privateRoot, { recursive: true, force: true })],
      ],
      true,
    );
    throw err;
  }
}

export function expectRemoteLoginNeverSent(api: FakeVercelApi): void {
  const userChecks = api.log.filter((entry) => entry.route === "user");
  expect(userChecks.length).toBeGreaterThan(0);
  const planted = (entry: (typeof userChecks)[number]) => entry.notes.some((note) => note.startsWith("fault: "));
  expect(userChecks.filter((entry) => !planted(entry)).map((entry) => entry.status)).toEqual(
    userChecks.filter((entry) => !planted(entry)).map(() => 200),
  );
  expect(api.log.filter((entry) => entry.status === 401 || entry.status === 403)).toEqual([]);
  expect(JSON.stringify(api.log)).not.toContain(fakeLoginToken);
}
