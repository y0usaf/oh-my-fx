import { createDurableAgentFactory, memory } from "./durable.js";
import { createFxEngine as createEngine } from "./engine.js";
import { fxHarness } from "./fx-harness.js";
import { wasmRuntimeFactory } from "./wasm-runtime.js";

export const libfxApiVersion = 3;

export function createFxEngine(options = {}) {
  return createEngine({ ...options, wasm: options.wasm ?? new URL("./fx-core.wasm", import.meta.url).href }, wasmRuntimeFactory());
}

export const createFxAgent = /* @__PURE__ */ createDurableAgentFactory({
  name: "createFxAgent",
  label: "fx agent",
  defaultDurability: async () => memory(),
  harness: /* @__PURE__ */ fxHarness({ createEngine: createFxEngine }),
});
