export class LineQueue {
  private queued: string[] = [];
  private waiting: Array<(line: string) => void> = [];

  push(line: string): void {
    const read = this.waiting.shift();
    if (read) read(line);
    else this.queued.push(line);
  }

  next(timeoutMs: number, onTimeout: () => Error): Promise<string> {
    const line = this.queued.shift();
    if (line !== undefined) return Promise.resolve(line);
    return new Promise<string>((resolve, reject) => {
      const read = (arrived: string) => {
        clearTimeout(timer);
        resolve(arrived);
      };
      const timer = setTimeout(() => {
        const at = this.waiting.indexOf(read);
        if (at >= 0) this.waiting.splice(at, 1);
        reject(onTimeout());
      }, timeoutMs);
      this.waiting.push(read);
    });
  }

  drain(): string[] {
    return this.queued.splice(0);
  }
}
