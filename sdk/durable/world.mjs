
const durabilityTag = Symbol.for("libfx.durability");
const writeUiInOrder = Symbol.for("libfx.durability.writeUiInOrder");

const maxTimerDelayMs = 2 ** 31 - 1;

export function world(source, options = {}) {
  const owned = typeof source === "function";
  if (!owned && !(source && typeof source === "object")) throw new TypeError("world() takes a World or a function that creates one");
  if (!options || typeof options !== "object" || Array.isArray(options)) throw new TypeError("world() options must be an object");
  const { name = "world", store = name, livenessKnown = false, queueLeases = false, runInRequest = queueLeases, waitUntil, queueDurable = false, pollMs, leaseMs, maxDurationMs, reserveMs, alive, holderInfo, gatewayKey } = options;
  if (typeof name !== "string" || name.length === 0) throw new TypeError("world() name must be a non-empty string");
  if (typeof store !== "string" || store.length === 0) throw new TypeError(`${name}() store must be a non-empty string`);
  for (const [key, value] of Object.entries({ livenessKnown, queueLeases, runInRequest, queueDurable })) {
    if (typeof value !== "boolean") throw new TypeError(`${name}() ${key} must be a boolean`);
  }
  if (pollMs !== undefined && !(Number.isSafeInteger(pollMs) && pollMs > 0)) throw new TypeError(`${name}() pollMs must be a positive integer`);
  if (leaseMs !== undefined && !(Number.isSafeInteger(leaseMs) && leaseMs >= 1000)) throw new TypeError(`${name}() leaseMs must be an integer of at least 1000`);
  for (const [key, value] of Object.entries({ maxDurationMs, reserveMs })) {
    if (value !== undefined && !(Number.isSafeInteger(value) && value >= 0)) throw new TypeError(`${name}() ${key} must be a non-negative integer`);
  }
  for (const [key, value] of Object.entries({ pollMs, leaseMs, maxDurationMs })) {
    if (value > maxTimerDelayMs) throw new TypeError(`${name}() ${key} must be at most ${maxTimerDelayMs}`);
  }
  for (const [key, value] of Object.entries({ alive, holderInfo, gatewayKey, waitUntil })) {
    if (value !== undefined && typeof value !== "function") throw new TypeError(`${name}() ${key} must be a function`);
  }
  const inOrder = options[writeUiInOrder];
  if (inOrder !== undefined && typeof inOrder !== "boolean") throw new TypeError(`${name}() writeUiInOrder must be a boolean`);
  if (livenessKnown && !alive) throw new TypeError(`${name}() livenessKnown needs alive()`);
  if (runInRequest && !queueLeases) throw new TypeError(`${name}() runInRequest needs queueLeases`);
  return {
    [durabilityTag]: true,
    name,
    store,
    world: owned ? source : () => source,
    owned,
    livenessKnown,
    queueLeases,
    runInRequest,
    queueDurable,
    ...(inOrder === true ? { [writeUiInOrder]: true } : {}),
    ...(pollMs === undefined ? {} : { pollMs }),
    ...(leaseMs === undefined ? {} : { leaseMs }),
    ...(maxDurationMs === undefined ? {} : { maxDurationMs }),
    ...(reserveMs === undefined ? {} : { reserveMs }),
    ...(alive === undefined ? {} : { alive }),
    ...(holderInfo === undefined ? {} : { holderInfo }),
    ...(gatewayKey === undefined ? {} : { gatewayKey }),
    ...(waitUntil === undefined ? {} : { waitUntil }),
  };
}
