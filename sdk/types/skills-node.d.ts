import type { FxAgentTool } from "./libfx.cjs";
import type { SkillRecord, SkillResource } from "./skills.js";

export { createSkillsAdapter } from "./skills.js";
export type { SkillRecord, SkillResource, SkillsAdapter } from "./skills.js";

export interface LoadSkillFileOptions {
  readFile?: (path: string, encoding: "utf8") => string | Promise<string>;
  resources?: readonly SkillResource[];
  tools?: readonly FxAgentTool[];
}

export interface LoadedSkill extends SkillRecord {
  description: string;
  resources: readonly SkillResource[];
  tools: readonly FxAgentTool[];
}

export declare function loadSkillFile(path: string, options?: LoadSkillFileOptions): Promise<LoadedSkill>;
