import { maxCoreMessageBytes } from "./core-output.js";
import { codexSubscription } from "./chatgpt.js";
import { customProviderDefinition, customProviderSpec } from "./custom-provider.js";
import { googleApiKeySpec } from "./google.js";
import { grokSubscription } from "./grok.js";
import { createSubscriptionAuthorizer, credentialMemory } from "./subscription.js";
import { toolObservation } from "./tool-observation.js";

const subscriptionProviders = new Set(["codex", "grok"]);
const apiKeyProviders = new Set(["google"]);

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const strictDecoder = new TextDecoder("utf-8", { fatal: true });
const maxInstructionsBytes = 64 * 1024;
const maxApiKeyBytes = 64 * 1024;
const maxModelBytes = 1024;
const maxEffortBytes = 64;
const maxUrlBytes = 16 * 1024;
const unfinishedToolOutput = "fx stopped while this tool was running, so it may have partly run. Check its effects before running it again.";
const maxModelCatalogBytes = 4 * 1024 * 1024;
const maxModelCatalogEntries = 10_000;
const transportActivityIntervalMs = 250;
const maxUnreadEventBytes = 1024 * 1024;
const maxUnreadEvents = 256;
const maxPromptImages = 8;
const maxPromptImageDataBytes = 5 * 1024 * 1024;
const maxPromptImagesDataBytes = 8 * 1024 * 1024;
const maxPromptImageBytes = (maxPromptImageDataBytes / 4) * 3;
const maxPromptImagesBytes = (maxPromptImagesDataBytes / 4) * 3;
const maxPendingAttachments = 8;
const maxPendingAttachmentBytes = 8 * 1024 * 1024;
const maxCheckpointBytes = 4 * 1024 * 1024;
const maxJournalBytes = 4 * 1024 * 1024;
const maxPromptFrameBytes = 8 * 1024 * 1024;
const promptFrameEnvelopeBytes = 128;
const maxSteeringMessageBytes = 64 * 1024;
const maxSteeringMessages = 64;
const maxSteeringQueueBytes = 1024 * 1024;
const maxToolStartInputBytes = 64 * 1024;

function boundedString(value, name, maxBytes, required) {
  if (value === undefined && !required) return undefined;
  if (typeof value !== "string" || value.length === 0) {
    throw new TypeError(`${name} ${required ? "is required and " : ""}must be a non-empty string`);
  }
  if (encoder.encode(value).length > maxBytes) {
    throw new RangeError(`${name} exceeds the ${maxBytes} byte libfx limit`);
  }
  return value;
}

function validateGatewayChatUrl(value) {
  if (value === undefined) return;
  boundedString(value, "gatewayChatUrl", maxUrlBytes, false);
  let url;
  try { url = new URL(value); } catch { throw new TypeError("gatewayChatUrl must be a valid URL"); }
  if (url.username || url.password || url.hash) {
    throw new TypeError("gatewayChatUrl must not contain credentials or a fragment");
  }
  if (url.href === "https://ai-gateway.vercel.sh/v4/ai/language-model") return;
  if (url.href === "https://ai-gateway.vercel.sh/v3/ai/language-model") return;
  const loopback = url.hostname === "127.0.0.1" || url.hostname === "[::1]" || url.hostname === "localhost";
  if (url.protocol !== "http:" || !loopback || !url.port) {
    throw new TypeError("gatewayChatUrl must use the canonical Gateway or explicit loopback HTTP");
  }
}

function normalizeEffort(value) {
  if (value === undefined) return undefined;
  boundedString(value, "effort", maxEffortBytes, false);
  if (!/^[A-Za-z0-9._-]+$/.test(value)) {
    throw new TypeError('effort must use only letters, digits, ".", "-", or "_"');
  }
  return value;
}

function normalizeFast(value) {
  if (value === undefined) return undefined;
  if (typeof value !== "boolean") {
    throw new TypeError("fast must be a boolean");
  }
  return value;
}

function normalizeUltrafast(value) {
  if (value === undefined) return undefined;
  if (typeof value !== "boolean") {
    throw new TypeError("ultrafast must be a boolean");
  }
  return value;
}

export function normalizeModelChoice(options) {
  if (options.model !== null && typeof options.model === "object" && !Array.isArray(options.model)) {
    if (Object.hasOwn(options, "effort") || Object.hasOwn(options, "fast") || Object.hasOwn(options, "ultrafast")) {
      throw new TypeError("model options cannot be mixed with top-level effort, fast, or ultrafast");
    }
    const model = options.model;
    for (const name of Object.keys(model)) {
      if (name !== "id" && name !== "effort" && name !== "fast" && name !== "ultrafast") {
        throw new TypeError(`unsupported model option: ${name}`);
      }
    }
    return {
      model: boundedString(model.id, "model.id", maxModelBytes, true),
      effort: normalizeEffort(model.effort),
      fast: normalizeFast(model.fast),
      ultrafast: normalizeUltrafast(model.ultrafast),
    };
  }
  return {
    model: boundedString(options.model, "model", maxModelBytes, false),
    effort: normalizeEffort(options.effort),
    fast: normalizeFast(options.fast),
    ultrafast: normalizeUltrafast(options.ultrafast),
  };
}

function normalizeObserve(options) {
  if (options.observe !== undefined && options.hooks !== undefined) {
    throw new TypeError("pass observe or hooks, not both; hooks is the old name of observe");
  }
  const name = options.observe === undefined ? "hooks" : "observe";
  const observer = options.observe === undefined ? options.hooks : options.observe;
  if (observer === undefined) return undefined;
  if (!observer || typeof observer !== "object" || Array.isArray(observer) || typeof observer.onEvent !== "function") {
    throw new TypeError(`${name} must be an object with onEvent()`);
  }
  if (observer.onError !== undefined && typeof observer.onError !== "function") throw new TypeError(`${name}.onError must be a function`);
  if (observer.captureContent !== undefined && typeof observer.captureContent !== "boolean") throw new TypeError(`${name}.captureContent must be a boolean`);
  const normalized = {
    captureContent: observer.captureContent === true,
    onEvent: observer.onEvent.bind(observer),
    ...(observer.onError === undefined ? {} : { onError: observer.onError.bind(observer) }),
    ...(observer.parent === undefined ? {} : { parent: { ...observer.parent } }),
  };
  if (normalized.parent !== undefined) {
    for (const field of ["rootSessionId", "sessionId", "turnId", "callId"]) {
      const id = normalized.parent[field];
      if (typeof id !== "string" || id.length === 0 || id.length > 1024) throw new TypeError(`${name}.parent.${field} must be a bounded identity`);
    }
  }
  return normalized;
}

export function normalizeAgentOptions(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new TypeError("createFxEngine() options must be an object");
  }
  const options = { ...value };
  const observer = normalizeObserve(options);
  delete options.observe;
  if (observer === undefined) delete options.hooks;
  else options.hooks = observer;
  if (Object.hasOwn(options, "env")) {
    throw new TypeError("createFxEngine() does not accept env; pass apiKey and model directly");
  }
  const custom = options.provider !== null && typeof options.provider === "object"
    ? customProviderDefinition(options.provider)
    : undefined;
  if (!custom && options.provider !== undefined && options.provider !== "gateway" && !subscriptionProviders.has(options.provider) && !apiKeyProviders.has(options.provider)) {
    throw new TypeError("provider must be \"gateway\", \"google\", \"codex\", \"grok\" or a custom provider { name, baseUrl }");
  }
  options.customProvider = custom;
  options.providerName = custom ? custom.name : options.provider;
  const subscription = subscriptionProviders.has(options.provider);
  const hostKeyProvider = apiKeyProviders.has(options.provider);
  options.apiKey = boundedString(options.apiKey, "apiKey", maxApiKeyBytes, !subscription && !hostKeyProvider && !custom);
  if ((subscription || hostKeyProvider) && typeof options.credentials !== "function") {
    throw new TypeError(`provider "${options.provider}" needs a credentials() function`);
  }
  if (!subscription && !hostKeyProvider && !custom && options.credentials !== undefined) {
    throw new TypeError("credentials needs provider \"google\", \"codex\", \"grok\" or a custom provider");
  }
  for (const name of ["onCredentials", "refreshLock"]) {
    if (!subscription && options[name] !== undefined) throw new TypeError(`${name} needs provider "codex" or "grok"`);
  }
  for (const name of ["credentials", "onCredentials", "refreshLock"]) {
    if (options[name] !== undefined && typeof options[name] !== "function") throw new TypeError(`${name} must be a function`);
  }
  Object.assign(options, normalizeModelChoice(options));
  if (custom && options.model === undefined) throw new TypeError("a custom provider needs a model");
  if ((subscription || hostKeyProvider) && options.model === undefined) {
    throw new TypeError(`provider "${options.provider}" needs a model; fx's default model is an AI Gateway id`);
  }
  validateGatewayChatUrl(options.gatewayChatUrl);
  if (options.resizeImage !== undefined && typeof options.resizeImage !== "function") {
    throw new TypeError("resizeImage must be a function");
  }
  if (options.sessionId !== undefined && options.sessionId !== null && !validSessionId(options.sessionId)) {
    throw new TypeError(`sessionId must be ${sessionIdRule}`);
  }
  if (options.modelCatalog !== undefined) options.modelCatalogBody = modelCatalogBody(options.modelCatalog);
  if (options.persistence !== undefined) {
    const persistence = options.persistence;
    if (!persistence || typeof persistence !== "object" ||
      typeof persistence.load !== "function" || typeof persistence.append !== "function" ||
      (persistence.saveCheckpoint !== undefined && typeof persistence.saveCheckpoint !== "function")) {
      throw new TypeError("persistence must be an object with load(), append() and, optionally, saveCheckpoint()");
    }
    if (options.checkpoint !== undefined) {
      throw new TypeError("persistence cannot be combined with checkpoint");
    }
  }
  if (options.checkpointAfterBytes !== undefined) {
    if (options.persistence === undefined) throw new TypeError("checkpointAfterBytes needs persistence");
    if (!Number.isSafeInteger(options.checkpointAfterBytes) || options.checkpointAfterBytes < 0) {
      throw new RangeError("checkpointAfterBytes must be a non-negative integer");
    }
  }
  return options;
}

export const engineInternals = Symbol.for("libfx.engineInternals");
export const journalMarksWanted = Symbol.for("libfx.journalMarks");
export const persistenceImages = Symbol.for("libfx.persistenceImages");
const imageWindowLimits = Symbol.for("libfx.imageWindow");
export const coreAnswered = Symbol.for("libfx.coreAnswered");

export class FxFencedError extends Error {
  constructor(message) {
    super(message);
    this.name = "FxFencedError";
    this.code = "FX_FENCED";
  }
}

export class FxJournalVersionError extends Error {
  constructor(message) {
    super(message);
    this.name = "FxJournalVersionError";
    this.code = "FX_JOURNAL_VERSION";
  }
}

function journalLoadError(message, code, cause) {
  const error = new Error(message, cause === undefined ? undefined : { cause });
  error.code = code;
  return error;
}

const journalOpenErrorCodes = new Map([
  ["Invalid libfx journal", "FX_JOURNAL_INVALID"],
  ["libfx journal events are out of order", "FX_JOURNAL_INVALID"],
  ["libfx journal is too large", "FX_JOURNAL_TOO_LARGE"],
  ["libfx journal holds more than 1024 turns", "FX_JOURNAL_TOO_LARGE"],
  ["libfx journal images are too large", "FX_JOURNAL_TOO_LARGE"],
  ["Invalid libfx journal images", "FX_JOURNAL_INVALID"],
  ["libfx image does not match its name", "FX_JOURNAL_IMAGE_MISSING"],
]);

