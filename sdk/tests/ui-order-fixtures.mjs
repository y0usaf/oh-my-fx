import fsp from "node:fs/promises";
import { sep } from "node:path";

const chunkFolder = `${sep}streams${sep}chunks${sep}`;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export function slowChunkWrites(delayOf) {
  const real = fsp.writeFile;
  const delayed = [];
  fsp.writeFile = async function writeFile(file, data, ...rest) {
    if (String(file).includes(chunkFolder)) {
      const ms = delayOf(Buffer.from(data).toString("utf8"));
      if (ms > 0) {
        delayed.push(ms);
        await sleep(ms);
      }
    }
    return real.call(this, file, data, ...rest);
  };
  return {
    delayed,
    restore() {
      fsp.writeFile = real;
    },
  };
}

export function watchStreamWrites(durability, listen) {
  const worldOf = durability.world;
  const bound = (target, key) => {
    const value = Reflect.get(target, key);
    return typeof value === "function" ? value.bind(target) : value;
  };
  const watch = (target, call) => (runId, name, chunks) => {
    const lines = (call === "write" ? [chunks] : chunks).filter((chunk) => typeof chunk === "string");
    const reported = lines.length > 0;
    if (reported) listen({ op: "issue", call, chunks: lines });
    const done = target[call](runId, name, chunks);
    if (reported) Promise.resolve(done).then(() => listen({ op: "return", call }), () => listen({ op: "return", call }));
    return done;
  };
  return {
    ...durability,
    async world() {
      const world = await worldOf();
      const streams = new Proxy(world.streams, {
        get(target, key) {
          if (key === "write" || (key === "writeMulti" && typeof target.writeMulti === "function")) return watch(target, key);
          return bound(target, key);
        },
      });
      return new Proxy(world, { get: (target, key) => (key === "streams" ? streams : bound(target, key)) });
    },
  };
}

export const burstWord = (index) => `u${String(index).padStart(2, "0")}`;

const encoder = new TextEncoder();

function burstTurn(body) {
  const queue = [];
  let wake = null;
  let finished = false;
  const result = body((event) => { queue.push(event); wake?.(); }).finally(() => { finished = true; wake?.(); });
  void result.catch(() => {});
  return {
    result,
    steer: async () => {},
    cancel() {},
    async *[Symbol.asyncIterator]() {
      for (;;) {
        while (queue.length) yield queue.shift();
        if (finished) return;
        await new Promise((resolve) => { wake = resolve; });
        wake = null;
      }
    },
  };
}

export function burstHarness({ waves, gapMs = 0 }) {
  return () => ({
    async open({ store }) {
      await store.load();
      let key = 0;
      const append = (record, marks) => store.append({ idempotencyKey: `burst:${key++}`, data: encoder.encode(JSON.stringify(record)), marks });
      return {
        prompt(_input, { turnId }) {
          const started = append({ turnId, start: true }, [{ start: turnId }]);
          return burstTurn(async (push) => {
            await started;
            let next = 0;
            for (const [wave, count] of waves.entries()) {
              if (wave > 0) await sleep(gapMs);
              for (let n = 0; n < count; n += 1) push({ type: "text_delta", delta: `${burstWord(next++)} ` });
            }
            await append({ turnId, end: true }, [{ end: true }]);
            return { stopReason: "end_turn" };
          });
        },
        resume() { throw new Error("a burst turn has nothing to resume"); },
        get openTurn() { return null; },
        settled: async () => {},
        saveCheckpoint: async () => {},
        exportCheckpoint: async () => encoder.encode("[]"),
        close: async () => {},
      };
    },
  });
}
