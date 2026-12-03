#!/usr/bin/env node
import { readFileSync } from "node:fs";
import {
  ELF_SECTION_TYPE_SYMTAB,
  ELF_SYMBOL_TYPE_FUNC,
  readNamedSections,
  readString,
  requireElf64,
  requireSectionInFile,
  symbols,
} from "../scripts/elf64.mjs";

const leftOut = [
  "acp.mcp_servers.Preparation.deinit",
  "acp.mcp_servers.Preparation.takeHost",
  "core.mcp_host.host.Host.destroy",
  "core.mcp_host.runtime.retiring",
  "core.subagent.tool_host.Runtime.closeTree",
  "core.subagent.tool_host.Runtime.interruptApprovalWaits",
  "core.subagent.tool_host.Runtime.quiet",
  "core.subagent.managed_owner.Owner.closeTree",
  "core.subagent.managed_owner.Owner.interruptApprovalWaits",
  "core.tooling.toolbox.isAdvertised",
  "core.tooling.toolbox.lookupOf",
  "core.tooling.toolbox.skillNamed",
  "core.tooling.toolbox.runs",
  "core.tooling.toolbox.runArguments",
  "core.tooling.toolbox.carriedCall",
  "core.tooling.toolbox.shownBuiltinRun",
  "core.tooling.tool_presentation.toolboxStreamedAction",
  "core.agent.runtime.tool_presentation.toolboxBuiltinRunRow",
  "core.agent.runtime.orchestrator.toolboxRunSubject",
  "core.agent.runtime.orchestrator.toolboxSubject",
  "core.agent.runtime.agent.Agent.restoreToolboxMenu",
  "core.skills.skill_runtime.writeDescriptionsShortened",
  "core.skills.skill_runtime.discoveryWarningMarker",
  "core.skills.skill_runtime.skillListBudget",
  "core.skills.skill_runtime.writeListShortened",
];

const paths = process.argv.slice(2);
if (paths.length === 0) {
  console.error("usage: test-left-out-symbols.mjs <libfx.node built with -Dlibfx-symbols=true> ...");
  process.exit(2);
}

const required = [".symtab", ".debug_str"];

function functionNames(bytes, symtab, sections) {
  if (symtab.type !== ELF_SECTION_TYPE_SYMTAB) throw new Error("has a .symtab section that is not a symbol table");
  const strtab = sections[symtab.link];
  if (!strtab) throw new Error("its .symtab has no linked string table");
  requireSectionInFile(bytes, symtab, ".symtab");
  requireSectionInFile(bytes, strtab, "its string table");
  const names = new Set();
  for (const symbol of symbols(bytes, symtab)) {
    if (symbol.type === ELF_SYMBOL_TYPE_FUNC) names.add(readString(bytes, strtab, symbol.nameOffset, "a symbol name"));
  }
  names.delete("");
  if (names.size === 0) throw new Error("has no function names in its .symtab section (build with -Dlibfx-symbols=true)");
  return names;
}

function endsAString(table, name) {
  return table.includes(Buffer.from(`${name}\0`));
}

function check(bytes) {
  requireElf64(bytes);
  const sections = readNamedSections(bytes);
  const missing = required.filter((name) => !sections.some((section) => section.name === name));
  if (missing.length > 0) {
    return { refused: missing.map((name) => `has no ${name} section (build with -Dlibfx-symbols=true)`) };
  }
  const named = (name) => sections.find((section) => section.name === name);
  const functions = functionNames(bytes, named(".symtab"), sections);
  const debugStr = named(".debug_str");
  requireSectionInFile(bytes, debugStr, ".debug_str");
  const debugStrings = bytes.subarray(debugStr.offset, debugStr.offset + debugStr.size);
  if (!debugStrings.some((byte) => byte !== 0)) throw new Error("has no strings in its .debug_str section (build with -Dlibfx-symbols=true)");
  return { found: leftOut.filter((name) => functions.has(name) || endsAString(debugStrings, name)) };
}

let failed = false;
for (const path of paths) {
  let bytes;
  try {
    bytes = readFileSync(path);
  } catch (error) {
    console.error(`FAIL ${path} cannot be read: ${error.message}`);
    failed = true;
    continue;
  }
  let result;
  try {
    result = check(bytes);
  } catch (error) {
    result = { refused: [error.message] };
  }
  if (result.refused) {
    for (const reason of result.refused) console.error(`FAIL ${path} ${reason}`);
    failed = true;
  } else if (result.found.length > 0) {
    console.error(`FAIL ${path} names code libfx leaves out: ${result.found.join(", ")}`);
    failed = true;
  } else {
    console.log(`PASS ${path} names none of the ${leftOut.length} functions libfx leaves out`);
  }
}
process.exit(failed ? 1 : 0);