async function imageName(bytes) {
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest("SHA-256", bytes));
  let name = "";
  for (const byte of digest) name += byte.toString(16).padStart(2, "0");
  return name;
}

function imageMissingError(name, cause) {
  const error = journalLoadError(`libfx journal names an image the store does not hold: ${name}`, "FX_JOURNAL_IMAGE_MISSING", cause);
  error.image = name;
  return error;
}

export function createMemoryPersistence() {
  const records = [];
  let checkpoint = null;
  const head = () => records.at(-1)?.cursor ?? null;
  return {
    records,
    get checkpoint() {
      return checkpoint;
    },
    async load() {
      const after = checkpoint ? records.findIndex((record) => record.cursor === checkpoint.through) + 1 : 0;
      return {
        ...(checkpoint ? { checkpoint: { data: checkpoint.data.slice(), through: checkpoint.through } } : {}),
        journal: records.slice(after).map(({ cursor, data }) => ({ cursor, data: data.slice() })),
      };
    },
    async append({ expected, idempotencyKey, data }) {
      const stored = records.find((record) => record.idempotencyKey === idempotencyKey);
      if (stored) return { cursor: stored.cursor };
      if (expected !== head()) {
        throw new FxFencedError(`another agent appended to this session: expected ${expected}, head ${head()}`);
      }
      const cursor = String(records.length + 1);
      records.push({ cursor, idempotencyKey, data: data.slice() });
      return { cursor };
    },
    async saveCheckpoint({ through, data }) {
      checkpoint = { through, data: data.slice() };
    },
  };
}

const resumeTurn = Symbol("libfx.resume");
const followUpInput = Symbol("libfx.followUp");
const rerunCallIds = Symbol("libfx.rerun");
export const resumeOutputShown = Symbol.for("libfx.resumeOutputShown");
export const resumeAfterCutoff = Symbol.for("libfx.resumeAfterCutoff");

function journalAppendError(cause) {
  const error = new Error("libfx journal append failed", { cause });
  error.code = "FX_JOURNAL_APPEND_FAILED";
  return error;
}

function withoutSupersededProgress(events) {
  const kept = new Array(events.length);
  let superseded = false;
  let answered = false;
  for (let index = events.length - 1; index >= 0; index -= 1) {
    const event = events[index];
    const type = event?.type;
    const dropped = event?.data != null && ((type === "turn_progress" && superseded) || (type === "tool_result" && answered));
    kept[index] = dropped ? { ...event, data: null } : event;
    if (type === "turn_committed" || type === "turn_progress_cleared") {
      superseded = true;
      answered = true;
    } else if (type === "turn_progress") {
      answered = true;
      if (event.base === undefined) superseded = true;
    }
  }
  return kept;
}

function validSessionId(id) {
  return typeof id === "string" && /^[A-Za-z0-9._-]{1,255}$/.test(id) &&
    id !== "." && id !== ".." && id.toLowerCase() !== "v2";
}
const sessionIdRule = "1 to 255 letters, digits, '.', '_' or '-'";

const journalRecordFormat = "libfx-journal-v1";
const defaultCheckpointAfterBytes = 1024 * 1024;
const turnIdRule = "1 to 128 letters, digits, '.', '_' or '-'";

function validTurnId(id) {
  return typeof id === "string" && /^[A-Za-z0-9._-]{1,128}$/.test(id);
}

function checkOnAmbiguous(onAmbiguous) {
  if (onAmbiguous !== undefined && typeof onAmbiguous !== "function") throw new TypeError("onAmbiguous must be a function");
}

function parsedToolInput(text) {
  try { return JSON.parse(text); } catch { return text; }
}

function validCursor(cursor) {
  return typeof cursor === "string" && cursor.length > 0 && cursor.length <= 1024;
}

function encodeJournalRecord(events) {
  return encoder.encode(JSON.stringify({ format: journalRecordFormat, events }));
}

function persistenceBytes(value, what) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  throw new TypeError(`${what} must be bytes`);
}

function decodeJournalRecord(data) {
  let value;
  try { value = JSON.parse(decoder.decode(persistenceBytes(data, "a journal record's data"))); } catch (error) {
    if (error instanceof TypeError && /must be bytes/.test(error.message)) throw error;
    throw journalLoadError("Invalid libfx journal", "FX_JOURNAL_INVALID", error);
  }
  if (value?.format !== journalRecordFormat || !Array.isArray(value.events)) {
    if (typeof value?.format === "string" && value.format.startsWith("libfx-journal-v")) {
      throw new FxJournalVersionError("libfx journal was written by a newer fx");
    }
    throw journalLoadError("Invalid libfx journal", "FX_JOURNAL_INVALID");
  }
  return value.events;
}

function checkpointSeq(bytes) {
  if (bytes.byteLength < 13 || decoder.decode(bytes.subarray(0, 4)) !== "FXSN") {
    throw journalLoadError("Invalid libfx journal", "FX_JOURNAL_INVALID");
  }
  return Number(new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getBigUint64(5, true));
}

async function loadPersistence(persistence) {
  const loaded = await persistence.load();
  if (!loaded || typeof loaded !== "object") {
    throw new TypeError("persistence.load() must resolve to { checkpoint?, journal? }");
  }
  let checkpoint = null;
  let covered = 0;
  let head = null;
  if (loaded.checkpoint != null) {
    const { data, through } = loaded.checkpoint;
    if (!validCursor(through)) throw new TypeError("persistence.load() checkpoint.through must be a cursor string");
    checkpoint = persistenceBytes(data, "checkpoint.data").slice();
    if (checkpoint.byteLength > maxCheckpointBytes) throw journalLoadError("libfx journal is too large", "FX_JOURNAL_TOO_LARGE");
    covered = checkpointSeq(checkpoint);
    head = through;
  }
  const records = loaded.journal ?? [];
  if (typeof records[Symbol.iterator] !== "function" && typeof records[Symbol.asyncIterator] !== "function") {
    throw new TypeError("persistence.load() journal must be an iterable of { cursor, data }");
  }
  const events = [];
  let bytes = 0;
  for await (const record of records) {
    if (!record || !validCursor(record.cursor)) throw new TypeError("each journal record needs a cursor string");
    const data = persistenceBytes(record.data, "a journal record's data");
    bytes += data.byteLength;
    for (const event of decodeJournalRecord(data)) if (!(Number.isSafeInteger(event?.seq) && event.seq <= covered)) events.push(event);
    head = record.cursor;
  }
  if (loaded.head !== undefined) {
    if (loaded.head !== null && !validCursor(loaded.head)) throw new TypeError("persistence.load() head must be a cursor string or null");
    head = loaded.head;
  }
  return { checkpoint, events, head, tailBytes: bytes, lastSeq: events.at(-1)?.seq ?? covered };
}

const waitedForEvents = new Set(["input_accepted", "input_withdrawn", "turn_committed", "turn_progress_cleared", "turn_yielded"]);

function journalMarks(events) {
  const marks = [];
  for (const event of events) {
    if (event?.type === "turn_progress") {
      if (typeof event.turnId === "string") marks.push({ start: event.turnId });
      for (const id of Array.isArray(event.inputs) ? event.inputs : []) if (typeof id === "string") marks.push({ placed: id });
      const steps = Number.isSafeInteger(event.steps) ? event.steps : event.data?.execution?.tool_steps?.length;
      if (Number.isSafeInteger(steps)) marks.push({ step: `${steps}:${String(event.data?.tool_state ?? "none")}` });
    } else if (event?.type === "turn_committed" || event?.type === "turn_progress_cleared") marks.push({ end: true });
    else if (event?.type === "turn_yielded") marks.push({ yield: true });
    else if (event?.type === "input_accepted" && typeof event.data?.id === "string") marks.push({ accepted: event.data.id });
    else if (event?.type === "input_withdrawn" && typeof event.data?.id === "string") marks.push({ withdrawn: event.data.id });
  }
  return marks;
}

function agentEnvironment(options) {
  return {
    ...(options.apiKey === undefined ? {} : { AI_GATEWAY_API_KEY: options.apiKey }),
    ...(options.providerName === undefined ? {} : { FX_PROVIDER: options.providerName }),
    ...(options.customProvider === undefined ? {} : { FX_CONFIGURED_PROVIDERS: options.customProvider.json }),
    ...(options.model === undefined ? {} : { FX_MODEL: options.model }),
    ...(options.effort === undefined ? {} : { FX_EFFORT: options.effort }),
    ...(options.fast === undefined ? {} : { FX_FAST: options.fast ? "true" : "false" }),
    ...(options.ultrafast === undefined ? {} : { FX_ULTRAFAST: options.ultrafast ? "true" : "false" }),
    ...(options.gatewayChatUrl === undefined ? {} : { FX_GATEWAY_CHAT_URL: options.gatewayChatUrl }),
  };
}

function agentRpcError(response) {
  const error = new Error(response.message);
  error[coreAnswered] = true;
  const data = response.data;
  if (data && ["LIBFX_MODEL_UNSUPPORTED_EFFORT", "LIBFX_MODEL_UNSUPPORTED_FAST", "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST"].includes(data.code) &&
    typeof data.model === "string" &&
    data.capability === (data.code === "LIBFX_MODEL_UNSUPPORTED_FAST" ? "fast" : data.code === "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST" ? "ultrafast" : "effort")) {
    error.code = data.code;
    error.model = data.model;
    error.capability = data.capability;
  } else if (data?.code === "crash_loop") {
    error.code = data.code;
  }
  return error;
}

async function cancelResponseBody(response) {
  try {
    await response.body?.cancel();
  } catch {}
}

async function readBoundedResponseText(response, limit) {
  const declared = Number(response.headers.get("content-length"));
  if (Number.isFinite(declared) && declared > limit) {
    await cancelResponseBody(response);
    throw new RangeError(`model catalog exceeds the ${limit} byte libfx limit`);
  }
  if (!response.body) {
    const bytes = new Uint8Array(await response.arrayBuffer());
    if (bytes.length > limit) throw new RangeError(`model catalog exceeds the ${limit} byte libfx limit`);
    return strictDecoder.decode(bytes);
  }

  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (!value?.length) continue;
    total += value.length;
    if (total > limit) {
      try {
        await reader.cancel();
      } catch {}
      throw new RangeError(`model catalog exceeds the ${limit} byte libfx limit`);
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.length;
  }
  return strictDecoder.decode(bytes);
}

export async function listModels(options = {}) {
  if (!options || typeof options !== "object" || Array.isArray(options)) {
    throw new TypeError("listModels() options must be an object");
  }
  const apiKey = boundedString(options.apiKey, "apiKey", maxApiKeyBytes, true);
  const fetchModels = options.fetch ?? globalThis.fetch?.bind(globalThis);
  if (typeof fetchModels !== "function") throw new TypeError("fetch is unavailable");
  const response = await fetchModels("https://ai-gateway.vercel.sh/coding-agent/v1/models", {
    method: "GET",
    headers: { authorization: `Bearer ${apiKey}` },
  });
  if (!response.ok) {
    await cancelResponseBody(response);
    throw new Error(`model catalog request failed with HTTP ${response.status}`);
  }

  let catalog;
  try {
    catalog = JSON.parse(await readBoundedResponseText(response, maxModelCatalogBytes));
  } catch (error) {
    if (error instanceof RangeError) throw error;
    throw new TypeError("model catalog response is malformed");
  }
  if (!catalog || typeof catalog !== "object" || !Array.isArray(catalog.data)) {
    throw new TypeError("model catalog response is malformed");
  }
  if (catalog.data.length > maxModelCatalogEntries) {
    throw new RangeError(`model catalog exceeds the ${maxModelCatalogEntries} entry libfx limit`);
  }

  const ids = new Set();
  for (const entry of catalog.data) {
    if (!entry || typeof entry !== "object") continue;
    if (typeof entry.type === "string" && entry.type.toLowerCase() !== "language") continue;
    if (typeof entry.id !== "string" || entry.id.length === 0) continue;
    if (encoder.encode(entry.id).length > maxModelBytes) continue;
    ids.add(entry.id);
  }
  return [...ids].sort();
}

