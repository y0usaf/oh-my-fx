import { appendFileSync } from "node:fs";
import { test as bunTest } from "bun:test";

export { describe, expect } from "bun:test";

type Register = (name: string, ...rest: any[]) => void;

export function testPart(name: string, parts: number): number {
  let hash = 0x811c9dc5;
  for (const byte of new TextEncoder().encode(name)) {
    hash = Math.imul(hash ^ byte, 0x01000193) >>> 0;
  }
  return (hash % parts) + 1;
}

export function parsePart(raw: string | undefined): { part: number; parts: number } | undefined {
  if (raw === undefined || raw === "") return undefined;
  const match = /^([1-9][0-9]*)\/([1-9][0-9]*)$/.exec(raw);
  const part = match ? Number(match[1]) : NaN;
  const parts = match ? Number(match[2]) : NaN;
  if (!Number.isSafeInteger(part) || !Number.isSafeInteger(parts) || part > parts) {
    throw new Error(`FX_E2E_PART must be <part>/<parts>, such as 1/2: ${raw}`);
  }
  return { part, parts };
}

const selected = parsePart(process.env.FX_E2E_PART);

const listPath = process.env.FX_E2E_PART_LIST || undefined;

delete process.env.FX_E2E_PART;
delete process.env.FX_E2E_PART_LIST;

function onlyInPart(register: Register): Register {
  return (name, ...rest) => {
    if (selected !== undefined && testPart(name, selected.parts) !== selected.part) return;
    if (listPath !== undefined) {
      appendFileSync(listPath, `${JSON.stringify(name)}\n`);
      bunTest.skip(name, () => {});
      return;
    }
    register(name, ...rest);
  };
}

export const test = Object.assign(onlyInPart(bunTest as Register), {
  skipIf: (condition: boolean) => onlyInPart(bunTest.skipIf(condition) as Register),
});
