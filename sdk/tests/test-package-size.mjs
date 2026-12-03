#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { mkdtemp, readdir, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";
import { nativeDirArgument, nativeTarballs } from "./native-package.mjs";
import { judgePackageSizes } from "./package-size-rules.mjs";

const usage = "usage: test-package-size.mjs <libfx.tgz> --native-dir <dir> [--print] [--event <name>] [--base <base.json>] [--growth-label] [--changed-files <file>] [--sizes-out <file>]";
const tarball = resolve(process.argv[2] ?? "");
const nativeDir = nativeDirArgument();
assert.ok(nativeDir, usage);
function optionValue(flag) {
  const index = process.argv.indexOf(flag);
  if (index < 0) return null;
  const value = process.argv[index + 1];
  assert.ok(value && !value.startsWith("--"), `${flag} needs a value; ${usage}`);
  return value;
}
const event = optionValue("--event") ?? "push";
const basePath = optionValue("--base");
const changedFilesPath = optionValue("--changed-files");
const sizesOutPath = optionValue("--sizes-out");
const growthLabel = process.argv.includes("--growth-label");
const ceilings = JSON.parse(await readFile(new URL("./package-size-ceilings.json", import.meta.url), "utf8"));
let base = null;
if (basePath !== null) {
  base = JSON.parse(await readFile(basePath, "utf8"));
  assert.ok(/^[0-9a-f]{40}$/.test(base.commit) && typeof base.exact === "boolean" && base.sizes && typeof base.sizes === "object", `${basePath} is not {commit, exact, sizes}`);
}
let changedFiles = null;
if (changedFilesPath !== null) {
  changedFiles = [];
  for (const line of (await readFile(changedFilesPath, "utf8")).split("\n")) {
    if (line === "") continue;
    const [status, path] = line.split("\t");
    assert.ok(status && path, `${changedFilesPath} has a line that is not "<status>\\t<path>": ${line}`);
    changedFiles.push({ status, path });
  }
}
const fullKernelOnly = [
  { text: "Blocked by the content filter. Change your request and send it again.", source: "src/acp/prompt.zig" },
  { text: "Steering prompt text exceeds the 64 KiB limit", source: "src/acp/server.zig" },
  { text: "cwd must name an existing directory", source: "src/acp/workspace_binding.zig" },
];
for (const { text, source } of fullKernelOnly) {
  const code = await readFile(new URL(`../../${source}`, import.meta.url), "utf8");
  assert.ok(code.includes(text), `${source} no longer contains "${text}"; use other text that only the full kernel uses`);
}
const withFullKernel = [];
function zigLibDirectory() {
  const env = spawnSync("zig", ["env"], { encoding: "utf8" });
  assert.ok(!env.error, `zig env could not run (${env.error?.message}); the TLS marker check reads Zig's standard library, so put zig on PATH`);
  assert.equal(env.status, 0, `zig env failed: ${env.stderr}`);
  const match = /\.lib_dir = "([^"]+)"/.exec(env.stdout);
  assert.ok(match, `zig env printed no lib_dir: ${env.stdout}`);
  return match[1];
}
const repoRoot = fileURLToPath(new URL("../../", import.meta.url));
const leftOutOfLibfx = [
  { text: "Mcp-Session-Id", source: resolve(repoRoot, "src/mcp/protocol/http_headers.zig") },
  { text: "c hs traffic", source: join(zigLibDirectory(), "std/crypto/tls/Client.zig") },
];
for (const { text, source } of leftOutOfLibfx) {
  const code = await readFile(source, "utf8");
  assert.ok(code.includes(text), `${source} no longer contains "${text}"; use other text from that area`);
}
const withLeftOut = [];
const nativeFeatureTexts = [
  { text: "the login shell could not start", source: "src/core/terminal/shell_snapshot.zig" },
  { text: "UnsupportedTerminalSchema", source: "src/core/terminal/store.zig" },
  { text: "Runtime context: your subagents. Each keeps its own conversation until you close it.", source: "src/core/subagent/tool_host.zig" },
  { text: "Skills provide task instructions. Use named skills and clearly matching skills before substantive work.", source: "src/core/skills/skill_runtime.zig" },
  { text: "UnsupportedIndex", source: "src/core/workspace/capture_store.zig" },
  { text: "fx did not run this command: the shell startup files changed after it was approved. Request it again to ask for approval.", source: "src/core/execution/command_runner.zig" },
  { text: "--decorate=short", source: "src/core/shell_command/command_effect.zig" },
];
for (const { text, source } of nativeFeatureTexts) {
  const code = await readFile(new URL(`../../${source}`, import.meta.url), "utf8");
  assert.ok(code.includes(text), `${source} no longer contains "${text}"; use other text from that area`);
}
const withNativeFeatures = [];

async function unpackedBytes(dir) {
  let total = 0;
  for (const entry of await readdir(dir, { recursive: true, withFileTypes: true })) {
    if (entry.isFile()) total += (await stat(join(entry.parentPath, entry.name))).size;
  }
  return total;
}

async function measurePackage(path) {
  const dir = await mkdtemp(resolve(tmpdir(), "libfx-size-"));
  const untar = spawnSync("tar", ["-xzf", path, "-C", dir, "--strip-components=1"]);
  assert.equal(untar.status, 0, String(untar.stderr));
  return { dir, packed: (await stat(path)).size, unpacked: await unpackedBytes(dir) };
}

