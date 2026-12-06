import { getVercelOidcToken } from "@vercel/oidc";
import { createWorld } from "@workflow/world-vercel";
import { world } from "./world.mjs";

export function vercel({ reserveMs, leaseMs } = {}) {
  return world(() => createWorld(), {
    name: "vercel",
    gatewayKey: () => getVercelOidcToken(),
    livenessKnown: false,
    queueLeases: leaseMs === undefined,
    waitUntil: (work) => globalThis[Symbol.for("@vercel/request-context")]?.get?.()?.waitUntil?.(work),
    queueDurable: true,
    pollMs: 1000,
    reserveMs,
    leaseMs,
  });
}
