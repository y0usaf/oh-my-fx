import type { FxAgentTool } from "./libfx.cjs";

export interface SkillResource {
  uri: string;
  text: string;
}

export interface SkillRecord {
  name: string;
  instructions: string;
  description?: string;
  resources?: readonly SkillResource[];
  tools?: readonly FxAgentTool[];
}

export interface SkillsAdapter {
  instructions: string;
  tools: FxAgentTool[];
}

export declare function createSkillsAdapter(records: readonly SkillRecord[]): SkillsAdapter;
