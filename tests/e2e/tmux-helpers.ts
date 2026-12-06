import { execFileSync, execSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  CREDENTIAL_ENV_KEYS,
  DEFAULT_UNSET_ENV_KEYS,
  FX_BIN,
  fxChildEnv,
  fxEnvChanges,
  REPO_ROOT,
  RUNNER_CANARY_ENV_KEY,
} from "../evals/eval-helpers";
import { endPending, untilStopped } from "./fixtures/held-replies";

export { DEFAULT_UNSET_ENV_KEYS, fxChildEnv } from "../evals/eval-helpers";

let sessionCounter = 0;

export const FAKE_GATEWAY_MODEL = "openai/gpt-5";
const TMUX_CAPTURE_MAX_BUFFER = 32 * 1024 * 1024;
const TMUX_HEX_CHUNK_BYTES = 256;
const COMPOSER_LINE = /^[ \t]*(?:┃|❯|>)(?:[ \t]|$)/;
export const MIRRORED_ENV_KEYS = [
  "FX_GATEWAY_BASE_URL",
  "FX_GATEWAY_CHAT_URL",
] as const;

export function canonicalSubagentIdForStore(childId: string): string {
  const match = /^(\d+)-(\d{6})-([0-9a-f]{16})$/.exec(childId);
  return match ? `${match[1]}-${match[1]}${match[2]}-${match[3]}` : childId;
}

export function terminalFixtureShell(): string {
  for (const path of ["/bin/zsh", "/bin/bash"]) {
    if (existsSync(path)) return path;
  }
  throw new Error("terminal fixtures require Bash or zsh");
}

export const TMUX_NO_CONFIG = ["-f", "/dev/null"] as const;

const TMUX_RAW_PASTE_FLAGS = (() => {
  try {
    const version = execFileSync("tmux", ["-V"], { encoding: "utf8" })
      .trim()
      .match(/^tmux (\d+)\.(\d+)/);
    if (!version) return [] as const;
    const major = Number(version[1]);
    const minor = Number(version[2]);
    return major > 3 || (major === 3 && minor >= 7) ? (["-S"] as const) : [];
  } catch {
    return [] as const;
  }
})();

export function tmuxRawPasteFlags(): readonly string[] {
  return TMUX_RAW_PASTE_FLAGS;
}

export function tmuxReportsServerGone(stderr: string): boolean {
  return /^no server running on |^error connecting to .* \((?:No such file or directory|Connection refused)\)$/m.test(stderr);
}

const PANE_STATUS_FORMAT = "#{pane_id}:#{pane_dead}:#{pane_dead_status}";

export type PaneStatusReply = { output: string } | { error: string };

export function paneStatusFromTmux(
  target: string,
  reply: PaneStatusReply,
  recordedStatus: () => number | null,
): { dead: boolean; status: number | null } {
  if ("error" in reply) {
    if (!tmuxReportsServerGone(reply.error)) throw new Error(`tmux could not report pane ${target}: ${reply.error}`);
    return { dead: true, status: recordedStatus() };
  }
  const [paneId, dead, status] = reply.output.trim().split(":");
  if (!paneId) return { dead: true, status: recordedStatus() };
  const parsed = status && status.length > 0 ? parseInt(status, 10) : null;
  const parsedStatus = parsed !== null &&
      Number.isSafeInteger(parsed) && parsed >= 0 && parsed <= 255
    ? parsed
    : null;
  return {
    dead: dead === "1",
    status: dead === "1" && parsedStatus === null
      ? recordedStatus()
      : parsedStatus,
  };
}

export function paneExitMatches(
  pane: { dead: boolean; status: number | null },
  expectedStatus: number,
): boolean {
  return pane.dead && pane.status === expectedStatus;
}

export function isVolatileTokenStatusRow(line: string): boolean {
  return /^\s*(?:(?:\d+s|\d+m \d+s|\d+h \d{2}m) )?\(↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?\)$/.test(
    line,
  );
}

export function parseSingleChildPid(output: string, parentPid: number): number {
  const lines = output.trim().length === 0 ? [] : output.trim().split(/\s+/);
  if (lines.length !== 1) {
    throw new Error(
      `tmux pane process ${parentPid} has ${lines.length} direct children`,
    );
  }
  const pid = Number.parseInt(lines[0]!, 10);
  if (!Number.isSafeInteger(pid) || pid <= 0) {
    throw new Error(`invalid child PID for tmux pane process ${parentPid}`);
  }
  return pid;
}

