
export function untilStopped(pending: Set<() => void>, reply: Promise<Response>, why: string): Promise<Response> {
  let end!: () => void;
  const ended = new Promise<Response>((resolve) => (end = () => resolve(new Response(why, { status: 503 }))));
  pending.add(end);
  const done = () => { pending.delete(end); };
  reply.then(done, done);
  return Promise.race([reply, ended]);
}

export function endPending(pending: Set<() => void>) {
  for (const end of [...pending]) end();
  pending.clear();
}
