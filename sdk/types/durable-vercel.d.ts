import type { Durability } from "./libfx.cjs";

export type { Durability } from "./libfx.cjs";

export interface VercelOptions {
  reserveMs?: number;
  leaseMs?: number;
}

export declare function vercel(options?: VercelOptions): Durability;
