import type { Durability } from "./libfx.cjs";

export type { Durability } from "./libfx.cjs";

export interface World {
  readonly specVersion?: number;
  readonly events: {
    create(runId: string, data: unknown, params?: unknown): unknown;
    list(params: unknown): unknown;
  };
  readonly streams: {
    write(runId: string, name: string, chunk: string | Uint8Array): unknown;
    writeMulti?(runId: string, name: string, chunks: string[]): unknown;
    get(runId: string, name: string, startIndex?: number): unknown;
    getChunks(runId: string, name: string, options?: { limit?: number; cursor?: string }): unknown;
    getInfo(runId: string, name: string): unknown;
  };
  queue(queueName: string, message: unknown, options?: unknown): unknown;
  createQueueHandler(prefix: string, handler: (message: unknown, meta: any) => Promise<unknown>): (request: Request) => Promise<Response>;
  registerHandler?(prefix: string, handler: (request: Request) => Promise<Response>): unknown;
  getRuntimeDeadline?(): unknown;
  getDeploymentId?(): unknown;
  createRunId?(options?: Readonly<Record<string, unknown>>): string;
  start?(): unknown;
  close?(): unknown;
}

export type WorldLease = Readonly<Record<string, unknown>>;

export type WorldSource = World | (() => World | Promise<World>);

export type WorldOptions = {
  name?: string;
  store?: string;
  queueDurable?: boolean;
  pollMs?: number;
  queueLeases?: boolean;
  runInRequest?: boolean;
  waitUntil?(work: Promise<void>): void;
  leaseMs?: number;
  maxDurationMs?: number;
  reserveMs?: number;
  holderInfo?(): Record<string, unknown>;
  gatewayKey?(): string | Promise<string>;
} & (
  | {
    livenessKnown: true;
    alive(lease: WorldLease): boolean | null;
  }
  | {
    livenessKnown?: false;
    alive?(lease: WorldLease): boolean | null;
  }
);

export declare function world(source: WorldSource, options?: WorldOptions): Durability;