const measured = {};
const libfx = await measurePackage(tarball);
try {
  measured.libfx = { packed: libfx.packed, unpacked: libfx.unpacked };
  for (const file of ["fx-core.wasm", "fx-term.wasm"]) measured[file] = { bytes: (await stat(join(libfx.dir, file))).size };
  for (const file of ["engine.js", "wasm-runtime.js", "fx-sdk.js"]) {
    measured[file] = { gzip: gzipSync(await readFile(join(libfx.dir, file)), { level: 9 }).length };
  }
  const coreWasm = await readFile(join(libfx.dir, "fx-core.wasm"));
  for (const { text } of fullKernelOnly) if (coreWasm.includes(text)) withFullKernel.push(`fx-core.wasm: "${text}"`);
  for (const { text } of leftOutOfLibfx) if (coreWasm.includes(text)) withLeftOut.push(`fx-core.wasm: "${text}"`);
  for (const { text } of nativeFeatureTexts) if (coreWasm.includes(text)) withNativeFeatures.push(`fx-core.wasm: "${text}"`);
} finally {
  await rm(libfx.dir, { recursive: true, force: true });
}
function frameRecordSetups(addon, packageName) {
  let count = 0;
  if (packageName.includes("arm64")) {
    for (let i = 0; i + 4 <= addon.length; i += 4) if (((addon.readUInt32LE(i) & 0xffc003ff) >>> 0) === 0x910003fd) count++;
  } else {
    const setup = Buffer.from([0x55, 0x48, 0x89, 0xe5]);
    for (let i = addon.indexOf(setup); i !== -1; i = addon.indexOf(setup, i + 1)) count++;
  }
  return count;
}
const miscompiled = [];
const toolSource = await readFile(new URL("../../src/builtins/tools.zig", import.meta.url), "utf8");
const toolDescriptions = [
  "Fetch a public http(s) URL the user named and return its text",
  "Run a shell command. Each call starts a new shell",
  "Read more of a truncated tool result by its handle",
];
for (const text of toolDescriptions) {
  assert.ok(toolSource.includes(text), `src/builtins/tools.zig no longer contains "${text}"; use another built-in tool's description`);
}
const withTools = [];
const withTrace = [];
for (const [name, path] of Object.entries(nativeTarballs(nativeDir))) {
  const platform = await measurePackage(path);
  measured[name] = { packed: platform.packed, unpacked: platform.unpacked };
  const addon = await readFile(join(platform.dir, "libfx.node"));
  for (const section of ["eh_frame", "__unwind_info"]) if (addon.includes(section)) miscompiled.push(`${name}: has ${section}`);
  const frames = frameRecordSetups(addon, name);
  if (frames < 1000) miscompiled.push(`${name}: only ${frames} functions set up a frame record`);
  for (const text of toolDescriptions) if (addon.includes(text)) withTools.push(`${name}: "${text}"`);
  for (const { text } of fullKernelOnly) if (addon.includes(text)) withFullKernel.push(`${name}: "${text}"`);
  for (const { text } of leftOutOfLibfx) if (addon.includes(text)) withLeftOut.push(`${name}: "${text}"`);
  for (const { text } of nativeFeatureTexts) if (addon.includes(text)) withNativeFeatures.push(`${name}: "${text}"`);
  if (addon.includes("FX_TRACE_SCOPES")) withTrace.push(name);
  await rm(platform.dir, { recursive: true, force: true });
}
assert.deepEqual(miscompiled, [], `a native addon was built with the wrong code generation settings; see addNapiArtifact in build.zig:\n${miscompiled.join("\n")}`);
assert.deepEqual(withTrace, [], `a native addon contains the trace log's environment settings; build it with trace_log false:\n${withTrace.join("\n")}`);
assert.deepEqual(withTools, [], `a native addon contains fx's built-in tools; build it with builtin_tools false:\n${withTools.join("\n")}`);
assert.deepEqual(withFullKernel, [], `libfx holds code that only the full ACP kernel runs; build it with libfx_kernel true:\n${withFullKernel.join("\n")}`);
assert.deepEqual(withLeftOut, [], `libfx holds fx's own MCP engine or TLS client, which it never runs; gate them on the libfx kernel:\n${withLeftOut.join("\n")}`);
assert.deepEqual(withNativeFeatures, [], `libfx holds fx's own native features, which it never runs; gate them on the libfx kernel:\n${withNativeFeatures.join("\n")}`);

if (process.argv.includes("--print")) {
  console.log(JSON.stringify(measured, null, 2));
  process.exit(0);
}

if (sizesOutPath !== null) await writeFile(sizesOutPath, `${JSON.stringify(measured, null, 2)}\n`);

const { lines, warnings, failures } = judgePackageSizes({ measured, ceilings, base, event, growthLabel, changedFiles });
for (const line of lines) console.log(line);
for (const warning of warnings) console.log(`::warning::${warning}`);
for (const failure of failures) console.log(`::error::${failure}`);
assert.deepEqual(failures, [], `the package sizes broke a rule in package-size-rules.mjs:\n${failures.join("\n")}`);
console.log(`Package sizes passed: ${Object.keys(measured).length} files and packages within their ceilings and growth limits, every native addon has the expected code generation settings, and none contains fx's built-in tools`);