function processCommandLine(pid: number): string {
  try {
    return execFileSync("ps", ["-ww", "-o", "args=", "-p", String(pid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch {
    return "";
  }
}

export function buildObservedCommand(
  command: string,
  stderrPath: string | undefined,
  exitStatusPath: string,
  cwd: string,
): string {
  const childCommand = stderrPath
    ? `/bin/sh -c ${shellQuote(`exec ${command} 2>${shellQuote(stderrPath)}`)}`
    : command;
  const changeDirectory = `cd -- ${shellQuote(resolve(cwd))}${stderrPath ? ` 2>${shellQuote(stderrPath)}` : ""}`;
  const observer = `/bin/sh -c ${shellQuote([
    `if ${changeDirectory}; then ${childCommand}; status=$?; else status=125; fi`,
    `printf '%s\\n' \"$status\" > ${shellQuote(exitStatusPath)}`,
    'exit "$status"',
  ].join("; "))}`;
  return stderrPath ? `${observer} 2>/dev/null` : observer;
}

export function isComposerLine(line: string): boolean {
  return COMPOSER_LINE.test(line);
}

export function isEmptyComposerLine(line: string): boolean {
  return isComposerLine(line) && line.trim().length === 1;
}

export function composerContains(pane: string, text: string): boolean {
  return pane.split("\n").some((line) => isComposerLine(line) && line.includes(text));
}

export function hasEmptyComposer(pane: string): boolean {
  return pane.split("\n").some(isEmptyComposerLine);
}

const LIVE_TURN_STATUS_ROW =
  /^(?:•\s+|\s*)(?:Thinking|Generating|Running|Compacting \d+%|Stopping compaction)(?: \(|…|[ \t]*$)/m;
const LIVE_TURN_RECOVERY_ROWS = [
  /^(?:•\s+|\s*)(?:Conversation too long ·(?:\s+(?:compacting|retrying)|[ \t]*$)|Resuming the interrupted\b|Signed in · retrying\b|Retrying (?:· retrying\b|\(try \d+\))|Retrying without the effort\b|Blocked by the content filter(?:\s+·|[ \t]*$)|(?:Offline|Connection lost|Unreadable reply|Gateway error|Rate limited) · retrying\b|Gateway refused the login ·(?:\s+retrying|[ \t]*$))/m,
  /^⚠ (?:(?:Offline|Connection lost|Unreadable reply|Gateway error|Rate limited|Conversation too long|Retrying) · retrying\b|Gateway refused the login ·(?: retrying\b|[ \t]*$)|Sign-in expired · waiting\b)/m,
];

const MAX_STATUS_ROW_LINES = 3;
const STEERING_BANNER_LINE = /^┋(?: |$)/;
const LIVE_CAUSE_ROW_ENDINGS = [
  /· retrying in \d+/,
  /\bin \d+(?:s|m(?: \d+s)?|h(?: \d+m)?) \(try \d+\)/,
  /· retrying \(try \d+\)/,
];
const LIVE_EXPIRED_WAIT_START = /^(?:• |  )[A-Za-z][A-Za-z0-9_-]* did not send a(?:\s*first|\.\.\.|\s*$)/;
const TERMINAL_CAUSE_ROW = /\bin settings\b|stopped after \d+ attempt/;

function statusRowAboveComposer(pane: string): string[] {
  const lines = pane.split("\n");
  let composerTop = -1;
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    if (isComposerLine(lines[i]!)) {
      composerTop = i;
      while (composerTop > 0 && isComposerLine(lines[composerTop - 1]!)) {
        composerTop -= 1;
      }
      break;
    }
  }
  let end = composerTop - 1;
  while (end >= 0) {
    while (end >= 0 && lines[end]!.trim().length === 0) {
      end -= 1;
    }
    if (end < 0) return [];
    let start = end;
    while (start > 0 && lines[start - 1]!.trim().length > 0) {
      start -= 1;
    }
    let rowEnd = end;
    while (rowEnd >= start && STEERING_BANNER_LINE.test(lines[rowEnd]!)) {
      rowEnd -= 1;
    }
    if (rowEnd < start) {
      end = start - 1;
      continue;
    }
    if (rowEnd - start + 1 > MAX_STATUS_ROW_LINES) return [];
    return lines.slice(start, rowEnd + 1);
  }
  return [];
}

function isLiveCauseStatusRow(row: string[]): boolean {
  const first = row[0];
  if (first === undefined || !/^(?:⚠ |• |  )/.test(first)) return false;
  let joined = [first];
  for (const line of row.slice(1)) {
    const continuation = line.replace(/^  /, "");
    joined = joined.flatMap((text) => [`${text} ${continuation}`, text + continuation]);
  }
  if (joined.some((text) => TERMINAL_CAUSE_ROW.test(text))) return false;
  return joined.some(
    (text) => LIVE_EXPIRED_WAIT_START.test(text) || LIVE_CAUSE_ROW_ENDINGS.some((ending) => ending.test(text)),
  );
}

export function turnSettled(pane: string): boolean {
  if (
    LIVE_TURN_STATUS_ROW.test(pane) ||
    LIVE_TURN_RECOVERY_ROWS.some((pattern) => pattern.test(pane))
  ) {
    return false;
  }
  return !isLiveCauseStatusRow(statusRowAboveComposer(pane));
}

export function fakeGatewaySse(events: object[]) {
  return new Response(
    `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

export function fakeGatewayToolCall(
  id: string,
  name: string,
  input: object,
) {
  return fakeGatewaySse([
    {
      type: "tool-call",
      toolCallId: id,
      toolName: name,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

export function fakeShellRun(
  id: string,
  command: string,
  options: Record<string, unknown> = {},
) {
  return fakeGatewayToolCall(id, "shell", {
    request: {
      yield_time_ms: 30_000,
      ...options,
      action: "run",
      command,
    },
  });
}

const HELD_REVIEW_HEADER = "x-fake-review-held";

export function fakeGatewayPermissionDecision(
  decision: "clear" | "caution" = "clear",
  toolCallId = "permission_decision_1",
  rationale = "test fixture",
  evidence?: string,
  category: "prompt_injection" | "system_harm" = "system_harm",
) {
  const response = fakeGatewayToolCall(toolCallId, "permission_decision", {
    risk: decision === "clear" ? "low" : "high",
    decision,
    rationale,
    ...(evidence === undefined ? {} : { category, evidence }),
  });
  if (decision === "caution" && evidence !== undefined) response.headers.set(HELD_REVIEW_HEADER, "1");
  return response;
}

export function fakeGatewayHeldDecision(
  toolCallId = "permission_decision_1",
  rationale = "test fixture",
) {
  return (body: string) =>
    fakeGatewayPermissionDecision("caution", toolCallId, rationale, reviewedActionEvidence(body));
}

export function confirmationReplay() {
  let held: { body: string; response: Response } | undefined;
  return {
    replay(body: string): Response | undefined {
      if (held?.body !== body) return undefined;
      const { response } = held;
      held = undefined;
      return response;
    },
    record(body: string, response: Response): Response {
      held = response.headers.has(HELD_REVIEW_HEADER) ? { body, response: response.clone() } : undefined;
      return response;
    },
  };
}

export function reviewedActionEvidence(body: string): string {
  const texts: string[] = [];
  const collect = (value: unknown) => {
    if (typeof value === "string") texts.push(value);
    else if (Array.isArray(value)) value.forEach(collect);
    else if (value && typeof value === "object") Object.values(value).forEach(collect);
  };
  collect(JSON.parse(body));
  const instruction = texts.find((text) => text.includes("<permission_review>"));
  if (!instruction) throw new Error("review request has no permission_review instruction");
  const action = instruction.slice(instruction.lastIndexOf("\naction: "));
  const line = action.split("\n").find((entry) => /^(command|arguments_json|path): /.test(entry));
  if (!line) throw new Error("review request has no reviewed action line");
  return line
    .slice(line.indexOf(": ") + 2)
    .replaceAll("&lt;", "<")
    .replaceAll("&gt;", ">")
    .replaceAll("&amp;", "&")
    .slice(0, 160);
}

export function fakeGatewaySerializedToolCall(
  id: string,
  name: string,
  input: string,
  assistantText?: string,
) {
  return fakeGatewaySse([
    ...(assistantText
      ? [{ type: "text-delta", id: "answer_1", delta: assistantText }]
      : []),
    {
      type: "tool-call",
      toolCallId: id,
      toolName: name,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

export function fakeGatewayFinalText(text: string) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 3 },
        outputTokens: { total: 5 },
      },
    },
  ]);
}

export function heldFakeGatewayFinalText() {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  let closed = false;
  let timer: ReturnType<typeof setInterval> | undefined;
  let response: Response | undefined;
  let pendingText: string | undefined;
  const pendingParts: string[] = [];

  const stopTimer = () => {
    if (timer) clearInterval(timer);
    timer = undefined;
  };
  const close = () => {
    if (closed) return;
    closed = true;
    stopTimer();
    controller?.close();
  };
  const finish = (text: string) => {
    if (closed) return;
    if (!controller) {
      pendingText = text;
      return;
    }
    stopTimer();
    controller.enqueue(encoder.encode(
      `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n` +
        `data: ${JSON.stringify({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: {
            inputTokens: { total: 3 },
            outputTokens: { total: 5 },
          },
        })}\n\ndata: [DONE]\n\n`,
    ));
    close();
  };
  const send = (text: string) => {
    if (closed) return;
    const frame = `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n`;
    if (!controller) {
      pendingParts.push(frame);
      return;
    }
    controller.enqueue(encoder.encode(frame));
  };
  const createResponse = () => new Response(
    new ReadableStream<Uint8Array>({
      start(value) {
        controller = value;
        if (closed) {
          value.close();
          return;
        }
        const keepAlive = () => {
          if (!closed) value.enqueue(encoder.encode(": hold-response\n\n"));
        };
        keepAlive();
        timer = setInterval(keepAlive, 50);
        for (const frame of pendingParts.splice(0)) value.enqueue(encoder.encode(frame));
        if (pendingText !== undefined) finish(pendingText);
      },
      cancel() {
        closed = true;
        stopTimer();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
  return {
    get response() {
      response ??= createResponse();
      return response;
    },
    send,
    release: finish,
    dispose: close,
  };
}

export type FakeGatewayResponse =
  | Response
  | ((body: string) => Response | Promise<Response>);

export type FakeGatewayTitleResponse =
  | Response
  | ((body: string, headers: Headers) => Response | Promise<Response>);

export type FakeGatewayModel = {
  id: string;
  type?: string;
  token_pass?: boolean;
  owned_by?: string;
  released?: number;
  tags?: string[];
  context_window?: number;
  max_tokens?: number;
  pricing?: Record<string, unknown>;
  reasoning_options?: Array<{
    type: string;
    values?: string[];
    [key: string]: unknown;
  }>;
  fast_options?: Array<{
    type: string;
    [key: string]: unknown;
  }>;
  fast_variant_of?: string;
};

export type FakeGatewayModelRequest = {
  headers: Headers;
  url: string;
};

export type FakeGatewayOptions = {
  models?:
    | FakeGatewayModel[]
    | ((request: Request) =>
      | FakeGatewayModel[]
      | Response
      | Promise<FakeGatewayModel[] | Response>);
  classifierDecision?: "clear" | "caution";
  classifierResponses?: FakeGatewayResponse[];
  titleResponses?: FakeGatewayTitleResponse[];
  usage?: (url: URL, request: Request) => Response | null | Promise<Response | null>;
  evaluationResponse?: FakeGatewayResponse;
};

export const TITLE_GENERATION_MARKER = "Generate a short title";

export function fakeGatewayTitleDefault() {
  return fakeGatewaySse([{
    type: "finish",
    finishReason: { unified: "stop", raw: "stop" },
    usage: { inputTokens: { total: 2 }, outputTokens: { total: 0 } },
  }]);
}

export function fakeResponsesTitleDefault() {
  return new Response(
    'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":2,"output_tokens":0}}}\n\n',
    { headers: { "content-type": "text/event-stream" } },
  );
}

function serveFakeGateway(
  nextCompletion: (body: string) => Response | Promise<Response>,
  options: FakeGatewayOptions,
) {
  const requests: Array<{ body: string; headers: Headers }> = [];
  const classifierRequests: Array<{ body: string; headers: Headers }> = [];
  const confirmationRequests: Array<{ body: string; headers: Headers }> = [];
  const evaluationRequests: Array<{ body: string; headers: Headers }> = [];
  const classifierResponses = [...(options.classifierResponses ?? [])];
  const confirmations = confirmationReplay();
  const titleRequests: Array<{ body: string; headers: Headers }> = [];
  const titleResponses = [...(options.titleResponses ?? [])];
  const modelRequests: FakeGatewayModelRequest[] = [];
  const completionPorts = new Set<number>();
  const pending = new Set<() => void>();
  const handle = async (req: Request): Promise<Response> => {
    if (new URL(req.url).pathname === "/coding-agent/v1/models") {
      modelRequests.push({ headers: new Headers(req.headers), url: req.url });
      const models = typeof options.models === "function"
        ? await options.models(req)
        : options.models;
      if (models instanceof Response) return models;
      return Response.json({
        data: models ?? [{
          id: FAKE_GATEWAY_MODEL,
          type: "language",
          tags: ["tool-use"],
        }],
      });
    }
    if (req.method === "GET" && options.usage) {
      const answer = await options.usage(new URL(req.url), req);
      if (answer) return answer;
    }
    if (
      req.method === "POST" &&
      new URL(req.url).pathname === "/v4/ai/evaluation-model"
    ) {
      evaluationRequests.push({
        body: await req.text(),
        headers: new Headers(req.headers),
      });
      const evaluationResponse = options.evaluationResponse ??
        Response.json({
          answers: {
            decision: {
              type: "choice",
              choice: "clear",
              probabilities: { clear: 0.99, caution: 0.01 },
            },
          },
          rounding: { probabilityDecimals: 2, scoreDecimals: 2 },
          usage: { inputTokens: 100, outputTokens: 10 },
          warnings: [],
          providerMetadata: {
            typesafe: { confidence: { decision: 0.97 } },
          },
        });
      return typeof evaluationResponse === "function"
        ? await evaluationResponse(evaluationRequests[evaluationRequests.length - 1].body)
        : evaluationResponse;
    }
    if (req.method !== "POST") return new Response("not found", { status: 404 });
    const body = await req.text();
    const headers = new Headers(req.headers);
    if (body.includes("\"permission_decision\"")) {
      const confirmation = confirmations.replay(body);
      if (confirmation) {
        confirmationRequests.push({ body, headers });
        return confirmation;
      }
      classifierRequests.push({ body, headers });
      const next = classifierResponses.shift();
      const response = next
        ? typeof next === "function" ? await next(body) : next
        : options.classifierDecision === "caution"
          ? fakeGatewayHeldDecision()(body)
          : fakeGatewayPermissionDecision("clear");
      return confirmations.record(body, response);
    }
    if (body.includes(TITLE_GENERATION_MARKER)) {
      titleRequests.push({ body, headers });
      const next = titleResponses.shift();
      if (next) return typeof next === "function" ? await next(body, headers) : next;
      return fakeGatewayTitleDefault();
    }
    requests.push({ body, headers });
    const port = server.requestIP(req)?.port;
    if (port !== undefined) completionPorts.add(port);
    return nextCompletion(body);
  };
  const server = Bun.serve({
    port: 0,
    idleTimeout: 0,
    fetch: (req) => untilStopped(pending, handle(req), "fake gateway stopped"),
  });
  return {
    baseUrl: `http://127.0.0.1:${server.port}`,
    chatUrl: `http://127.0.0.1:${server.port}/v4/ai/language-model`,
    requests,
    classifierRequests,
    confirmationRequests,
    evaluationRequests,
    titleRequests,
    modelRequests,
    requestCount() {
      return requests.length;
    },
    completionConnectionCount() {
      return completionPorts.size;
    },
    heldReplyCount() {
      return pending.size;
    },
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
}

export function startFakeGateway(
  responses: FakeGatewayResponse[],
  options: FakeGatewayOptions = {},
) {
  return serveFakeGateway(async (body) => {
    const next = responses.shift();
    if (!next) {
      return new Response("unexpected request", { status: 500 });
    }
    return typeof next === "function" ? await next(body) : next;
  }, options);
}

export function tokenPassCatalog(hasPass: boolean): FakeGatewayModel[] {
  return [
    { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
    ...["moonshotai/kimi-k3", "zai/glm-5.3", "zai/glm-5.3-flash", "deepseek/deepseek-v4.1-flash"].map((id) => ({
      id,
      type: "language",
      tags: ["tool-use"],
      ...(hasPass ? { token_pass: true } : {}),
    })),
  ];
}

export function localCreditsEnv(env: Record<string, string | undefined>): Record<string, string | undefined> {
  if (env.FX_GATEWAY_BASE_URL || env.FX_TEST_GATEWAY_CREDITS_URL) return env;
  return { ...env, FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits" };
}

export function startDynamicFakeGateway(
  response: (body: string) => Response | Promise<Response>,
  options: FakeGatewayOptions = {},
) {
  return serveFakeGateway(response, options);
}

export function startUpgradeServer(
  root: string,
  argvLogPath: string,
  options: {
    revision?: string;
    build?: number;
    relaunchEnv?: Record<string, string>;
  } = {},
): {
  baseUrl: string;
  setRevision: (revision: string, build?: number) => void;
  devChecks: () => number;
  stop: () => void;
} {
  const relaunchExports = Object.entries(options.relaunchEnv ?? {})
    .map(([name, value]) => {
      if (!/^[A-Z_][A-Z0-9_]*$/.test(name)) throw new Error(`relaunchEnv name ${name} is not a shell variable name`);
      return `export ${name}=${shellQuote(value)}\n`;
    })
    .join("");
  const archives = new Map<string, { archive: Buffer; checksum: string }>();
  const archiveFor = (revision: string) => {
    const built = archives.get(revision);
    if (built) return built;
    const artifactDir = join(root, `release-artifact-${revision}`);
    const archivePath = join(root, `fx-${revision}.tar.gz`);
    mkdirSync(artifactDir);
    const script = `#!/bin/sh
# fake fx release ${revision}
{
  printf '%s' "$0"
  for arg in "$@"; do
    printf '\\t%s' "$arg"
  done
  printf '\\n'
} >> ${shellQuote(argvLogPath)}
${relaunchExports}exec ${shellQuote(FX_BIN)} "$@"
`;
    writeFileSync(join(artifactDir, "fx"), script);
    chmodSync(join(artifactDir, "fx"), 0o755);
    const tar = Bun.spawnSync(["tar", "-czf", archivePath, "-C", artifactDir, "fx"]);
    if (tar.exitCode !== 0) throw new Error(tar.stderr.toString());
    const archive = readFileSync(archivePath);
    const entry = { archive, checksum: createHash("sha256").update(archive).digest("hex") };
    archives.set(revision, entry);
    return entry;
  };

  const platform = `${process.platform === "darwin" ? "macos" : "linux"}-${process.arch === "arm64" ? "aarch64" : "x86_64"}`;
  let revision = options.revision ?? "abcdef0123456789abcdef0123456789abcdef01";
  let build = options.build;
  let devChecks = 0;
  const stableRevision = revision;
  archiveFor(revision);
  const stableArchiveRoute = `/v9.9.9/fx-${platform}.tar.gz`;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      const path = new URL(request.url).pathname;
      const devArchiveRoute = `/dev/${revision}/fx-${platform}.tar.gz`;
      if (path === "/latest.txt") return new Response("v9.9.9\n");
      if (path === "/dev.json") {
        devChecks += 1;
        return Response.json(build === undefined ? { version: "9.9.9", commit: revision } : { version: "9.9.9", commit: revision, build });
      }
      if (path === stableArchiveRoute) return new Response(archiveFor(stableRevision).archive);
      if (path === devArchiveRoute) return new Response(archiveFor(revision).archive);
      if (path === `${stableArchiveRoute}.sha256`) return new Response(`${archiveFor(stableRevision).checksum}\n`);
      if (path === `${devArchiveRoute}.sha256`) return new Response(`${archiveFor(revision).checksum}\n`);
      return new Response("not found", { status: 404 });
    },
  });
  return {
    baseUrl: `http://127.0.0.1:${server.port}`,
    setRevision: (next: string, nextBuild?: number) => {
      archiveFor(next);
      revision = next;
      build = nextBuild;
    },
    devChecks: () => devChecks,
    stop: () => server.stop(true),
  };
}

const liveSessions = new Set<TmuxSession>();

function refuseCopiedEnv(
  env: Record<string, string | undefined>,
  inherited: Record<string, string | undefined>,
): void {
  const canary = inherited[RUNNER_CANARY_ENV_KEY];
  if (canary === undefined || env[RUNNER_CANARY_ENV_KEY] !== canary) return;
  throw new Error(
    `TmuxSession env is a copy of process.env: it carries ${RUNNER_CANARY_ENV_KEY}. ` +
      "Build it with fxChildEnv(...), or set only the names the test needs.",
  );
}

export function buildTmuxLaunchCommand(opts: {
  cmd: string;
  cwd: string;
  env: Record<string, string | undefined>;
  stderrPath?: string;
  exitStatusPath: string;
  launchScriptPath: string;
  startGate?: string;
  inheritedEnv?: Record<string, string | undefined>;
}): {
  sessionEnvArgs: string[];
  launchScript: string;
  tmuxCommand: string;
} {
  const inherited = opts.inheritedEnv ?? process.env;
  refuseCopiedEnv(opts.env, inherited);
  const env = localCreditsEnv(opts.env);
  const authEnvKeys = new Set<string>(CREDENTIAL_ENV_KEYS);
  const unsetArgs = Object.entries(env).flatMap(([key, value]) =>
    value === undefined ? ["-u", shellQuote(key)] : []
  );
  const defaultUnsetArgs = DEFAULT_UNSET_ENV_KEYS.flatMap((key) =>
    Object.prototype.hasOwnProperty.call(env, key) ? [] : ["-u", shellQuote(key)]
  );
  const assignmentArgs = Object.entries(env).flatMap(([key, value]) =>
    value === undefined || authEnvKeys.has(key) ? [] : [shellQuote(`${key}=${value}`)]
  );
  const sessionEnvArgs = Object.entries(env).flatMap(([key, value]) =>
    value === undefined || !authEnvKeys.has(key) ? [] : ["-e", `${key}=${value}`]
  );
  const mirroredEnv = MIRRORED_ENV_KEYS.flatMap((key) =>
    Object.prototype.hasOwnProperty.call(env, key)
      ? []
      : [[key, inherited[key]] as const]
  );
  const mirroredUnsetArgs = mirroredEnv.flatMap(([key, value]) =>
    value === undefined ? ["-u", shellQuote(key)] : []
  );
  const mirroredAssignmentArgs = mirroredEnv.flatMap(([key, value]) =>
    value === undefined ? [] : [shellQuote(`${key}=${value}`)]
  );
  const defaultArgs = [
    ["FX_DISABLE_KEYCHAIN", "1"],
    ["FX_TEST_SKIP_ONBOARDING", "1"],
    ...Object.entries(fxEnvChanges().set),
    ["FX_TEST_INPUT_LOOP_NETWORK_GUARD", "1"],
  ].flatMap(([key, value]) =>
    Object.prototype.hasOwnProperty.call(env, key) ? [] : [shellQuote(`${key}=${value}`)]
  );
  const envArgs = [
    ...unsetArgs,
    ...mirroredUnsetArgs,
    ...defaultUnsetArgs,
    ...defaultArgs,
    ...mirroredAssignmentArgs,
    ...assignmentArgs,
  ];
  const envStr = envArgs.length > 0 ? `/usr/bin/env ${envArgs.join(" ")}` : "";
  const command = envStr ? `${envStr} ${opts.cmd}` : opts.cmd;
  const launchScript = opts.stderrPath ? `exec ${command}\n` : `${command}\n`;
  const observedCmd = buildObservedCommand(
    `/bin/sh ${shellQuote(opts.launchScriptPath)}`,
    opts.stderrPath,
    opts.exitStatusPath,
    opts.cwd,
  );
  const tmuxCommand = opts.startGate
    ? `tmux wait-for ${shellQuote(opts.startGate)} && exec ${observedCmd}`
    : observedCmd;
  return { sessionEnvArgs, launchScript, tmuxCommand };
}

export class TmuxSession {
  readonly name: string;
  private readonly socketName?: string;
  private readonly exitStatusPath: string;
  private readonly launchScriptPath: string;
  private readonly stderrPath?: string;
  private killed = false;

  private constructor(
    name: string,
    exitStatusPath: string,
    launchScriptPath: string,
    socketName?: string,
    stderrPath?: string,
  ) {
    this.name = name;
    this.exitStatusPath = exitStatusPath;
    this.launchScriptPath = launchScriptPath;
    this.socketName = socketName;
    this.stderrPath = stderrPath;
  }

  private endedNote(): string {
    if (this.isAlive()) return "";
    let status = "not recorded";
    try {
      status = readFileSync(this.exitStatusPath, "utf8").trim() || status;
    } catch {}
    let stderrTail = "";
    if (this.stderrPath) {
      try {
        const stderr = readFileSync(this.stderrPath);
        stderrTail = stderr.subarray(Math.max(0, stderr.length - 2000)).toString("utf8");
      } catch {}
    }
    return `\nThe tmux session has ended; its program's exit status: ${status}.` +
      (this.stderrPath ? `\nIts stderr (last 2000 bytes):\n${stderrTail}` : "");
  }

  static async create(opts?: {
    cmd?: string;
    cwd?: string;
    env?: Record<string, string | undefined>;
    width?: number;
    height?: number;
    stderrPath?: string;
    remainOnExit?: boolean;
    minimumHistoryLines?: number;
    startupWaitMs?: number;
    isolated?: boolean;
    socketName?: string;
  }): Promise<TmuxSession> {
    const {
      cmd = shellQuote(FX_BIN),
      cwd = REPO_ROOT,
      env: requestedEnv = {},
      width = 120,
      height = 40,
      stderrPath,
      remainOnExit = false,
      minimumHistoryLines,
      startupWaitMs = 1000,
      isolated = false,
      socketName,
    } = opts ?? {};

    if (
      minimumHistoryLines !== undefined &&
      (!Number.isInteger(minimumHistoryLines) || minimumHistoryLines < 0)
    ) {
      throw new Error(
        `minimumHistoryLines must be a non-negative integer, got ${minimumHistoryLines}`,
      );
    }

    const sequence = ++sessionCounter;
    const name = `fx-test-${process.pid}-${sequence}`;
    const resolvedSocketName = socketName ?? (isolated
      ? `fx-e2e-${process.pid}-${sequence}-${Date.now()}`
      : undefined);
    const startGate = `${name}-start`;
    const exitStatusPath = join(tmpdir(), `${name}.exit-status`);
    const launchScriptPath = join(tmpdir(), `${name}.launch.sh`);
    rmSync(exitStatusPath, { force: true });
    rmSync(launchScriptPath, { force: true });

    const gatedLaunch = remainOnExit || minimumHistoryLines !== undefined;
    const { sessionEnvArgs, launchScript, tmuxCommand } = buildTmuxLaunchCommand({
      cmd,
      cwd,
      env: requestedEnv,
      stderrPath,
      exitStatusPath,
      launchScriptPath,
      startGate: gatedLaunch ? startGate : undefined,
    });
    const processEnv = fxChildEnv({ FX_DISABLE_KEYCHAIN: "1" });

    const tmuxPrefix = [...(resolvedSocketName ? ["-L", resolvedSocketName] : []), ...TMUX_NO_CONFIG];
    const setupSessionName = `${name}-setup`;
    const killSetupSession = () => {
      try {
        execFileSync(
          "tmux",
          [...tmuxPrefix, "kill-session", "-t", setupSessionName],
          { stdio: "pipe", env: processEnv },
        );
      } catch {}
    };
    let serverHistoryLines: number | undefined;
    if (minimumHistoryLines !== undefined) {
      execFileSync(
        "tmux",
        [
          ...tmuxPrefix,
          "new-session",
          "-d",
          "-s",
          setupSessionName,
          "sleep 60",
        ],
        { env: processEnv, stdio: "pipe" },
      );
      try {
        const value = execFileSync(
          "tmux",
          [
            ...tmuxPrefix,
            "show-options",
            "-gv",
            "history-limit",
          ],
          { encoding: "utf8", env: processEnv, stdio: ["ignore", "pipe", "pipe"] },
        ).trim();
        const parsed = Number.parseInt(value, 10);
        if (!Number.isSafeInteger(parsed) || parsed < 0) {
          throw new Error(`invalid tmux history limit: ${JSON.stringify(value)}`);
        }
        serverHistoryLines = parsed;
      } catch (err) {
        killSetupSession();
        throw err;
      }
    }
    const launchPrefix = minimumHistoryLines === undefined
      ? tmuxPrefix
      : [
        ...tmuxPrefix,
        "set-option",
        "-g",
        "history-limit",
        String(Math.max(serverHistoryLines!, minimumHistoryLines)),
        ";",
      ];
    const launchSuffix = minimumHistoryLines === undefined
      ? []
      : [
        ";",
        "set-option",
        "-w",
        "-t",
        `${name}:0`,
        "history-limit",
        String(Math.max(serverHistoryLines!, minimumHistoryLines)),
        ";",
        "set-option",
        "-g",
        "history-limit",
        String(serverHistoryLines!),
        ";",
        "kill-session",
        "-t",
        setupSessionName,
      ];
    writeFileSync(launchScriptPath, launchScript, { mode: 0o600 });
    try {
      execFileSync(
        "tmux",
        [
          ...launchPrefix,
          "new-session",
          "-d",
          "-s",
          name,
          "-x",
          String(width),
          "-y",
          String(height),
          ...sessionEnvArgs,
          tmuxCommand,
          ...launchSuffix,
        ],
        { cwd, stdio: "pipe", env: processEnv },
      );
    } catch (err) {
      if (minimumHistoryLines !== undefined) {
        try {
          execFileSync(
            "tmux",
            [
              ...tmuxPrefix,
              "set-option",
              "-g",
              "history-limit",
              String(serverHistoryLines!),
            ],
            { stdio: "pipe", env: processEnv },
          );
        } catch {}
        try {
          execFileSync("tmux", [...tmuxPrefix, "kill-session", "-t", name], {
            stdio: "pipe",
            env: processEnv,
          });
        } catch {}
        killSetupSession();
        if (String(err).includes("value is")) {
          throw new Error(
            `tmux history limit ${serverHistoryLines} is below required minimum ${minimumHistoryLines}`,
            { cause: err },
          );
        }
      }
      rmSync(exitStatusPath, { force: true });
      rmSync(launchScriptPath, { force: true });
      throw err;
    }
    const session = new TmuxSession(
      name,
      exitStatusPath,
      launchScriptPath,
      resolvedSocketName,
      stderrPath,
    );
    liveSessions.add(session);
    try {
      for (const key of CREDENTIAL_ENV_KEYS) {
        try {
          execFileSync(
            "tmux",
            [...tmuxPrefix, "set-environment", "-u", "-t", name, key],
            { env: processEnv, stdio: "pipe" },
          );
        } catch (err) {
          if (session.isAlive()) throw err;
        }
      }
      if (remainOnExit) {
        execFileSync(
          "tmux",
          [...tmuxPrefix, "set-option", "-w", "-t", `${name}:0`, "remain-on-exit", "on"],
          { stdio: "pipe" },
        );
        const value = execFileSync(
          "tmux",
          [...tmuxPrefix, "show-options", "-w", "-v", "-t", `${name}:0`, "remain-on-exit"],
          { stdio: "pipe", encoding: "utf-8" },
        ).trim();
        if (value !== "on") {
          throw new Error(
            `tmux remain-on-exit verification failed for ${name}: ${JSON.stringify(value)}`,
          );
        }
      }

      if (minimumHistoryLines !== undefined) {
        const inherited = session.historyLimit();
        if (inherited < minimumHistoryLines) {
          throw new Error(
            `tmux history limit ${inherited} is below required minimum ${minimumHistoryLines}`,
          );
        }
      }

      if (gatedLaunch) {
        execFileSync("tmux", [...tmuxPrefix, "wait-for", "-S", startGate], {
          stdio: "pipe",
        });
      }
      await sleep(startupWaitMs);
      return session;
    } catch (err) {
      await session.kill();
      throw err;
    }
  }

  async sendKeys(keys: string): Promise<void> {
    execSync(`${this.tmuxCommand()} send-keys -t ${this.name} ${keys}`, {
      stdio: "pipe",
    });
    await sleep(100);
  }

  async sendInterruptEscapePair(hintTimeoutMs = 15_000): Promise<void> {
    await this.sendKeys("Escape");
    await this.waitForText("esc again to interrupt", hintTimeoutMs);
    await sleep(150);
    await this.sendKeys("Escape");
    await sleep(250);
    const pane = await this.capturePane();
    if (
      pane.includes("esc again to interrupt") ||
      pane.includes("esc esc interrupt") ||
      pane.includes("esc esc to interrupt")
    ) {
      await this.sendKeys("Escape");
    }
  }

  sendKeysImmediate(keys: readonly string[]): void {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, ...keys]),
      { stdio: "pipe" },
    );
  }

  sendRepeatedKeyThenImmediate(key: string, count: number, nextKey: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs([
        "send-keys",
        "-N",
        String(count),
        "-t",
        this.name,
        key,
        ";",
        "send-keys",
        "-t",
        this.name,
        nextKey,
      ]),
      { stdio: "pipe" },
    );
  }

  sendLiteralImmediate(text: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, "-l", "--", text]),
      { stdio: "pipe" },
    );
  }

  async sendLiteral(text: string): Promise<void> {
    await this.sendLiteralText(text);
  }

  async sendText(text: string): Promise<void> {
    await this.sendLiteralText(text);
    await this.sendKeys("Enter");
  }

  async pasteText(text: string): Promise<void> {
    const buffer = `${this.name}-paste`;
    execFileSync("tmux", this.tmuxArgs(["load-buffer", "-b", buffer, "-"]), {
      input: text,
      stdio: ["pipe", "pipe", "pipe"],
    });
    execFileSync(
      "tmux",
      this.tmuxArgs(["paste-buffer", "-d", "-p", "-b", buffer, "-t", this.name]),
      { stdio: "pipe" },
    );
    await sleep(250);
  }

  async sendLiteralText(text: string): Promise<void> {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, "-l", "--", text]),
      { stdio: "pipe" },
    );
    await sleep(50);
  }

  async sendHexBytes(hexBytes: readonly string[]): Promise<void> {
    for (let offset = 0; offset < hexBytes.length; offset += TMUX_HEX_CHUNK_BYTES) {
      execFileSync(
        "tmux",
        this.tmuxArgs([
          "send-keys",
          "-t",
          this.name,
          "-H",
          ...hexBytes.slice(offset, offset + TMUX_HEX_CHUNK_BYTES),
        ]),
        { stdio: "pipe" },
      );
    }
    await sleep(150);
  }

  async sendFragmentedHexBytes(
    hexBytes: readonly string[],
    delayMs: number,
    injectionLogPath: string,
  ): Promise<void> {
    if (!Number.isInteger(delayMs) || delayMs < 0) {
      throw new Error(`delayMs must be a non-negative integer, got ${delayMs}`);
    }
    writeFileSync(
      injectionLogPath,
      hexBytes.map((byte, index) =>
        `write=${index + 1}/${hexBytes.length} byte=${byte} delay_before_ms=${index === 0 ? 0 : delayMs}`
      ).join("\n") + "\n",
    );
    for (const [index, byte] of hexBytes.entries()) {
      execFileSync("tmux", this.tmuxArgs(["send-keys", "-t", this.name, "-H", byte]), {
        stdio: "pipe",
      });
      if (index + 1 < hexBytes.length) await sleep(delayMs);
    }
    await sleep(150);
  }

  async capturePane(): Promise<string> {
    try {
      return execSync(`${this.tmuxCommand()} capture-pane -t ${this.name} -p`, {
        stdio: "pipe",
        encoding: "utf-8",
        maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
      });
    } catch {
      return "";
    }
  }

  async captureFullScrollback(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["capture-pane", "-t", this.name, "-p", "-S", "-"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
          maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
        },
      );
    } catch {
      return "";
    }
  }

  async captureFullScrollbackEscapes(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["capture-pane", "-t", this.name, "-e", "-p", "-S", "-"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
          maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
        },
      );
    } catch {
      return "";
    }
  }

  async paneTitle(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["display-message", "-p", "-t", this.name, "#{pane_title}"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
        },
      ).trimEnd();
    } catch {
      return "";
    }
  }

  async resizeWindow(cols: number, rows: number, settleMs = 250): Promise<void> {
    execSync(`${this.tmuxCommand()} resize-window -t ${this.name} -x ${cols} -y ${rows}`, {
      stdio: "pipe",
    });
    await sleep(settleMs);
  }

  async capturePaneEscapes(): Promise<string> {
    try {
      return execSync(`${this.tmuxCommand()} capture-pane -t ${this.name} -e -p -J`, {
        stdio: "pipe",
        encoding: "utf-8",
        maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
      });
    } catch {
      return "";
    }
  }

  startPaneOutputCapture(path: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs([
        "pipe-pane",
        "-O",
        "-t",
        this.name,
        `cat >> ${shellQuote(path)}`,
      ]),
      { stdio: "pipe" },
    );
  }

  async capturePaneGrid(): Promise<string[]> {
    const raw = await this.capturePane();
    if (raw.length === 0) return [];
    return raw.replace(/\n$/, "").split("\n");
  }

  async snapshot(): Promise<{ grid: string[]; escapes: string; alive: boolean }> {
    return {
      grid: await this.capturePaneGrid(),
      escapes: await this.capturePaneEscapes(),
      alive: this.isAlive(),
    };
  }

  paneSize(): { cols: number; rows: number } {
    const raw = execSync(
      `${this.tmuxCommand()} display-message -t ${this.name} -p "#{pane_width}x#{pane_height}"`,
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const [cols, rows] = raw.split("x").map((s) => parseInt(s, 10));
    return { cols, rows };
  }

  panePid(): number {
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs([
        "display-message",
        "-t",
        `${this.name}:0.0`,
        "-p",
        "#{pane_pid}",
      ]),
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const value = Number.parseInt(raw, 10);
    if (!Number.isSafeInteger(value) || value <= 0) {
      throw new Error(`Invalid tmux pane PID: ${JSON.stringify(raw)}`);
    }
    return value;
  }

  processPid(): number {
    let parent = this.panePid();
    for (let depth = 0; depth < 4; depth += 1) {
      let children = "";
      try {
        children = execFileSync("pgrep", ["-P", String(parent)], {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
        });
      } catch {}
      const child = parseSingleChildPid(children, parent);
      const childCmd = processCommandLine(child);
      if (!childCmd.includes(this.exitStatusPath) && !childCmd.includes(this.launchScriptPath)) return child;
      parent = child;
    }
    throw new Error(`no command process under tmux pane ${this.panePid()}`);
  }

  historyLimit(): number {
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs([
        "display-message",
        "-t",
        this.name,
        "-p",
        "#{history_limit}",
      ]),
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const value = Number.parseInt(raw, 10);
    if (!Number.isInteger(value) || value < 0) {
      throw new Error(`Invalid tmux history limit: ${JSON.stringify(raw)}`);
    }
    return value;
  }

  paneStatus(): { dead: boolean; status: number | null } {
    const target = `${this.name}:0.0`;
    let reply: PaneStatusReply;
    try {
      reply = {
        output: execFileSync(
          "tmux",
          this.tmuxArgs(["display-message", "-t", target, "-p", PANE_STATUS_FORMAT]),
          { stdio: "pipe", encoding: "utf-8" },
        ),
      };
    } catch (err) {
      const stderr = String((err as { stderr?: unknown }).stderr ?? "").trim();
      reply = { error: stderr || String(err) };
    }
    return paneStatusFromTmux(target, reply, () => this.recordedExitStatus());
  }

  remainOnExitFormat(): string {
    const target = `${this.name}:0.0`;
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs(["display-message", "-t", target, "-p", "#{pane_id}|#{remain-on-exit-format}"]),
      { stdio: "pipe", encoding: "utf-8" },
    ).replace(/\n$/, "");
    const separator = raw.indexOf("|");
    if (separator <= 0) throw new Error(`tmux found no pane ${target}: ${JSON.stringify(raw)}`);
    return raw.slice(separator + 1);
  }

  isPaneAlive(): boolean {
    return !this.paneStatus().dead;
  }

  cursorPosition(): { row: number; col: number } {
    const raw = execSync(
      `${this.tmuxCommand()} display-message -t ${this.name} -p "#{cursor_y} #{cursor_x}"`,
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const values = raw.split(/\s+/).map((value) => Number.parseInt(value, 10));
    if (
      values.length !== 2 ||
      !Number.isInteger(values[0]) ||
      !Number.isInteger(values[1]) ||
      values[0] < 0 ||
      values[1] < 0
    ) {
      throw new Error(`Invalid tmux cursor position: ${JSON.stringify(raw)}`);
    }
    const [row, col] = values;
    return { row, col };
  }

  async waitForCursor(
    predicate: (position: { row: number; col: number }) => boolean,
    timeoutMs = 3_000,
  ): Promise<{ row: number; col: number }> {
    const start = Date.now();
    let lastMatch = "";
    let lastObserved: { row: number; col: number } | null = null;
    let stableMatches = 0;
    while (Date.now() - start < timeoutMs) {
      let position: { row: number; col: number };
      try {
        position = this.cursorPosition();
      } catch (err) {
        const note = this.endedNote();
        if (!note) throw err;
        throw new Error(`Cannot read the cursor in ${this.name}; last=${JSON.stringify(lastObserved)}${note}`);
      }
      lastObserved = position;
      const key = `${position.row}:${position.col}`;
      if (predicate(position)) {
        stableMatches = key === lastMatch ? stableMatches + 1 : 1;
        lastMatch = key;
        if (stableMatches >= 2) return position;
      } else {
        lastMatch = "";
        stableMatches = 0;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for cursor predicate in ${this.name}; last=${JSON.stringify(lastObserved)}${this.endedNote()}`,
    );
  }

  async waitForPane(
    predicate: (pane: string) => boolean,
    timeoutMs = 3_000,
  ): Promise<string> {
    const start = Date.now();
    let lastPane = "";
    while (Date.now() - start < timeoutMs) {
      const pane = await this.capturePane();
      lastPane = pane;
      if (predicate(pane)) return pane;
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for pane predicate in ${this.name}.\nLast pane:\n${lastPane}${this.endedNote()}`,
    );
  }

  async waitForStableGrid(
    expected: string[],
    normalize: (grid: string[]) => string[] = (grid) => grid,
    timeoutMs = 3_000,
  ): Promise<string[]> {
    const normalizedExpected = normalize(expected);
    const deadline = Date.now() + timeoutMs;
    let latest: string[] = [];
    while (Date.now() < deadline) {
      latest = await this.capturePaneGrid();
      const normalizedLatest = normalize(latest);
      if (normalizedLatest.length === normalizedExpected.length &&
          normalizedLatest.every((line, index) => line === normalizedExpected[index])) {
        return latest;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable terminal grid.\nExpected:\n${expected.join("\n")}\nActual:\n${latest.join("\n")}${this.endedNote()}`,
    );
  }

  async waitForText(
    pattern: string | RegExp,
    timeoutMs = 15_000,
  ): Promise<string> {
    return this.waitForPane(
      (pane) => typeof pattern === "string"
        ? pane.includes(pattern)
        : pattern.test(pane),
      timeoutMs,
    );
  }

  async waitForReplyAndTurnEnd(text: string, timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(
      (pane) => pane.includes(text) && turnSettled(pane),
      timeoutMs,
    );
  }

  async waitForComposer(timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(hasEmptyComposer, timeoutMs);
  }

  async waitForStableComposer(
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousPane = "";
    let lastPane = "";
    while (Date.now() < deadline) {
      const pane = await this.capturePane();
      lastPane = pane;
      if (hasEmptyComposer(pane)) {
        if (pane !== previousPane) {
          previousPane = pane;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return pane;
        }
      } else {
        previousPane = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable composer in ${this.name}.\nLast pane:\n${lastPane}${this.endedNote()}`,
    );
  }

  async waitForStableScrollback(
    predicate: (scrollback: string) => boolean,
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousScrollback = "";
    let lastScrollback = "";
    while (Date.now() < deadline) {
      const scrollback = await this.captureFullScrollback();
      lastScrollback = scrollback;
      if (predicate(scrollback)) {
        if (scrollback !== previousScrollback) {
          previousScrollback = scrollback;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return scrollback;
        }
      } else {
        previousScrollback = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable scrollback in ${this.name}.\nLast scrollback:\n${lastScrollback}${this.endedNote()}`,
    );
  }

  async waitForSessionEnd(timeoutMs = 10_000): Promise<boolean> {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      if (!this.isAlive()) return true;
      await sleep(500);
    }
    const pane = await this.capturePane();
    throw new Error(
      `Timed out waiting for tmux session ${this.name} to exit after ${timeoutMs}ms.\nLast pane:\n${pane}`,
    );
  }

  isAlive(): boolean {
    try {
      execSync(`${this.tmuxCommand()} has-session -t ${this.name}`, { stdio: "pipe" });
      return true;
    } catch {
      return false;
    }
  }

  async kill(): Promise<void> {
    liveSessions.delete(this);
    if (this.killed) return;
    this.killed = true;
    try {
      execSync(`${this.tmuxCommand()} kill-session -t ${this.name}`, { stdio: "pipe" });
    } catch {}

    const deadline = Date.now() + 1_000;
    let missingServerChecks = 0;
    while (Date.now() < deadline) {
      try {
        execFileSync(
          "tmux",
          this.tmuxArgs(["list-sessions", "-F", "#{session_name}"]),
          { stdio: "pipe" },
        );
        break;
      } catch {
        missingServerChecks += 1;
        if (missingServerChecks === 2) break;
        await sleep(25);
      }
    }
    rmSync(this.exitStatusPath, { force: true });
    rmSync(this.launchScriptPath, { force: true });
  }

  killPane(): void {
    execFileSync("tmux", this.tmuxArgs(["kill-pane", "-t", this.name]), { stdio: "pipe" });
  }

  recordedExitStatus(): number | null {
    try {
      const value = Number.parseInt(readFileSync(this.exitStatusPath, "utf8").trim(), 10);
      return Number.isSafeInteger(value) && value >= 0 && value <= 255 ? value : null;
    } catch {
      return null;
    }
  }

  private tmuxArgs(args: string[]): string[] {
    return this.socketName ? ["-L", this.socketName, ...args] : args;
  }

  private tmuxCommand(): string {
    return this.socketName
      ? `tmux -L ${shellQuote(this.socketName)}`
      : "tmux";
  }
}

export async function killLiveTmuxSessions(): Promise<void> {
  for (const session of [...liveSessions]) await session.kill();
}

export function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

export function tmuxAvailable(): boolean {
  try {
    execSync("tmux -V", { stdio: "pipe" });
    return true;
  } catch {
    return false;
  }
}

export function lastComposerLine(pane: string): string | undefined {
  const barLines = pane
    .split("\n")
    .map((line) => line.trimEnd())
    .filter((line) => line.startsWith("┃"));
  return barLines.at(-1);
}
