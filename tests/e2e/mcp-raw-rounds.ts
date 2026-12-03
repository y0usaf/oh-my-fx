
import { expect } from "bun:test";
import { existsSync, readFileSync } from "node:fs";

export const RAW_KEYS = ['"\\u0061b"', '"caf\\u00e9 \\ud83d\\ude00 é 😀"', '"q\\"u\\\\o\\/te"'];
export const RAW_STATE = '"{\\"b\\": 1,  \\"a\\":[2 , 3]}\\t \\u0061 é \\ud83d\\ude00 \\n  "';

export const rawForm = (field: string, extra?: { in: "params" | "request"; value: string }) =>
  `{"method":"elicitation/create","params":{"message":"Question ${field}","requestedSchema":{"type":"object","properties":{"${field}":{"type":"boolean"}},"required":["${field}"],"additionalProperties":false}${extra?.in === "params" ? `,"x":${extra.value}` : ""}}${extra?.in === "request" ? `,"x":${extra.value}` : ""}}`;

export const rawRequests = (keys: string[], extra?: { in: "params" | "request"; value: string }) =>
  `{${keys.map((key, index) => `${key}:${rawForm(`f${index + 1}`, extra)}`).join(",")}}`;

export const nested = (depth: number) => `${"[".repeat(depth)}0${"]".repeat(depth)}`;
export const longString = (bytes: number) => `"${"s".repeat(bytes)}"`;
export const longNumber = (digits: number) => "1".repeat(digits);
export const escapedString = (plain: number, escape: string, escapes: number) => `"${"s".repeat(plain)}${escape.repeat(escapes)}"`;
export const arrayOf = (items: number) => `[${Array.from({ length: items }, () => "0").join(",")}]`;
export const objectOf = (members: number, distinct = members) =>
  `{${Array.from({ length: members }, (_, index) => `"k${index % distinct}":0`).join(",")}}`;

export const RAW_ANSWER = {
  accept: (field: string) => `{"action":"accept","content":{"${field}":true}}`,
  decline: '{"action":"decline"}',
  cancel: '{"action":"cancel"}',
};

export function rawLinesAt(path: string): string[] {
  return existsSync(path) ? readFileSync(path, "utf8").split("\n").filter(Boolean) : [];
}

export function expectRawRetry(line: string | undefined, keys: string[], answers: string[], state: string | undefined) {
  const responses = `"inputResponses":{${keys.map((key, index) => `${key}:${answers[index]}`).join(",")}}`;
  expect(line, "the retry line").toBeDefined();
  expect(line!.endsWith(state === undefined ? `${responses}}}` : `${responses},"requestState":${state}}}`), line).toBe(true);
}
