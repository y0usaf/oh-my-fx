import { createFxTerminal as createWasmTerminal } from "./wasm-terminal.js";

export function createFxTerminal(options = {}) {
  return createWasmTerminal({ ...options, wasm: options.wasm ?? new URL("./fx-term.wasm", import.meta.url).href });
}
