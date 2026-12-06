import type { FxAgentHostTool } from "./libfx.cjs";

export interface McpClient {
  listTools(params?: { cursor: string }): unknown;
  callTool(params: { name: string; arguments?: unknown; _meta?: { "libfx/correlationId": string } }, resultSchema?: unknown, options?: { signal?: AbortSignal }): unknown;
  getServerVersion?(): { name?: string } | undefined;
  readResource?(params: { uri: string }): unknown;
  getPrompt?(params: { name: string; arguments?: Record<string, string> }): unknown;
  close?(): unknown;
}

export interface McpAdapterOptions {
  serverName?: string;
  propagateCorrelation?: boolean;
  prefix?: string;
  resources?: readonly string[];
  prompts?: readonly (string | { name: string; arguments?: Record<string, string> })[];
}

export interface McpAdapter {
  tools: FxAgentHostTool[];
  instructions: string;
  close(): Promise<void>;
}

export declare function createMcpAdapter(client: McpClient, options?: McpAdapterOptions): Promise<McpAdapter>;
