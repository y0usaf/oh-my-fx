import { type ChildProcess, spawnSync } from "node:child_process";
import { createReadStream, existsSync, readFileSync, watch } from "node:fs";

export function childExited(child: ChildProcess): Promise<boolean> {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve(true);
  return new Promise((resolve) => child.once("exit", () => resolve(true)));
}

export function makeFifo(path: string): void {
  const made = spawnSync("mkfifo", [path]);
  if (made.status !== 0) throw new Error(`mkfifo ${path} failed: ${made.stderr.toString()}`);
}

export function untilWritersGone(fifo: string): Promise<boolean> {
  return new Promise((resolve, reject) => {
    const reader = createReadStream(fifo);
    reader.on("data", () => {});
    reader.on("end", () => resolve(true));
    reader.on("error", reject);
  });
}

export function untilChange(dir: string, ready: () => boolean): Promise<void> {
  return new Promise((resolve, reject) => {
    const watcher = watch(dir, () => {
      if (ready()) done();
    });
    watcher.on("error", reject);
    const done = () => {
      watcher.close();
      resolve();
    };
    if (ready()) done();
  });
}

export function pidWritten(path: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").endsWith("\n");
}