function utf8Prefix(value, limit) {
  if (value.length <= limit) return value;
  let end = limit;
  while (end > 0 && (value[end] & 0xc0) === 0x80) end -= 1;
  return value.subarray(0, end);
}

export const fxSdkApiVersion = 2;

export function supportsJspi() {
  return typeof WebAssembly.Suspending === "function" &&
    typeof WebAssembly.promising === "function";
}

function blobByteLength(value) {
  if (typeof Blob === "undefined" || value == null) return null;
  try {
    return Object.getOwnPropertyDescriptor(Blob.prototype, "size").get.call(value);
  } catch {
    return null;
  }
}

function normalizeImageSourceRef(value, name) {
  boundedString(value, `${name} sourceRef`, 512, false);
  if (value !== undefined && /[\x00-\x1f\x7f\uD800-\uDFFF]/u.test(value)) {
    throw new TypeError(`${name} sourceRef must be valid UTF-8 without ASCII controls`);
  }
  return value;
}

function omitReferencedImageData(blocks) {
  return blocks.map((block) => block.type !== "image" || block.sourceRef === undefined ? block : {
    type: "image",
    mimeType: block.mimeType,
    sourceRef: block.sourceRef,
  });
}

function promptImageDataBytes(prompt) {
  return prompt.reduce((total, block) => {
    if (block.type !== "image") return total;
    if (typeof block.data === "string") return total + block.data.length;
    const byteLength = block.bytes?.byteLength ?? block.byteLength ?? blobByteLength(block.data) ?? 0;
    return total + Math.ceil(byteLength / 3) * 4;
  }, 0);
}

function byteView(value) {
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  return null;
}

const base64Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

function canonicalBase64ByteLength(value) {
  if (value.length === 0 || value.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(value)) return -1;
  const groups = value.length / 4;
  if (value.endsWith("==")) {
    return (base64Alphabet.indexOf(value[value.length - 3]) & 0x0f) === 0 ? groups * 3 - 2 : -1;
  }
  if (value.endsWith("=")) {
    return (base64Alphabet.indexOf(value[value.length - 2]) & 0x03) === 0 ? groups * 3 - 1 : -1;
  }
  return groups * 3;
}

function requireImageMimeType(mimeType, index) {
  if (typeof mimeType !== "string" || mimeType.length === 0 || mimeType.length > 128) {
    throw new TypeError(`image prompt block ${index} requires a mimeType`);
  }
}

function checkImageByteLength(byteLength, index) {
  if (byteLength > maxPromptImageBytes) {
    throw new RangeError(`image prompt block ${index} exceeds the ${maxPromptImageBytes} byte per-image libfx limit`);
  }
}

function checkPromptImagesByteLength(byteLength) {
  if (byteLength > maxPromptImagesBytes) {
    throw new RangeError(`prompt images exceed the ${maxPromptImagesBytes} byte libfx limit`);
  }
}

function normalizePromptImage(block, index) {
  const sourceRef = normalizeImageSourceRef(block.sourceRef, `image prompt block ${index}`);
  const reference = sourceRef === undefined ? {} : { sourceRef };
  if (block.data === undefined && sourceRef !== undefined) {
    requireImageMimeType(block.mimeType, index);
    return { type: "image", mimeType: block.mimeType, ...reference };
  }
  const size = blobByteLength(block.data);
  if (size !== null) {
    const mimeType = block.data.type;
    if (block.mimeType !== undefined && block.mimeType !== mimeType) {
      throw new TypeError(`image prompt block ${index} mimeType disagrees with Blob.type`);
    }
    requireImageMimeType(mimeType, index);
    if (!Number.isSafeInteger(size) || size <= 0) {
      throw new TypeError(`image prompt block ${index} requires a non-empty Blob with a valid size`);
    }
    return { type: "image", source: "blob", data: block.data, mimeType, byteLength: size, ...reference };
  }
  if (typeof block.data === "string" && block.data.length > 0) {
    requireImageMimeType(block.mimeType, index);
    const byteLength = canonicalBase64ByteLength(block.data);
    if (byteLength <= 0) throw new TypeError(`image prompt block ${index} requires canonical base64 data`);
    return { type: "image", source: "base64", data: block.data, mimeType: block.mimeType, byteLength, ...reference };
  }
  const bytes = typeof block.data === "string" ? null : byteView(block.data);
  if (!bytes || bytes.byteLength === 0) {
    throw new TypeError(`image prompt block ${index} requires base64 data, bytes, or a Blob`);
  }
  requireImageMimeType(block.mimeType, index);
  return { type: "image", source: "bytes", data: bytes, mimeType: block.mimeType, byteLength: bytes.byteLength, ...reference };
}

function normalizePromptInput(input, { deferImageLimits = false } = {}) {
  if (typeof input === "string") return [{ type: "text", text: input }];
  if (!Array.isArray(input)) throw new TypeError("prompt input must be a string or an array of prompt blocks");
  let imageCount = 0;
  let imageBytes = 0;
  let prompt = input.map((block, index) => {
    if (!block || typeof block !== "object") throw new TypeError(`prompt block ${index} must be an object`);
    if (block.type === "image") {
      const image = normalizePromptImage(block, index);
      imageCount += 1;
      if (imageCount > maxPromptImages) {
        throw new RangeError(`prompt cannot contain more than ${maxPromptImages} images`);
      }
      if (!deferImageLimits) {
        if (image.byteLength > maxPromptImageBytes && image.sourceRef !== undefined) {
          return omitReferencedImageData([image])[0];
        }
        checkImageByteLength(image.byteLength ?? 0, index);
        imageBytes += image.byteLength ?? 0;
      }
      return image;
    }
    if (block.type === "text") {
      if (typeof block.text !== "string") throw new TypeError(`text prompt block ${index} requires text`);
      return { type: "text", text: block.text };
    }
    if (block.type === "resource") {
      const resource = block.resource || block;
      if (typeof resource.uri !== "string") throw new TypeError(`resource prompt block ${index} requires uri`);
      if (resource.text !== undefined && typeof resource.text !== "string") throw new TypeError(`resource prompt block ${index} text must be a string`);
      return { type: "resource", resource: { uri: resource.uri, ...(resource.text === undefined ? {} : { text: resource.text }) } };
    }
    throw new TypeError(`unsupported prompt block type: ${String(block.type)}`);
  });
  if (!deferImageLimits) {
    if (imageBytes > maxPromptImagesBytes) {
      prompt = omitReferencedImageData(prompt);
      imageBytes = prompt.reduce((total, block) => total + (block.type === "image" ? block.byteLength ?? 0 : 0), 0);
    }
    checkPromptImagesByteLength(imageBytes);
    if (promptFrameSize(prompt) > maxPromptFrameBytes) prompt = omitReferencedImageData(prompt);
  }
  return prompt;
}

const imageSignatures = [
  ["image/png", 0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]],
  ["image/jpeg", 0, [0xff, 0xd8, 0xff]],
  ["image/gif", 0, [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]],
  ["image/gif", 0, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]],
  ["image/webp", 0, [0x52, 0x49, 0x46, 0x46]],
];
const imageTypes = new Set(imageSignatures.map(([type]) => type));
const webpMarker = [0x57, 0x45, 0x42, 0x50];

function imageTypeOf(bytes) {
  const startsWith = (offset, signature) => bytes.length >= offset + signature.length && signature.every((byte, index) => bytes[offset + index] === byte);
  for (const [type, offset, signature] of imageSignatures) {
    if (!startsWith(offset, signature)) continue;
    if (type === "image/webp" && !startsWith(8, webpMarker)) continue;
    return type;
  }
  return null;
}

function checkImageBytesType(bytes, mimeType, index) {
  const type = imageTypeOf(bytes);
  if (type === null) throw new TypeError(`image prompt block ${index} is not a PNG, JPEG, GIF or WebP image`);
  if (type !== mimeType) throw new TypeError(`image prompt block ${index} holds ${type} data, not ${mimeType}`);
}

export function checkPromptInput(input, { resizeImage } = {}) {
  const resized = resizeImage !== undefined;
  const normalized = normalizePromptInput(input, { deferImageLimits: resized });
  if (!normalized.some((block) => block.type === "image" || (block.type === "text" && block.text.length > 0))) {
    throw new TypeError("prompt is empty");
  }
  checkPromptFrameSize(normalized, !resized);
  normalized.forEach((block, index) => {
    if (block.type !== "image" || (resized && block.data !== undefined)) return;
    if (!imageTypes.has(block.mimeType)) throw new TypeError(`image prompt block ${index} mimeType must be image/png, image/jpeg, image/gif or image/webp`);
    if (block.source === "bytes") checkImageBytesType(block.data, block.mimeType, index);
    else if (block.source === "base64") checkImageBytesType(base64ToBytes(block.data.slice(0, 16)), block.mimeType, index);
  });
  return normalized;
}

function promptFrameSize(prompt, countImages = true) {
  const encodedImageBytes = countImages ? promptImageDataBytes(prompt) : 0;
  const projected = prompt.map((block) => block.type !== "image" ? block : {
    type: "image",
    mimeType: block.mimeType,
    ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
    ...(block.data === undefined && block.bytes === undefined ? {} : { _meta: { fx: { attachment: 0xffffffff } } }),
  });
  return encoder.encode(JSON.stringify({ sessionId: "", prompt: projected })).length +
    encodedImageBytes + promptFrameEnvelopeBytes;
}

function checkPromptFrameSize(prompt, countImages) {
  if (promptFrameSize(prompt, countImages) > maxPromptFrameBytes) {
    throw new RangeError(`prompt exceeds the ${maxPromptFrameBytes} byte libfx frame limit`);
  }
}

function preparePromptImages(blocks) {
  return blocks.map((block) => block.type !== "image" || block.data === undefined ? block : {
    type: "image",
    mimeType: block.mimeType,
    bytes: block.source === "base64" ? base64ToBytes(block.data) : block.data,
    ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
  });
}

function resizedPromptImage(value, index) {
  const bytes = byteView(value?.bytes);
  if (!bytes || bytes.byteLength === 0 || typeof value.mimeType !== "string" ||
    value.mimeType.length === 0 || value.mimeType.length > 128) {
    throw new TypeError(`resizeImage must return non-empty bytes and a mimeType for image prompt block ${index}`);
  }
  return { bytes: bytes.slice(), mimeType: value.mimeType };
}

async function materializePromptImages(blocks, isCancelled, resizeImage) {
  let prepared = [];
  let imageBytes = 0;
  for (let index = 0; index < blocks.length; index++) {
    if (isCancelled()) return null;
    const block = blocks[index];
    if (block.type !== "image" || block.data === undefined) {
      prepared.push(block);
      continue;
    }
    let image = block.source === "blob"
      ? { mimeType: block.mimeType, bytes: new Uint8Array(await block.data.arrayBuffer()) }
      : preparePromptImages([block])[0];
    if (isCancelled()) return null;
    if (resizeImage) {
      image = resizedPromptImage(await resizeImage({ bytes: image.bytes, mimeType: image.mimeType }), index);
      if (isCancelled()) return null;
    }
    image = {
      type: "image",
      mimeType: image.mimeType,
      bytes: image.bytes,
      ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
    };
    if (image.bytes.byteLength > maxPromptImageBytes && image.sourceRef !== undefined) {
      image = omitReferencedImageData([image])[0];
    }
    checkImageByteLength(image.bytes?.byteLength ?? 0, index);
    imageBytes += image.bytes?.byteLength ?? 0;
    prepared.push(image);
    if (imageBytes > maxPromptImagesBytes) {
      prepared = omitReferencedImageData(prepared);
      blocks = omitReferencedImageData(blocks);
      imageBytes = prepared.reduce((total, entry) => total + (entry.bytes?.byteLength ?? 0), 0);
    }
    checkPromptImagesByteLength(imageBytes);
  }
  if (promptFrameSize(prepared) > maxPromptFrameBytes) prepared = omitReferencedImageData(prepared);
  checkPromptFrameSize(prepared, true);
  prepared.forEach((image, index) => {
    if (image.type === "image" && image.bytes !== undefined) checkImageBytesType(image.bytes, image.mimeType, index);
  });
  return prepared;
}

