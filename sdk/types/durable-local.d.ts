import type { Durability } from "./libfx.cjs";

export type { Durability } from "./libfx.cjs";

export interface LocalOptions {
  dir?: string;
  maxDurationMs?: number;
  reserveMs?: number;
}

export declare function local(options?: LocalOptions): Durability;
