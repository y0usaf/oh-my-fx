
import { tokenString } from "./subscription.js";

const encoder = new TextEncoder();
const reservedNames = new Set(["gateway", "google", "codex", "grok"]);
const namePattern = /^[A-Za-z][A-Za-z0-9_-]{0,63}$/;
const loopbackHosts = new Set(["localhost", "127.0.0.1", "[::1]"]);
const providerFields = new Set(["name", "baseUrl", "models", "modelDefaults", "titleModel", "visionModel"]);
const modelFields = {
  contextWindow: "context_window",
  maxOutputTokens: "max_output_tokens",
  supportsToolUse: "supports_tool_use",
  supportsVision: "supports_vision",
  outputLimitField: "output_limit_field",
  request: "request",
  reasoningEfforts: "reasoning_efforts",
};
const outputLimitFields = new Set(["max_tokens", "max_completion_tokens"]);

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function chatUrlOf(baseUrl) {
  if (typeof baseUrl !== "string") throw new TypeError("provider.baseUrl must be a string");
  let url;
  try {
    url = new URL(`${baseUrl.endsWith("/") ? baseUrl.slice(0, -1) : baseUrl}/chat/completions`);
  } catch {
    throw new TypeError("provider.baseUrl must be an absolute URL");
  }
  if (url.username || url.password || url.search || url.hash) {
    throw new TypeError("provider.baseUrl must not carry credentials, a query or a fragment");
  }
  if (url.protocol !== "https:" && !(url.protocol === "http:" && loopbackHosts.has(url.hostname))) {
    throw new TypeError("provider.baseUrl must use https, or http on localhost");
  }
  return `${url.origin}${url.pathname}`;
}

const maxModels = 256;
const maxModelIdBytes = 1024;
const maxLimit = 2 ** 32 - 1;

function validModelId(id) {
  return typeof id === "string" && id.length > 0 && id.trim() === id && !/[\u0000-\u001f\u007f]/.test(id) && encoder.encode(id).length <= maxModelIdBytes;
}

function modelEntry(model, where) {
  if (!isPlainObject(model)) throw new TypeError(`${where} must be an object`);
  const entry = {};
  for (const [field, value] of Object.entries(model)) {
    const name = modelFields[field];
    if (name === undefined) throw new TypeError(`${where} has unknown field ${field}`);
    if (field === "contextWindow" || field === "maxOutputTokens") {
      if (!(Number.isInteger(value) && value > 0 && value <= maxLimit)) throw new TypeError(`${where}.${field} must be a positive integer`);
    } else if (field === "outputLimitField") {
      if (!outputLimitFields.has(value)) throw new TypeError(`${where}.outputLimitField must be "max_tokens" or "max_completion_tokens"`);
    } else if (field === "request") {
      if (!isPlainObject(value)) throw new TypeError(`${where}.request must be an object of request fields`);
    } else if (field === "reasoningEfforts") {
      if (!isPlainObject(value) || !Object.values(value).every(isPlainObject)) {
        throw new TypeError(`${where}.reasoningEfforts must map each effort level to an object of request fields`);
      }
    } else if (typeof value !== "boolean") {
      throw new TypeError(`${where}.${field} must be a boolean`);
    }
    entry[name] = value;
  }
  if (model.contextWindow !== undefined && model.maxOutputTokens !== undefined && model.maxOutputTokens >= model.contextWindow) {
    throw new RangeError(`${where}.maxOutputTokens must be less than contextWindow`);
  }
  return entry;
}

function modelMetadata(models) {
  if (!isPlainObject(models)) throw new TypeError("provider.models must be an object keyed by model id");
  const entries = Object.entries(models);
  if (entries.length > maxModels) throw new RangeError(`provider.models lists more than ${maxModels} models`);
  const metadata = {};
  for (const [id, model] of entries) {
    if (!validModelId(id)) throw new TypeError(`provider.models has an invalid model id "${id}"`);
    metadata[id] = modelEntry(model, `provider.models["${id}"]`);
  }
  return metadata;
}

function helperModel(value, field) {
  if (value === undefined) return {};
  if (!validModelId(value)) throw new TypeError(`provider.${field} must be a model id`);
  return { [field === "titleModel" ? "title_model" : "vision_model"]: value };
}

export function customProviderDefinition(provider) {
  if (!isPlainObject(provider)) throw new TypeError("a custom provider must be an object { name, baseUrl, models? }");
  for (const field of Object.keys(provider)) {
    if (!providerFields.has(field)) throw new TypeError(`a custom provider has unknown field ${field}`);
  }
  const { name, baseUrl, models, modelDefaults, titleModel, visionModel } = provider;
  if (typeof name !== "string" || !namePattern.test(name) || reservedNames.has(name.toLowerCase())) {
    throw new TypeError("provider.name must be a letter followed by letters, digits, _ or -, at most 64 characters, and not gateway, google, codex or grok");
  }
  const chatUrl = chatUrlOf(baseUrl);
  const definition = {
    protocol: "openai-chat-completions",
    base_url: baseUrl,
    auth: { type: "none" },
    ...helperModel(titleModel, "titleModel"),
    ...helperModel(visionModel, "visionModel"),
    ...(modelDefaults === undefined ? {} : { model_defaults: modelEntry(modelDefaults, "provider.modelDefaults") }),
    ...(models === undefined ? {} : { model_metadata: modelMetadata(models) }),
  };
  return { name, chatUrl, json: JSON.stringify({ [name]: definition }) };
}

export function customProviderSpec({ name, chatUrl }, sessionId) {
  return {
    provider: name,
    matches: (endpoint) => endpoint === chatUrl,
    sessionId: () => sessionId(),
    normalize(value) {
      if (!isPlainObject(value)) throw new TypeError("credentials() must return { apiKey } for a custom provider");
      return { accessToken: tokenString(value.apiKey, "apiKey", true, `provider "${name}"`) };
    },
    authorize(headers, _endpoint, credentials) {
      headers.set("authorization", `Bearer ${credentials.accessToken}`);
    },
  };
}