function normalizeSteeringInput(input) {
  const blocks = normalizePromptInput(input);
  if (blocks.some((block) => block.type !== "text")) {
    throw new TypeError("steering accepts only text blocks");
  }
  const text = blocks.map((block) => block.text).join("\n");
  if (text.length === 0) throw new TypeError("steering text cannot be empty");
  if (encoder.encode(text).length > maxSteeringMessageBytes) {
    throw new RangeError(`steering text exceeds the ${maxSteeringMessageBytes} byte libfx limit`);
  }
  return text;
}

function toolSchemaHash(descriptors) {
  const shape = JSON.stringify([...descriptors].sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)));
  let hash = 0x811c9dc5;
  for (const byte of new TextEncoder().encode(shape)) hash = Math.imul(hash ^ byte, 0x01000193) >>> 0;
  return hash.toString(16).padStart(8, "0");
}

function normalizeHostTools(value) {
  if (value === undefined) return { descriptors: [], executors: new Map() };
  let entries;
  if (Array.isArray(value)) {
    entries = value;
  } else if (value && typeof value === "object") {
    entries = Object.entries(value).map(([key, tool]) => {
      if (!tool || typeof tool !== "object") throw new TypeError(`tool ${key} must be an object`);
      if (tool.name !== undefined && tool.name !== key) throw new TypeError(`tool ${key} has a different name: ${tool.name}`);
      return { ...tool, name: key };
    });
  } else {
    throw new TypeError("tools must be an array or an object");
  }
  const descriptors = [];
  const executors = new Map();
  const names = new Set();
  for (const [index, tool] of entries.entries()) {
    if (!tool || typeof tool !== "object") throw new TypeError(`tool ${index} must be an object`);
    const { name, description, inputSchema, execute, providerExecuted, writes, idempotent } = tool;
    if (typeof name !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(name)) {
      throw new TypeError(`tool ${index} has an invalid name`);
    }
    if (names.has(name)) throw new TypeError(`duplicate tool name: ${name}`);
    names.add(name);
    if (providerExecuted !== undefined && typeof providerExecuted !== "boolean") {
      throw new TypeError(`tool ${name} providerExecuted must be a boolean`);
    }
    if (providerExecuted === true) {
      if (execute !== undefined) throw new TypeError(`provider-executed tool ${name} must not define execute()`);
      descriptors.push({ name, providerExecuted: true });
      continue;
    }
    if (typeof description !== "string") throw new TypeError(`tool ${name} requires a description`);
    if (typeof execute !== "function") throw new TypeError(`tool ${name} requires execute()`);
    if (writes !== undefined && typeof writes !== "boolean") throw new TypeError(`tool ${name} writes must be a boolean`);
    if (idempotent !== undefined && typeof idempotent !== "boolean") throw new TypeError(`tool ${name} idempotent must be a boolean`);
    if (!inputSchema || typeof inputSchema !== "object" || Array.isArray(inputSchema)) {
      throw new TypeError(`tool ${name} requires an object inputSchema`);
    }
    let schema;
    try { schema = JSON.parse(JSON.stringify(inputSchema)); } catch {
      throw new TypeError(`tool ${name} inputSchema must be JSON-serializable`);
    }
    descriptors.push({
      name,
      description,
      inputSchema: schema,
      ...(writes === undefined ? {} : { writes }),
      ...(idempotent === true ? { idempotent: true } : {}),
    });
    executors.set(name, execute);
  }
  return { descriptors, executors };
}

function modelCatalogBody(value) {
  const entries = Array.isArray(value) ? value : value?.data;
  if (!Array.isArray(entries)) throw new TypeError("modelCatalog must be an array of catalog entries or { data: [...] }");
  if (entries.length > maxModelCatalogEntries) {
    throw new RangeError(`modelCatalog exceeds the ${maxModelCatalogEntries} entry libfx limit`);
  }
  for (const entry of entries) {
    if (!entry || typeof entry !== "object" || typeof entry.id !== "string" || entry.id === "") {
      throw new TypeError("each modelCatalog entry needs a string id");
    }
  }
  let body;
  try { body = JSON.stringify({ object: "list", data: entries }); } catch {
    throw new TypeError("modelCatalog must be JSON-serializable");
  }
  if (encoder.encode(body).length > maxModelCatalogBytes) {
    throw new RangeError(`modelCatalog exceeds the ${maxModelCatalogBytes} byte libfx limit`);
  }
  return body;
}

export function normalizeInstructions(value) {
  let instructions;
  if (value === undefined) instructions = "";
  else if (typeof value === "string") instructions = value;
  if (Array.isArray(value) && value.every((entry) => typeof entry === "string")) {
    instructions = value.filter(Boolean).join("\n\n");
  }
  if (instructions === undefined) {
    throw new TypeError("instructions must be a string or an array of strings");
  }
  if (encoder.encode(instructions).length > maxInstructionsBytes) {
    throw new RangeError(`instructions exceed the ${maxInstructionsBytes} byte libfx limit`);
  }
  return instructions;
}

function hostToolContent(value, stored = null) {
  if (value?.type === "libfx.tool-result") {
    if (typeof value.text !== "string" || !Array.isArray(value.images) || value.images.length > 8) {
      throw new TypeError("invalid typed tool result");
    }
    let images = value.images.map((image) => {
      if (image?.type !== "image") throw new TypeError("invalid tool image");
      const sourceRef = normalizeImageSourceRef(image.sourceRef, "tool image");
      const referenceOnly = image.data === undefined && sourceRef !== undefined;
      if ((!referenceOnly && typeof image.data !== "string") || typeof image.mimeType !== "string" || image.mimeType.length === 0 || image.mimeType.length > 128 || (image.data?.length > maxPromptImageDataBytes && sourceRef === undefined)) {
        throw new TypeError("invalid tool image");
      }
      const data = !referenceOnly && image.data.length <= maxPromptImageDataBytes ? image.data : undefined;
      return {
        type: "image",
        ...(data === undefined ? {} : { data }),
        mimeType: image.mimeType,
        ...(sourceRef === undefined ? {} : { sourceRef }),
        ...(data !== undefined && stored?.has(data) ? { stored: stored.get(data) } : {}),
      };
    });
    if (promptImageDataBytes(images) > maxPromptImagesDataBytes) images = omitReferencedImageData(images);
    if (promptImageDataBytes(images) > maxPromptImagesDataBytes) throw new RangeError("tool images exceed the result limit");
    let content = JSON.stringify({ text: value.text, images });
    if (encoder.encode(content).length > maxPromptImagesDataBytes) {
      images = omitReferencedImageData(images);
      content = JSON.stringify({ text: value.text, images });
    }
    if (encoder.encode(content).length > maxPromptImagesDataBytes) throw new RangeError("typed tool result exceeds the result limit");
    return { content, rich: true, isError: value.isError === true, images };
  }
  if (typeof value === "string") return { content: value, rich: false };
  if (value === undefined) return { content: "null", rich: false };
  const encoded = JSON.stringify(value);
  return { content: encoded === undefined ? "null" : encoded, rich: false };
}

function checkpointBytes(value) {
  if (value === undefined) return null;
  if (value instanceof Uint8Array) return value.slice();
  if (value instanceof ArrayBuffer) return new Uint8Array(value.slice(0));
  if (ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength));
  }
  throw new TypeError("checkpoint must be an ArrayBuffer or typed array");
}

