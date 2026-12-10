// Not in CI (it waits a minute per case): with a Redis, an object with nothing to do keeps no
// connection and no timer, so local workerd evicts it (after 10 s; Cloudflare after 70–140 s).
//
//   KOZO_TEST_REDIS_URL=redis://127.0.0.1:6379 node test/eviction.mjs
//
// Two cases, each on a fresh `wrangler dev`: (1) one write, then nothing; (2) an event stream
// whose reader starts, then leaves (one write tells the stream it is gone). Then 60 s without a
// request, watching Redis' CLIENT LIST only; then one request, which finds a new object if
// the old one was evicted (`constructed` of /__test/memory, test-entry.ts).
import { createConnection } from 'node:net';
import { Client, startWorker } from './harness.mjs';

const REDIS = process.env.KOZO_TEST_REDIS_URL;
if (!REDIS) throw new Error('KOZO_TEST_REDIS_URL names a Redis');

/** The Kozo connections Redis has: `index` for the client's, the reader's by its name. */
async function connections() {
  const u = new URL(REDIS);
  const sock = createConnection({ host: u.hostname, port: Number(u.port || 6379) });
  const cmd = a => `*${a.length}\r\n` + a.map(x => `$${Buffer.byteLength(x)}\r\n${x}\r\n`).join('');
  const auth = u.password ? cmd(['AUTH', ...(u.username ? [u.username] : []), decodeURIComponent(u.password)]) : '';
  sock.write(auth + cmd(['CLIENT', 'LIST']));
  let text = '';
  for await (const chunk of sock) {
    text += chunk;
    const at = text.lastIndexOf('$');
    const m = /\$(\d+)\r\n/.exec(text.slice(at));
    if (m && text.length >= at + m[0].length + Number(m[1]) + 2) break;
  }
  sock.destroy();
  return text.split('\n').filter(l => l.includes('addr=') && !l.includes('cmd=client|list'))
    .map(l => /name=(\S+)/.exec(l)?.[1] ?? 'index');
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function run(name, before) {
  const w = await startWorker({ vars: { KOZO_PASSWORD: 'pw', KOZO_PUBLIC_URL: 'http://localhost', KOZO_REDIS_URL: REDIS } });
  try {
    const c = new Client(w.base);
    await c.json('POST', '/auth/password', { password: 'pw' });
    const ws = `/api/v1/workspaces/${(await c.json('POST', '/api/v1/workspaces', { name })).workspace.id}`;
    await before(c, ws);
    await c.json('PUT', `${ws}/doc`, { path: 'last.md', content: 'the last request\n' });
    const constructed = (await c.json('GET', '/__test/memory')).constructed;
    const t0 = Date.now();
    const seen = [];
    while (Date.now() - t0 < 60_000) {
      seen.push(`${Math.round((Date.now() - t0) / 1000)}s ${JSON.stringify(await connections())}`);
      await sleep(5000);
    }
    const after = (await c.json('GET', '/__test/memory')).constructed;
    console.log(`${name}: Redis connections after the last request: ${seen.join(', ')}`);
    console.log(`${name}: objects made ${constructed} -> ${after}: ${after > constructed ? 'evicted' : 'NOT evicted'}`);
  } finally {
    await w.stop();
  }
}

await run('a write, then nothing', async () => {});
await run('a listener that leaves', async (c, ws) => {
  const ev = await c.request('GET', `${ws}/events`, { headers: { accept: 'text/event-stream' } });
  while (!(await connections()).some(n => n.startsWith('kozo-relay-'))) await sleep(100);
  console.log(`a listener that leaves: listening, Redis ${JSON.stringify(await connections())}`);
  await ev.body.cancel();
});