function base64ToBytes(value) {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

export async function createFxEngine(options = {}, defaultRuntimeFactory = undefined) {
  options = normalizeAgentOptions(options);
  const runtimeFactory = options.runtimeFactory || defaultRuntimeFactory;
  if (typeof runtimeFactory !== "function") throw new TypeError("createFxEngine() needs a runtimeFactory");
  const hostTools = normalizeHostTools(options.tools);
  const instructions = normalizeInstructions(options.instructions);
  const checkpointMeta = {
    libfxVersion: String(fxSdkApiVersion),
    toolSchemaHash: toolSchemaHash(hostTools.descriptors),
    model: options.model ?? "",
  };
  const initialCheckpoint = checkpointBytes(options.checkpoint);
  if (initialCheckpoint && initialCheckpoint.byteLength > maxCheckpointBytes) {
    throw new Error("libfx checkpoint is too large");
  }
  const pending = new Map();
  let nextId = 1;
  let sessionId = null;
  const hookScopes = new Map();
  const hookError = (error) => {
    try { Promise.resolve(options.hooks?.onError?.(error)).catch(() => {}); } catch {}
  };
  const hook = (event) => {
    if (!options.hooks) return;
    if (options.hooks.parent) event = {
      ...event, rootSessionId: options.hooks.parent.rootSessionId,
      ...(event.sessionId === sessionId && event.parentSessionId == null ? {
        parentSessionId: options.hooks.parent.sessionId, parentTurnId: options.hooks.parent.turnId, parentCallId: options.hooks.parent.callId,
      } : {}),
    };
    if (event.type === "tool.start") {
      const { data, type, ...scope } = event;
      hookScopes.set(`${event.sessionId}:${data.call.callId}`, scope);
    } else if (event.type === "tool.end") hookScopes.delete(`${event.sessionId}:${event.data.call.callId}`);
    else if (event.type === "turn.end") {
      for (const [key, scope] of hookScopes) if (scope.executionId === event.executionId) hookScopes.delete(key);
    } else if (event.type === "journal.error" && event.data.fenced) hookScopes.clear();
    try { Promise.resolve(options.hooks.onEvent(event)).catch(hookError); } catch (error) { hookError(error); }
  };
  const journalHook = (type, data) => hook({
    version: 1, type, sessionId, rootSessionId: sessionId, parentSessionId: null, sourceSessionId: null, workId: null, turnId: null, executionId: null, stepIndex: 0,
    timestamp: Date.now(), contentCaptured: false, contentTruncated: false, data,
  });
  let activeTurn = null;
  let closing = false;
  let coreExitError = null;
  const isCurrentTurn = (turn) => turn && activeTurn === turn && !turn.cancelled && !closing;
  const persistence = options.persistence ?? null;
  const imageStorage = persistence?.[persistenceImages] ?? null;
  const imageStore = imageStorage !== null;
  const wantsMarks = persistence?.marks === true || persistence?.[journalMarksWanted] === true;
  const checkpointAfterBytes = options.checkpointAfterBytes ?? defaultCheckpointAfterBytes;
  let journalHead = null;
  let appendedSeq = 0;
  let bytesSinceCheckpoint = 0;
  let appendTail = Promise.resolve();
  const writerId = crypto.randomUUID();
  const journal = persistence && {
    append(events, barrier) {
      const data = encodeJournalRecord(events);
      const lastSeq = events.at(-1)?.seq;
      const marks = wantsMarks ? { marks: journalMarks(events) } : {};
      const appended = appendTail.then(async () => {
        const result = await persistence.append({ expected: journalHead, idempotencyKey: `${writerId}:${events[0]?.seq}`, data, barrier, ...marks });
        if (!validCursor(result?.cursor)) throw new TypeError("persistence.append() must resolve to { cursor }");
        journalHead = result.cursor;
        if (Number.isSafeInteger(lastSeq)) appendedSeq = lastSeq;
        bytesSinceCheckpoint += data.byteLength;
        journalHook("journal.commit", { cursor: result.cursor, firstSeq: Number.isSafeInteger(events[0]?.seq) ? events[0].seq : null, lastSeq: Number.isSafeInteger(lastSeq) ? lastSeq : null, eventCount: events.length });
      });
      appendTail = appended;
      return appended;
    },
  };
  let resumable = false;
  let openTurnId = null;
  let lastTurnId = null;
  let ambiguousCalls = [];
  const settleAmbiguous = (onAmbiguous) => {
    const calls = ambiguousCalls;
    ambiguousCalls = [];
    const rerun = onAmbiguous === undefined
      ? []
      : calls.filter((call) => onAmbiguous({ executionId: call.id, name: call.name, input: parsedToolInput(call.arguments) }) === "rerun").map((call) => call.id);
    return { rerun, answered: calls.filter((call) => !rerun.includes(call.id)) };
  };
  const resumeOpenTurn = (promptOptions) => {
    const { rerun, answered } = settleAmbiguous(promptOptions.onAmbiguous);
    return normalizeTurn(startTurn(null, { ...promptOptions, [resumeTurn]: true, [rerunCallIds]: rerun }), answered);
  };
  const followUps = [];
  const runNextFollowUp = (resuming = false) => {
    if (activeTurn || closing || journalFailure) return;
    const index = followUps.findIndex((entry) => (entry.held === true) === resuming);
    if (index < 0) return;
    const [next] = followUps.splice(index, 1);
    let turn;
    try {
      turn = normalizeTurn(startTurn(next.text, { turnId: next.id, [followUpInput]: { id: next.id, accepted: next.accepted } }));
    } catch (error) {
      next.rejectTurn?.(error);
      return;
    }
    next.resolveTurn?.(turn);
  };
  let journalQueue = [];
  let journalFlushScheduled = false;
  const journalPending = new Set();
  let journalInFlight = null;
  let journalBarrier = false;
  let journalFailure = null;
  let handedOff = false;
  const handedOffError = () => new Error("this agent handed its session off; open it again to continue");
  const durableInputs = new Set();
  const inputWaiters = new Map();
  const waitForInput = (key) => {
    if (durableInputs.delete(key)) return Promise.resolve();
    if (journalFailure) return Promise.reject(journalFailure);
    return new Promise((resolve, reject) => {
      const waiters = inputWaiters.get(key) ?? [];
      waiters.push({ resolve, reject });
      inputWaiters.set(key, waiters);
    });
  };
  const settleInputs = (batch) => {
    for (const event of batch) {
      if (event.type !== "input_accepted" && event.type !== "input_withdrawn") continue;
      const key = `${event.type === "input_accepted" ? "accepted" : "withdrawn"}:${event.data?.id}`;
      durableInputs.add(key);
      for (const waiter of inputWaiters.get(key) ?? []) waiter.resolve();
      inputWaiters.delete(key);
    }
  };
  const rejectInputWaiters = (keys, error) => {
    for (const key of keys) {
      for (const waiter of inputWaiters.get(key) ?? []) waiter.reject(error);
      inputWaiters.delete(key);
    }
  };
  let journalFailureReported = false;
  const reportJournalFailure = () => {
    journalFailureReported = true;
    return journalFailure;
  };
  const queueJournalEvents = (events, barrier = false) => {
    if (journalFailure || !Array.isArray(events) || events.length === 0) return;
    if (handedOff) {
      const dropped = events
        .filter((event) => event?.type === "input_accepted" || event?.type === "input_withdrawn")
        .map((event) => `${event.type === "input_accepted" ? "accepted" : "withdrawn"}:${event.data?.id}`);
      rejectInputWaiters(dropped, handedOffError());
      return;
    }
    journalQueue.push(...events);
    if (barrier || events.some((event) => waitedForEvents.has(event?.type))) journalBarrier = true;
    if (events.every((event) => event?.type === "session_config")) return;
    if (journalFlushScheduled) return;
    journalFlushScheduled = true;
    queueMicrotask(flushJournal);
  };
  function flushJournal() {
    journalFlushScheduled = false;
    if (journalFailure || journalInFlight || journalQueue.length === 0) return;
    const batch = journalQueue;
    journalQueue = [];
    const barrier = journalBarrier;
    journalBarrier = false;
    emit("journal.append", { events: batch.length, barrier });
    let appended;
    try {
      appended = Promise.resolve(journal.append(batch, barrier));
    } catch (error) {
      appended = Promise.reject(error);
    }
    const settled = appended.then(() => {
      settleInputs(batch);
    }, (error) => {
      journalQueue = [];
      if (journalFailure) return;
      journalFailure = journalAppendError(error);
      emit("journal.error", { error: error instanceof Error ? error.name : "Error" });
      journalHook("journal.error", { error: error instanceof Error ? error.name : "Error", fenced: error?.code === "FX_FENCED" || error?.cause?.code === "FX_FENCED" });
      rejectInputWaiters([...inputWaiters.keys()], journalFailure);
      activeTurn?.cancel();
    }).finally(() => {
      journalPending.delete(settled);
      journalInFlight = null;
      flushJournal();
    });
    journalInFlight = settled;
    journalPending.add(settled);
  }
  let journalClosed = null;
  function closeJournal() {
    journalClosed ??= journalSettled().catch(() => {}).then(() => checkpointing);
    return journalClosed;
  }
  async function journalSettled() {
    for (;;) {
      if (journalQueue.length > 0) journalBarrier = true;
      if (journalFlushScheduled || journalQueue.length > 0) flushJournal();
      if (journalPending.size === 0) break;
      await Promise.all([...journalPending]);
    }
    if (journalFailure) throw journalFailure;
  }
  const emit = (type, detail = {}) => {
    try { options.onEvent?.({ type, timestamp: performance.now(), ...detail }); } catch {}
  };
  const compareCheckpointMeta = (saved) => {
    if (!saved || typeof saved !== "object") return;
    const changed = Object.keys(checkpointMeta).filter((key) => typeof saved[key] === "string" && saved[key] !== "" && saved[key] !== checkpointMeta[key]);
    if (changed.length) emit("checkpoint.mismatch", { sessionId, changed, saved, current: checkpointMeta });
  };
  let checkpointing = null;
  const maybeCheckpoint = (force = false) => {
    if (checkpointing) return checkpointing;
    if (!persistence?.saveCheckpoint || closing || handedOff || journalFailure) return Promise.resolve();
    checkpointing = (async () => {
      await journalSettled();
      if (activeTurn) return;
      if (bytesSinceCheckpoint === 0 || (!force && bytesSinceCheckpoint < checkpointAfterBytes)) return;
      const response = await request("libfx/snapshot", { sessionId, checkpointMeta });
      const id = response?.snapshotAttachment;
      if (!Number.isSafeInteger(id) || id <= 0) return;
      const bytes = runtime.takeAttachment?.(id);
      if (!(bytes instanceof Uint8Array) || response.atSeq !== appendedSeq) return;
      const through = journalHead;
      const covered = bytesSinceCheckpoint;
      await persistence.saveCheckpoint({ through, data: new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength) });
      bytesSinceCheckpoint -= covered;
      emit("checkpoint.save", { through, bytes: bytes.byteLength });
    })().catch((error) => {
      emit("checkpoint.error", { error: error instanceof Error ? error.name : "Error", message: error?.message ?? "" });
    }).finally(() => { checkpointing = null; });
    return checkpointing;
  };
  const hostFetch = options.fetch ?? globalThis.fetch?.bind(globalThis);
  const providerAuth = subscriptionProviders.has(options.provider)
    ? createSubscriptionAuthorizer([codexSubscription, grokSubscription], { credentials: options.credentials, onCredentials: options.onCredentials, refreshLock: options.refreshLock, fetch: hostFetch, memory: options[credentialMemory] })
    : options.provider === "google"
      ? createSubscriptionAuthorizer([googleApiKeySpec(() => sessionId)], { credentials: options.credentials, fetch: hostFetch })
      : options.customProvider && options.credentials
        ? createSubscriptionAuthorizer([customProviderSpec(options.customProvider, () => sessionId)], { credentials: options.credentials, fetch: hostFetch })
        : null;
  const transportFetch = async (input, init = {}) => {
    const method = String(init.method ?? input?.method ?? "GET").toUpperCase();
    let endpoint = String(input?.url ?? input);
    let path = null;
    try {
      const url = new URL(endpoint);
      endpoint = `${url.origin}${url.pathname}`;
      path = url.pathname;
    } catch {}
    if (options.modelCatalogBody && method === "GET" && path === "/coding-agent/v1/models") {
      return new Response(options.modelCatalogBody, { status: 200, headers: { "content-type": "application/json" } });
    }
    for (let attemptIndex = 0; attemptIndex < 2; attemptIndex++) {
      const startedAt = performance.now();
      const attempt = activeTurn ? ++activeTurn.transportAttempts : attemptIndex + 1;
      if (activeTurn) {
        activeTurn.transportBytes = 0;
        activeTurn.lastTransportActivityAt = null;
      }
      emit("transport.start", { attempt, method, endpoint, model: options.model });
      try {
        if (activeTurn?.cancelled) {
          runtime.abortHostEffects();
          throw new DOMException("Aborted", "AbortError");
        }
        if (!hostFetch) throw new TypeError("fetch is unavailable");
        const spec = providerAuth?.specFor(endpoint);
        const response = spec
          ? await providerAuth.fetch(spec, endpoint, hostFetch, input, init)
          : await hostFetch(input, init);
        const headers = response.headers;
        emit("transport.response", {
          attempt,
          status: response.status,
          elapsedMs: performance.now() - startedAt,
          requestId: headers.get("x-vercel-id"),
          generationId: headers.get("x-generation-id"),
          model: headers.get("x-model-id") ?? options.model,
          provider: headers.get("x-vercel-ai-gateway-provider") ?? headers.get("x-ai-gateway-provider"),
        });
        return response;
      } catch (error) {
        const errorName = error instanceof Error ? error.name : "Error";
        const elapsedMs = performance.now() - startedAt;
        emit("transport.error", { attempt, elapsedMs, error: errorName });
        if (init.signal?.aborted) throw new DOMException("Aborted", "AbortError");
        if (attemptIndex === 1) throw error;
        emit("transport.retry", {
          attempt,
          nextAttempt: attempt + 1,
          elapsedMs,
          error: errorName,
        });
        if (init.signal?.aborted) throw new DOMException("Aborted", "AbortError");
      }
    }
    throw new Error("transport retry exhausted");
  };
  const storedToolContent = async (value) => {
    const normalized = hostToolContent(value);
    if (!imageStore || !normalized.images?.some((image) => image.data !== undefined)) return normalized;
    const stored = new Map();
    for (const image of normalized.images) {
      if (image.data === undefined || stored.has(image.data)) continue;
      let bytes;
      try { bytes = base64ToBytes(image.data); } catch { continue; }
      const name = await imageName(bytes);
      try {
        await imageStorage.put(name, bytes);
        stored.set(image.data, name);
      } catch {
      }
    }
    return stored.size ? hostToolContent(value, stored) : normalized;
  };
  const executeHostTool = async (name, input, requestedSessionId, toolCallId) => {
    const execute = hostTools.executors.get(name);
    const issuerSessionId = requestedSessionId ?? sessionId;
    const scope = hookScopes.get(`${issuerSessionId}:${toolCallId}`);
    const turn = issuerSessionId === sessionId
      ? activeTurn
      : null;
    if (!isCurrentTurn(turn)) return { content: "", isError: true, cancelled: true };
    const controller = new AbortController();
    turn.toolControllers.add(controller);
    let onAbort;
    const aborted = new Promise((resolve) => { onAbort = () => resolve(); });
    controller.signal.addEventListener("abort", onAbort, { once: true });
    let content = "";
    let rich = false;
    let isError = false;
    try {
      if (!execute) throw new Error(`unknown host tool: ${String(name)}`);
      const execution = Promise.resolve().then(() => {
        if (controller.signal.aborted || !isCurrentTurn(turn)) return;
        return execute(input, {
          signal: controller.signal,
          executionId: String(toolCallId ?? ""),
          sessionId: issuerSessionId,
          ...(options.hooks && scope ? { observation: toolObservation(scope, String(toolCallId), options.hooks, hook, controller.signal) } : {}),
          ...(options.toolContext === undefined ? {} : { context: options.toolContext }),
        });
      });
      const value = await Promise.race([execution, aborted]);
      if (!controller.signal.aborted) {
        const normalized = await storedToolContent(value);
        content = normalized.content;
        rich = normalized.rich;
        isError = normalized.isError === true;
      }
    } catch (error) {
      isError = true;
      if (error?.toolResult?.type === "libfx.tool-result") {
        try {
          const normalized = await storedToolContent(error.toolResult);
          content = normalized.content;
          rich = normalized.rich;
        } catch {
          content = error instanceof Error ? error.message : String(error);
        }
      } else {
        content = error instanceof Error ? error.message : String(error);
      }
    } finally {
      controller.signal.removeEventListener("abort", onAbort);
      turn.toolControllers.delete(controller);
    }
    if (isError && content === "") content = `Tool ${String(name)} failed without a message`;
    return { content, isError, rich, cancelled: controller.signal.aborted || !isCurrentTurn(turn) };
  };
  emit("runtime.start");
  const runtimeOptions = {
    ...options,
    fetch: transportFetch,
    args: ["acp"],
    env: agentEnvironment(options),
    hostToolExecutor: executeHostTool,
    journalFlush: () => journalSettled(),
    onTransportChunk(byteLength) {
      const turn = activeTurn;
      if (!isCurrentTurn(turn) || !Number.isSafeInteger(byteLength) || byteLength <= 0) return;
      turn.transportBytes += byteLength;
      const now = performance.now();
      if (turn.lastTransportActivityAt !== null && now - turn.lastTransportActivityAt < transportActivityIntervalMs) return;
      turn.lastTransportActivityAt = now;
      emit("transport.activity", {
        attempt: turn.transportAttempts,
        chunkBytes: byteLength,
        totalBytes: turn.transportBytes,
      });
    },
  };
  const runtime = await runtimeFactory(runtimeOptions);
  emit("runtime.ready");
  const send = (message) => {
    if (closing) throw new Error("fx agent is closing");
    emit("acp.send", { message });
    if (message.method === "session/prompt" && activeTurn?.cancelled) throw new Error("Cancelled");
    runtime.write(`${JSON.stringify(message)}\n`);
    if (message.method === "session/prompt") activeTurn?.promptWritten();
  };
  const request = (method, params = {}) => new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, { resolve, reject });
    try { send({ jsonrpc: "2.0", id, method, params }); } catch (error) { pending.delete(id); reject(error); }
  });
  let nextAttachmentId = 1;
  const attachBytes = (payloads) => {
    if (typeof runtime.writeAttachment !== "function") throw new Error("fx runtime does not accept binary attachments");
    runtime.discardAttachments?.();
    return payloads.map((bytes) => {
      const id = nextAttachmentId;
      nextAttachmentId = id === 0x7fffffff ? 1 : id + 1;
      runtime.writeAttachment(id, bytes);
      return id;
    });
  };
  let checkpointTail = null;
  let pendingCheckpoints = 0;
  async function takeCheckpoint() {
    if (closing) throw new Error("fx agent is closed");
    if (activeTurn) throw new Error("cannot checkpoint while a prompt is active");
    const response = await request("libfx/checkpoint", { sessionId, checkpointMeta });
    const id = response?.checkpointAttachment;
    const bytes = Number.isSafeInteger(id) && id > 0 ? runtime.takeAttachment?.(id) : null;
    if (!(bytes instanceof Uint8Array) || bytes.byteLength === 0) throw new Error("fx returned an invalid checkpoint");
    return new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }
  async function storePromptImages(blocks, stopped) {
    const named = [];
    for (const block of blocks) {
      if (block.type !== "image" || block.bytes === undefined) {
        named.push(block);
        continue;
      }
      const name = await imageName(block.bytes);
      if (stopped()) return null;
      await imageStorage.put(name, block.bytes);
      if (stopped()) return null;
      named.push({ ...block, stored: name });
    }
    return named;
  }
  const sendPrompt = (blocks, resuming = false, followUp = null, turnId = null, rerun = [], yieldAt = undefined, outputShown = false, hostStopped = false) => {
    const stopAt = journal && yieldAt !== undefined ? { yieldAt } : {};
    if (resuming) {
      return request("session/prompt", { sessionId, prompt: [], _meta: { fx: { continueRecovery: true, ...(outputShown ? {} : { freshOutput: true }), ...(rerun.length ? { rerun } : {}), ...(hostStopped ? { hostStopped: true } : {}), ...stopAt } } });
    }
    const images = blocks.filter((block) => block.type === "image" && block.bytes !== undefined);
    const ids = images.length ? attachBytes(images.map((block) => block.bytes)) : [];
    let next = 0;
    const prompt = blocks.map((block) => block.type !== "image" ? block : {
      type: "image",
      mimeType: block.mimeType,
      ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
      ...(block.bytes === undefined ? {} : { _meta: { fx: { attachment: ids[next++], ...(block.stored === undefined ? {} : { stored: block.stored }) } } }),
    });
    const fx = {
      ...(followUp ? { inputId: followUp.id, inputAccepted: followUp.accepted } : {}),
      ...((journal || options.hooks) && turnId ? { turnId } : {}),
      ...stopAt,
    };
    return request("session/prompt", { sessionId, prompt, ...(Object.keys(fx).length ? { _meta: { fx } } : {}) });
  };
  runtime.exited.then((code) => {
    hookScopes.clear();
    closing = true;
    if (journal) void closeJournal().catch(() => {});
    const error = runtime.error ?? new Error(`fx-core exited with code ${code} before completing the ACP request`);
    coreExitError = error;
    activeTurn?.failImagePrep(error);
    for (const waiter of pending.values()) waiter.reject(error);
    pending.clear();
    emit("runtime.exit", { code });
  });
  runtime.setLineHandler((message, size) => {
    if (message.method === "libfx/hook") {
      if (message.params?.rootSessionId === sessionId && message.params?.version === 1) {
        if (message.params.type === "turn.end" && handedOff) message.params.data.handoff = true;
        hook(message.params);
      }
      return;
    }
    emit("acp.receive", { message });
    if (message.method === "libfx/journal_append") {
      if (journal && message.params?.sessionId === sessionId) {
        queueJournalEvents(message.params.events, message.params.barrier === true);
      }
      return;
    }
    if (message.method === "session/update") {
      if (message.params.sessionId === sessionId) return activeTurn?.push(message.params.update, size);
      return;
    }
    void handleControlMessage(message).catch((error) => runtime.abort(error));
  });
  async function handleControlMessage(message) {
    if (message.method === "session/request_permission") {
      const turn = activeTurn;
      if (!isCurrentTurn(turn)) return;
      emit("permission.request", { request: message.params });
      if (!isCurrentTurn(turn)) return;
      let optionId = null;
      try { optionId = await options.onPermission?.(message.params); } catch {}
      if (!isCurrentTurn(turn)) return;
      emit("permission.resolve", { optionId });
      if (!isCurrentTurn(turn)) return;
      send({ jsonrpc: "2.0", id: message.id, result: optionId ? { outcome: { outcome: "selected", optionId } } : { outcome: { outcome: "cancelled" } } });
      return;
    }
    if (message.method === "libfx/journal_flush") {
      let failure = null;
      try { await journalSettled(); } catch (error) { failure = error; }
      if (closing) return;
      send(failure
        ? { jsonrpc: "2.0", id: message.id, error: { code: -32000, message: failure.message } }
        : { jsonrpc: "2.0", id: message.id, result: {} });
      return;
    }
    if (message.method === "libfx/tool_call") {
      const { content, isError, rich, cancelled } = await executeHostTool(
        message.params?.name,
        message.params?.input,
        message.params?.sessionId,
        message.params?.toolCallId,
      );
      if (cancelled || closing) return;
      const response = { jsonrpc: "2.0", id: message.id, result: { content, isError, ...(rich ? { contentType: "rich" } : {}) } };
      if (rich && encoder.encode(JSON.stringify(response)).length + 1 > maxPromptFrameBytes) {
        const result = JSON.parse(content);
        response.result.content = JSON.stringify({ ...result, images: omitReferencedImageData(result.images) });
      }
      if (encoder.encode(JSON.stringify(response)).length + 1 > 8 * 1024 * 1024) {
        response.result = { content: "Host tool result exceeded the response frame limit", isError: true };
      }
      send(response);
      return;
    }
    const waiter = pending.get(message.id); if (!waiter) return; pending.delete(message.id);
    if (message.error) waiter.reject(agentRpcError(message.error)); else waiter.resolve(message.result);
  }
  try {
    await request("initialize", {
      protocolVersion: 1,
      clientCapabilities: {
        ...(hostTools.descriptors.length || instructions
          ? { libfx: { tools: hostTools.descriptors, instructions } }
          : {}),
      },
    });

    const loaded = persistence ? await loadPersistence(persistence) : null;
    const requestedSessionId = options.sessionId ?? null;
    const sessionResult = await request("libfx/new", {
      ...(requestedSessionId === null ? {} : { sessionId: requestedSessionId }),
      ...(options.hooks ? { hooks: { captureContent: options.hooks.captureContent === true } } : {}),
    });
    sessionId = sessionResult.sessionId;
    if (options.hooks && sessionResult?._meta?.fx?.hooksVersion !== 1) throw new Error("Semantic hooks require a matching libfx core with hooks version 1");
    if (initialCheckpoint) {
      const [checkpointAttachment] = attachBytes([initialCheckpoint]);
      const restored = await request("libfx/restore", { sessionId, checkpointAttachment }).catch((error) => {
        if (/newer fx/.test(error?.message ?? "")) throw new FxJournalVersionError(error.message);
        throw error;
      });
      compareCheckpointMeta(restored?.checkpointMeta);
    }
    if (journal) {
      const { events, checkpoint } = loaded;
      const journalBytes = events.length > 0 ? encoder.encode(JSON.stringify(withoutSupersededProgress(events))) : null;
      if (journalBytes && journalBytes.byteLength > maxJournalBytes) throw journalLoadError("libfx journal is too large", "FX_JOURNAL_TOO_LARGE");
      const openFailed = (error) => {
        const message = error?.message ?? "";
        if (/newer fx/.test(message)) throw new FxJournalVersionError(message);
        const code = journalOpenErrorCodes.get(message);
        if (code) throw journalLoadError(message, code, error);
        throw error;
      };
      const openOnce = () => {
        const params = {
          sessionId,
          ...(options.inputsDurable === true ? { inputsDurable: true } : {}),
          ...(imageStore ? { imageStore: true } : {}),
          ...(imageStore && options[imageWindowLimits] ? { imageWindow: options[imageWindowLimits] } : {}),
        };
        const attachments = [];
        if (journalBytes) attachments.push(["journalAttachment", journalBytes]);
        if (checkpoint) attachments.push(["snapshotAttachment", checkpoint]);
        const ids = attachments.length ? attachBytes(attachments.map(([, bytes]) => bytes)) : [];
        attachments.forEach(([name], index) => { params[name] = ids[index]; });
        return request("libfx/journal_open", params).catch(openFailed);
      };
      const stageImages = async (names) => {
        let batch = [];
        let batchBytes = 0;
        const flush = async () => {
          if (batch.length === 0) return;
          const ids = attachBytes(batch.map(({ bytes }) => bytes));
          const images = batch.map(({ name }, index) => ({ name, attachment: ids[index] }));
          batch = [];
          batchBytes = 0;
          await request("libfx/journal_images", { sessionId, images }).catch(openFailed);
        };
        for (const name of new Set(names.map(String))) {
          const stored = imageStore ? await imageStorage.get(name) : undefined;
          if (stored === undefined || stored === null) throw imageMissingError(name);
          const bytes = persistenceBytes(stored, "an image the image store returns");
          if (batch.length === maxPendingAttachments || batchBytes + bytes.byteLength > maxPendingAttachmentBytes) await flush();
          batch.push({ name, bytes });
          batchBytes += bytes.byteLength;
        }
        await flush();
      };
      let opened = await openOnce();
      if (Array.isArray(opened?.imagesNeeded)) {
        await stageImages(opened.imagesNeeded);
        opened = await openOnce();
        if (Array.isArray(opened?.imagesNeeded)) throw imageMissingError(String(opened.imagesNeeded[0]));
      }
      compareCheckpointMeta(opened?.checkpointMeta);
      resumable = opened?.resumable === true;
      openTurnId = resumable && validTurnId(opened?.openTurnId) ? opened.openTurnId : null;
      lastTurnId = validTurnId(opened?.lastTurnId) ? opened.lastTurnId : null;
      ambiguousCalls = resumable && Array.isArray(opened?.runningCalls)
        ? opened.runningCalls.filter((call) => typeof call?.id === "string" && typeof call.name === "string")
        : [];
      journalHead = loaded.head;
      appendedSeq = loaded.lastSeq;
      bytesSinceCheckpoint = loaded.tailBytes;
      for (const held of Array.isArray(opened?.followUps) ? opened.followUps : []) {
        followUps.push({ id: held.id, text: held.text, accepted: true, held: true });
      }
      emit("journal.open", { events: events.length, checkpoint: checkpoint !== null, turns: opened?.turns, resumable });
      journalHook("journal.restore", { cursor: loaded.head, lastSeq: loaded.lastSeq, resumable, openTurnId, lastTurnId });
    }
  } catch (error) {
    closing = true;
    try { runtime.abortHostEffects(); } catch {}
    try { runtime.closeStdin(); } catch {}
    try { await runtime.exited; } catch {}
    throw error;
  }

  const agent = {
    get sessionId() {
      return sessionId;
    },
    [engineInternals]: {
      settled() {
        return journal ? journalSettled() : Promise.resolve();
      },
      checkpoint() {
        return maybeCheckpoint(true);
      },
      exited: runtime.exited,
      get openTurn() {
        if (!resumable) return null;
        return {
          id: openTurnId,
          calls: ambiguousCalls.map((call) => ({ executionId: call.id, name: call.name, input: parsedToolInput(call.arguments) })),
        };
      },
    },
    prompt(input, promptOptions = {}) {
      if (closing) throw new Error("fx agent is closed");
      if (journalFailure) throw reportJournalFailure();
      if (handedOff) throw handedOffError();
      if (activeTurn) throw new Error("a prompt is already in progress for this session");
      const turnId = promptOptions.turnId;
      if (turnId !== undefined && !validTurnId(turnId)) throw new TypeError(`turnId must be ${turnIdRule}`);
      checkOnAmbiguous(promptOptions.onAmbiguous);
      if (turnId !== undefined && journal) {
        if (resumable && turnId === openTurnId) {
          resumable = false;
          return resumeOpenTurn(promptOptions);
        }
        if (turnId === lastTurnId) return endedTurn(turnId);
      }
      resumable = false;
      ambiguousCalls = [];
      return normalizeTurn(startTurn(input, { ...promptOptions, turnId: turnId ?? `turn_${crypto.randomUUID()}` }));
    },
    resume(promptOptions = {}) {
      if (closing) throw new Error("fx agent is closed");
      if (journalFailure) throw reportJournalFailure();
      if (handedOff) throw handedOffError();
      if (activeTurn) throw new Error("a prompt is already in progress for this session");
      checkOnAmbiguous(promptOptions.onAmbiguous);
      if (resumable) {
        resumable = false;
        return resumeOpenTurn(promptOptions);
      }
      const next = followUps.find((entry) => entry.held);
      if (!next) return null;
      let started = null;
      const resolveTurn = next.resolveTurn;
      next.resolveTurn = (turn) => {
        started = turn;
        resolveTurn?.(turn);
      };
      runNextFollowUp(true);
      return started;
    },
    followUp(input) {
      if (closing) return Promise.reject(new Error("fx agent is closed"));
      if (journalFailure) return Promise.reject(reportJournalFailure());
      if (handedOff) return Promise.reject(handedOffError());
      let text;
      try { text = normalizeSteeringInput(input); } catch (error) { return Promise.reject(error); }
      const id = `in_${crypto.randomUUID()}`;
      const entry = { id, text, accepted: false };
      const started = new Promise((resolve, reject) => { entry.resolveTurn = resolve; entry.rejectTurn = reject; });
      let accepted;
      if (journal && activeTurn && typeof runtime.steer !== "function") {
        entry.accepted = true;
        accepted = request("libfx/follow_up", { sessionId, id, text })
          .then(() => waitForInput(`accepted:${id}`))
          .then(() => ({ id }), (error) => {
            const index = followUps.indexOf(entry);
            if (index >= 0) followUps.splice(index, 1);
            entry.rejectTurn(error);
            throw error;
          });
      } else {
        accepted = started.then(() => (journal ? waitForInput(`accepted:${id}`) : undefined)).then(() => ({ id }));
      }
      followUps.push(entry);
      void accepted.catch(() => {});
      queueMicrotask(runNextFollowUp);
      started.id = id;
      started.accepted = accepted;
      return started;
    },
    checkpoint() {
      const previous = pendingCheckpoints > 0 ? checkpointTail : null;
      pendingCheckpoints++;
      let release;
      checkpointTail = new Promise((resolve) => { release = resolve; });
      const run = previous ? previous.then(takeCheckpoint) : takeCheckpoint();
      const settle = () => { pendingCheckpoints--; release(); };
      run.then(settle, settle);
      return run;
    },
    async close() {
      hookScopes.clear();
      if (closing) {
        await runtime.exited;
        if (journal) await closeJournal();
        return;
      }
      const turn = activeTurn;
      turn?.cancel();
      if (turn) await turn.result.catch(() => {});
      await checkpointing;
      closing = true;
      for (const entry of followUps.splice(0)) entry.rejectTurn?.(new Error("fx agent closed before the follow-up ran"));
      runtime.closeStdin();
      await runtime.exited;
      if (journal) {
        let failure = null;
        try {
          await journalSettled();
        } catch {
          if (!journalFailureReported) failure = reportJournalFailure();
        }
        await closeJournal();
        if (failure) throw failure;
      }
    },
  };
  return agent;

  function normalizeTurn(rawTurn, answered = []) {
    const toolNames = new Map();
    const started = new Set();
    const eventFor = (update) => {
      if (update.sessionUpdate === "agent_message_chunk") {
        const delta = update.content?.text;
        if (!delta || delta.startsWith("[context]")) return null;
        return { type: "text_delta", delta };
      }
      if (update.sessionUpdate === "agent_thought_chunk") {
        const delta = update.content?.text;
        return delta ? { type: "reasoning_delta", delta } : null;
      }
      if (update.sessionUpdate === "user_message_chunk" && update.content?.type === "text") {
        const id = update._meta?.fx?.steering?.inputId;
        return { type: "user_message", text: update.content.text, ...(typeof id === "string" ? { id } : {}) };
      }
      if (update.sessionUpdate === "tool_call") {
        toolNames.set(update.toolCallId, update.name || update.toolName || update.title || "tool");
        if (started.has(update.toolCallId)) return null;
        started.add(update.toolCallId);
        return {
          type: "tool_start",
          id: update.toolCallId,
          name: toolNames.get(update.toolCallId),
          ...toolStartInput(update.rawInput),
        };
      }
      if (update.sessionUpdate === "tool_call_update" &&
        (update.status === "completed" || update.status === "failed")) {
        const content = update.content?.find((entry) => entry.content?.type === "text")?.content?.text;
        return {
          type: "tool_end",
          id: update.toolCallId,
          name: toolNames.get(update.toolCallId) || "tool",
          ...(content === undefined ? {} : { content }),
          isError: update.status === "failed",
        };
      }
      return null;
    };
    const result = rawTurn.result.then((value) => ({
      stopReason: value.stopReason,
      usage: normalizeTurnUsage(value.usage),
    }));
    void result.catch(() => {});
    return {
      id: rawTurn.id ?? null,
      cancel(cancelOptions) { rawTurn.cancel(cancelOptions); },
      steer(input, id) {
        if (id !== undefined && !validTurnId(id)) throw new TypeError(`steer id must be ${turnIdRule}`);
        return rawTurn.steer(normalizeSteeringInput(input), id);
      },
      withdraw(id) { return rawTurn.withdraw(id); },
      yield() { return rawTurn.yield(); },
      [engineInternals]: rawTurn[engineInternals],
      [Symbol.asyncIterator]() {
        const iterator = (async function* () {
          for (const call of answered) {
            yield { type: "tool_end", id: call.id, name: call.name, content: unfinishedToolOutput, isError: true };
          }
          for await (const update of rawTurn) {
            const event = eventFor(update);
            if (event) yield event;
          }
        })();
        return {
          next(value) { return iterator.next(value); },
          return(value) { rawTurn.cancel(); return iterator.return(value); },
          throw(error) { rawTurn.cancel(); return iterator.throw(error); },
          [Symbol.asyncIterator]() { return this; },
        };
      },
      result,
    };
  }

  function endedTurn(id) {
    return {
      id,
      result: Promise.resolve({ stopReason: "end_turn", usage: {} }),
      cancel() {},
      steer() { return Promise.reject(new Error("no prompt is running")); },
      withdraw() { return Promise.resolve("already_placed"); },
      async *[Symbol.asyncIterator]() {},
    };
  }

  function normalizeTurnUsage(usage) {
    const result = {};
    if (Number.isSafeInteger(usage?.inputTokens)) result.inputTokens = usage.inputTokens;
    if (Number.isSafeInteger(usage?.outputTokens)) result.outputTokens = usage.outputTokens;
    if (Number.isSafeInteger(usage?.cacheReadTokens)) result.cacheReadTokens = usage.cacheReadTokens;
    if (Number.isSafeInteger(usage?.cacheWriteTokens)) result.cacheWriteTokens = usage.cacheWriteTokens;
    if (Number.isSafeInteger(usage?.reasoningTokens)) result.reasoningTokens = usage.reasoningTokens;
    return result;
  }

  function toolStartInput(rawInput) {
    if (rawInput === undefined || rawInput === null) return {};
    const serialized = JSON.stringify(rawInput);
    if (serialized === undefined) return {};
    const bytes = encoder.encode(serialized);
    if (bytes.length <= maxToolStartInputBytes) return { input: rawInput };
    return { inputTruncated: true, inputPreview: decoder.decode(utf8Prefix(bytes, maxToolStartInputBytes)) };
  }

  function startTurn(input, promptOptions) {
    const resizeImage = options.resizeImage;
    const resuming = promptOptions[resumeTurn] === true;
    const followUp = promptOptions[followUpInput] ?? null;
    const normalized = resuming ? [] : checkPromptInput(input, { resizeImage });
    const hasPixels = normalized.some((block) => block.type === "image" && block.data !== undefined);
    const asyncImages = hasPixels && (resizeImage !== undefined || imageStore ||
      normalized.some((block) => block.type === "image" && block.source === "blob"));
    const prompt = asyncImages
      ? normalized.map((block) => block.type === "image" && block.source === "bytes" ? { ...block, data: block.data.slice() } : block)
      : preparePromptImages(normalized);
    const signal = promptOptions.signal;
    if (signal !== undefined && (typeof signal?.addEventListener !== "function" || typeof signal?.removeEventListener !== "function")) throw new TypeError("prompt signal must be an AbortSignal");
    const yieldAt = promptOptions.yieldAt;
    if (yieldAt !== undefined && !(Number.isSafeInteger(yieldAt) && yieldAt > 0)) throw new TypeError("yieldAt must be a time in milliseconds since the epoch");
    const queue = [];
    const waiters = [];
    let queuedBytes = 0;
    let resumeOutput;
    let iteratorTaken = false;
    let terminalError;
    let reportedPressure = false;
    let discardedBytes = 0;
    let cancelImagePrep = null;
    let rejectImagePrep = null;
    let resolvePromptStart = null;
    const promptStarted = asyncImages ? new Promise((resolve) => { resolvePromptStart = resolve; }) : null;
    let pendingSteeringCount = 0;
    let pendingSteeringBytes = 0;
    const steers = new Map();
    const withdrawnSteer = (id) => Object.assign(new Error("steer was withdrawn"), { code: "FX_STEER_WITHDRAWN", id });
    const startSteer = (id, text) => {
      if (finished || cancelled || activeTurn !== turn) {
        return Promise.reject(new Error("no prompt is running"));
      }
      if (closing) return Promise.reject(coreExitError ?? new Error("fx agent is closing"));
      const local = { sent: false, withdrawn: false };
      steers.set(id, local);
      const apply = () => {
        if (local.withdrawn) return Promise.resolve({ id, withdrawn: true });
        if (finished || cancelled || activeTurn !== turn) {
          return Promise.reject(new Error("no prompt is running"));
        }
        if (closing) return Promise.reject(coreExitError ?? new Error("fx agent is closing"));
        try {
          local.sent = true;
          const accepted = () => (journal ? waitForInput(`accepted:${id}`) : Promise.resolve());
          if (typeof runtime.steer === "function") {
            runtime.steer(text, id);
            return accepted().then(() => ({ id }), (error) => (error?.code === "FX_STEER_WITHDRAWN" ? { id, withdrawn: true } : Promise.reject(error)));
          }
          return request("libfx/steer", { sessionId, text, id }).then(accepted).then(() => ({ id }));
        } catch (error) {
          return Promise.reject(error);
        }
      };
      if (!resolvePromptStart) return apply();
      const bytes = encoder.encode(text).length;
      if (pendingSteeringCount >= maxSteeringMessages || bytes > maxSteeringQueueBytes - pendingSteeringBytes) {
        return Promise.reject(new Error("steering queue is full"));
      }
      pendingSteeringCount++;
      pendingSteeringBytes += bytes;
      return promptStarted.then((started) => {
        if (coreExitError && !cancelled) throw coreExitError;
        return started === true ? apply() : Promise.reject(started instanceof Error ? started : new Error("no prompt is running"));
      }).finally(() => { pendingSteeringCount--; pendingSteeringBytes -= bytes; });
    };
    const toolControllers = new Set();
    let finished = false;
    let cancelled = false;
    let yieldSent = null;
    const askCore = (direct, method) => {
      const send = () => {
        if (finished || cancelled || activeTurn !== turn || closing) return undefined;
        if (typeof runtime[direct] === "function") {
          runtime[direct]();
          return undefined;
        }
        return request(method, { sessionId }).then(() => undefined);
      };
      return promptStarted && resolvePromptStart
        ? promptStarted.then((started) => (started === true ? send() : undefined))
        : Promise.resolve().then(send);
    };
    const turn = {
      id: resuming ? openTurnId : promptOptions.turnId ?? null,
      push(update, size = encoder.encode(JSON.stringify(update)).length) {
        if (cancelled || finished) { discardedBytes += size; return; }
        if (size > maxCoreMessageBytes) throw new RangeError("core output message exceeds 64 MiB");
        if (queue.length && (queue.length >= maxUnreadEvents || size > maxUnreadEventBytes - queuedBytes)) {
          const capacity = new Promise((resolveCapacity) => { resumeOutput = resolveCapacity; });
          if (!reportedPressure) {
            reportedPressure = true;
            emit("output.backpressure", { bufferedBytes: queuedBytes, bufferedEvents: queue.length });
          }
          return capacity.then(() => turn.push(update, size));
        }
        const waiter = waiters.shift();
        if (waiter) waiter.resolve({ value: update, done: false });
        else { queue.push({ update, size }); queuedBytes += size; }
      },
      toolControllers,
      transportAttempts: 0,
      transportBytes: 0,
      lastTransportActivityAt: null,
      get cancelled() { return cancelled; },
      failImagePrep(error) {
        rejectImagePrep?.(error);
        rejectImagePrep = null;
        cancelImagePrep = null;
      },
      promptWritten() {
        resolvePromptStart?.(true);
        resolvePromptStart = null;
      },
      steer(text, id = `in_${crypto.randomUUID()}`) {
        const steered = startSteer(id, text).then((value) => value ?? { id });
        steered.id = id;
        return steered;
      },
      withdraw(id) {
        const local = steers.get(id);
        if (!local) return Promise.resolve("already_placed");
        if (!local.sent) {
          local.withdrawn = true;
          return Promise.resolve("withdrawn");
        }
        if (typeof runtime.withdrawSteering === "function") {
          if (!runtime.withdrawSteering(id)) return Promise.resolve("already_placed");
          local.withdrawn = true;
          rejectInputWaiters([`accepted:${id}`], withdrawnSteer(id));
          return Promise.resolve("withdrawn");
        }
        return request("libfx/withdraw", { sessionId, id }).then(async (response) => {
          if (response?.result !== "withdrawn") return "already_placed";
          if (journal) await waitForInput(`withdrawn:${id}`);
          return "withdrawn";
        });
      },
      yield() {
        if (!journal) throw new TypeError("a yield needs persistence to keep the turn in");
        yieldSent ??= askCore("requestYield", "libfx/yield");
        return yieldSent;
      },
      [engineInternals]: {
        endForSteer() {
          return askCore("handOffSteering", "libfx/handoff").catch(() => {});
        },
      },
      cancel(cancelOptions = {}) {
        const reason = cancelOptions?.reason;
        if (reason !== undefined && reason !== "handoff") throw new TypeError('cancel() reason must be "handoff" when given');
        if (reason === "handoff" && !journal) throw new TypeError("a handoff needs persistence to keep the turn in");
        if (finished || cancelled) return;
        if (reason === "handoff") {
          handedOff = true;
          for (const entry of followUps.splice(0)) entry.rejectTurn?.(handedOffError());
        }
        cancelled = true;
        cancelImagePrep?.();
        cancelImagePrep = null;
        rejectImagePrep = null;
        resolvePromptStart?.(false);
        resolvePromptStart = null;
        runtime.closeSteering?.();
        resumeOutput?.();
        resumeOutput = null;
        if (!closing) send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } });
        for (const controller of toolControllers) controller.abort();
        runtime.abortHostEffects();
      },
      [Symbol.asyncIterator]() {
        if (iteratorTaken) throw new Error("a turn has only one event consumer");
        iteratorTaken = true;
        return {
          next() {
            if (queue.length) {
              const { update, size } = queue.shift();
              queuedBytes -= size;
              resumeOutput?.();
              resumeOutput = null;
              return Promise.resolve({ value: update, done: false });
            }
            if (terminalError) return Promise.reject(terminalError);
            if (finished) return Promise.resolve({ done: true });
            return new Promise((resolve, reject) => waiters.push({ resolve, reject }));
          },
          return() { turn.cancel(); return Promise.resolve({ done: true }); },
        };
      },
    };
    if (signal?.aborted) {
      resolvePromptStart?.(false);
      resolvePromptStart = null;
      finished = true;
      turn.result = Promise.resolve({ stopReason: "cancelled" });
      return turn;
    }
    activeTurn = turn;
    runtime.openSteering?.();
    const abort = () => turn.cancel();
    signal?.addEventListener("abort", abort, { once: true });
    const imagePrepCancelled = asyncImages ? new Promise((resolve, reject) => {
      cancelImagePrep = () => resolve(null);
      rejectImagePrep = reject;
    }) : null;
    let response;
    if (asyncImages) {
      const stopped = () => cancelled || closing;
      response = Promise.race([
        Promise.resolve()
          .then(() => materializePromptImages(prompt, stopped, resizeImage))
          .then((prepared) => prepared && imageStore ? storePromptImages(prepared, stopped) : prepared),
        imagePrepCancelled,
      ]).then((prepared) => {
        cancelImagePrep = null;
        rejectImagePrep = null;
        if (coreExitError && !cancelled) throw coreExitError;
        if (prepared === null || cancelled || closing) {
          resolvePromptStart?.(false);
          resolvePromptStart = null;
          return { stopReason: "cancelled" };
        }
        return sendPrompt(prepared, false, followUp, turn.id, [], yieldAt);
      });
    } else {
      try { response = sendPrompt(prompt, resuming, followUp, turn.id, promptOptions[rerunCallIds] ?? [], yieldAt, promptOptions[resumeOutputShown] === true, promptOptions[resumeAfterCutoff] === true); } catch (error) { response = Promise.reject(error); }
    }
    turn.result = response
      .then(async (value) => {
        if (journal) await journalSettled().catch(() => {});
        if (journalFailure) throw reportJournalFailure();
        if (value.stopReason === "yielded" && !cancelled) {
          resumable = true;
          openTurnId = turn.id;
          ambiguousCalls = [];
        } else if (!handedOff) {
          if (turn.id) lastTurnId = turn.id;
          openTurnId = null;
        }
        return { stopReason: cancelled ? "cancelled" : value.stopReason, usage: value.usage };
      })
      .catch(async (error) => {
        cancelImagePrep = null;
        rejectImagePrep = null;
        resolvePromptStart?.(error);
        resolvePromptStart = null;
        if (journalFailure) {
          terminalError = reportJournalFailure();
          throw terminalError;
        }
        if (cancelled && error.message === "Cancelled") return { stopReason: "cancelled" };
        terminalError = error;
        throw terminalError;
      })
      .finally(() => {
        finished = true;
        resumeOutput?.();
        resumeOutput = null;
        signal?.removeEventListener("abort", abort);
        if (activeTurn === turn) activeTurn = null;
        if (typeof runtime.withdrawSteering === "function") {
          const untaken = [...steers.keys()].filter((id) => runtime.withdrawSteering(id));
          rejectInputWaiters(untaken.map((id) => `accepted:${id}`), new Error("the turn ended before it took the steer"));
        }
        for (const id of steers.keys()) {
          durableInputs.delete(`accepted:${id}`);
          durableInputs.delete(`withdrawn:${id}`);
        }
        queueMicrotask(runNextFollowUp);
        queueMicrotask(() => { void maybeCheckpoint(); });
        runtime.closeSteering?.();
        toolControllers.clear();
        if (discardedBytes) emit("output.discarded", { reason: "cancelled", bytes: discardedBytes });
        for (const waiter of waiters.splice(0)) {
          if (terminalError) waiter.reject(terminalError);
          else waiter.resolve({ done: true });
        }
      });
    if (signal?.aborted) turn.cancel();
    void turn.result.catch(() => {});
    return turn;
  }
}

export {
  cancelResponseBody,
  decoder,
  encoder,
  maxPendingAttachments,
  maxSteeringMessageBytes,
  maxSteeringMessages,
  maxSteeringQueueBytes,
  strictDecoder,
  utf8Prefix,
};
