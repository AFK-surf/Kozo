// End-to-end smoke test of Kozo on Workers: the reactor built by scripts/build-workers.sh in
// real workerd (`wrangler dev --env test`, local R2 and Durable Objects), driven over HTTP.
// scripts/smoke-workers.sh runs it; CI runs it on every pull request.
import { Client, fakeGitHub, mp4, sha256, signInWithGitHub, startWorker } from './harness.mjs';

const MiB = 1024 * 1024;
const PART = 8 * MiB; // workers/host/r2-driver.ts PART_BYTES
let failed = false;
const t0 = Date.now();

function ok(message) {
  console.log(`ok   ${((Date.now() - t0) / 1000).toFixed(1).padStart(5)}s  ${message}`);
}
function check(cond, message) {
  if (!cond) throw new Error(message);
}

/** Reads an event stream until `until(text)` holds; returns everything read. */
async function readEvents(body, until, ms = 10_000) {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let text = '';
  const deadline = Date.now() + ms;
  while (!until(text)) {
    const left = deadline - Date.now();
    if (left <= 0) throw new Error(`event stream: nothing matched in ${ms} ms; got ${JSON.stringify(text.slice(-300))}`);
    let timer;
    const next = await Promise.race([reader.read(), new Promise(r => { timer = setTimeout(() => r({ timeout: true }), left); })]);
    clearTimeout(timer);
    if (next.timeout) continue;
    if (next.done) throw new Error(`event stream ended: ${JSON.stringify(text.slice(-300))}`);
    text += decoder.decode(next.value, { stream: true });
  }
  reader.releaseLock();
  return text;
}

// A Redis (CI: required) for the index and the relay of events between the objects.
const REDIS = process.env.KOZO_TEST_REDIS_URL;
const REDIS_REQUIRED = process.env.KOZO_TEST_REDIS_REQUIRED === '1';
if (REDIS_REQUIRED && !REDIS) {
  console.error('FAIL KOZO_TEST_REDIS_REQUIRED=1 without KOZO_TEST_REDIS_URL');
  process.exit(1);
}

/** One command on a connection of its own: the reply's text (a bulk or simple string). */
async function redis(args) {
  const { createConnection } = await import('node:net');
  const u = new URL(REDIS);
  const sock = createConnection({ host: u.hostname, port: Number(u.port || 6379) });
  const parts = [...(u.password ? [['AUTH', ...(u.username ? [u.username] : []), decodeURIComponent(u.password)]] : []), args];
  sock.write(parts.map(a => `*${a.length}\r\n` + a.map(x => `$${Buffer.byteLength(x)}\r\n${x}\r\n`).join('')).join(''));
  let buf = Buffer.alloc(0);
  const replies = [];
  for await (const chunk of sock) {
    buf = Buffer.concat([buf, chunk]);
    while (buf.length) {
      const nl = buf.indexOf('\r\n');
      if (nl < 0) break;
      const line = buf.subarray(0, nl).toString();
      if (line[0] === '$') {
        const n = Number(line.slice(1));
        if (buf.length < nl + 2 + n + 2) break;
        replies.push(buf.subarray(nl + 2, nl + 2 + n).toString());
        buf = buf.subarray(nl + 2 + n + 2);
      } else {
        replies.push(line.slice(1));
        buf = buf.subarray(nl + 2);
      }
    }
    if (replies.length === parts.length) break;
  }
  sock.destroy();
  return replies[replies.length - 1];
}

/** The objects' event readers connected to Redis now (`kozo-relay-<instance>`). */
async function readers() {
  return ((await redis(['CLIENT', 'LIST'])).match(/name=kozo-relay-/g) ?? []).length;
}

async function until(what, ok, ms = 10_000) {
  const deadline = Date.now() + ms;
  while (!(await ok())) {
    if (Date.now() > deadline) throw new Error(`${what}: not within ${ms} ms`);
    await new Promise(r => setTimeout(r, 100));
  }
}

async function main() {
  const gh = await fakeGitHub();
  const w = await startWorker({
    quiet: !process.env.KOZO_SMOKE_VERBOSE,
    vars: {
      KOZO_PUBLIC_URL: 'http://localhost',
      KOZO_GITHUB_CLIENT_ID: 'cid',
      KOZO_GITHUB_CLIENT_SECRET: 'csecret',
      KOZO_GITHUB_AUTHORIZE_URL: `${gh.url}/login/oauth/authorize`,
      KOZO_GITHUB_TOKEN_URL: `${gh.url}/login/oauth/access_token`,
      KOZO_GITHUB_API_URL: `${gh.url}/api`,
      KOZO_PASSWORD: 'correct horse battery',
      ...(REDIS ? { KOZO_REDIS_URL: REDIS } : {}),
    },
  });
  try {
    await walk(w);
    await small(gh);
  } catch (error) {
    failed = true;
    console.error(`FAIL ${error.stack ?? error}`);
    console.error('--- worker output (last 60 lines)');
    console.error(w.lines.slice(-60).join('\n'));
  } finally {
    await w.stop();
    await gh.close();
  }
  if (failed) process.exit(1);
  console.log(`all passed in ${((Date.now() - t0) / 1000).toFixed(1)} s`);
}

/** A second Worker that runs two requests at once: a third answers 503 busy at once and never
 *  reaches the VM; a body without a length is still bounded by the op body limit. */
async function small() {
  // With a Redis whose password is wrong (when there is a Redis): Kozo starts and writes as
  // without one; search answers 503.
  const wrong = REDIS && new URL(REDIS);
  if (wrong) wrong.password = 'not-the-password';
  const w = await startWorker({ quiet: !process.env.KOZO_SMOKE_VERBOSE,
    vars: { KOZO_PASSWORD: 'pw', KOZO_PUBLIC_URL: 'http://localhost', KOZO_MAX_IN_FLIGHT: '2',
      ...(wrong ? { KOZO_REDIS_URL: wrong.href } : {}) } });
  try {
    const c = new Client(w.base);
    await c.json('POST', '/auth/password', { password: 'pw' });
    const ws = (await c.json('POST', '/api/v1/workspaces', { name: 'small' })).workspace.id;
    // Two writes whose bodies are half sent hold both places.
    const releases = [];
    const held = ['a', 'b'].map(name => {
      const payload = new TextEncoder().encode(JSON.stringify({ path: `${name}.md`, content: `# ${name}\n` }));
      let release;
      releases.push(new Promise(r => (release = r)).then(() => undefined));
      const body = new ReadableStream({
        async start(ctl) { ctl.enqueue(payload.slice(0, 8)); await releases.at(-1); ctl.enqueue(payload.slice(8)); ctl.close(); },
      });
      const answer = c.request('PUT', `/api/v1/workspaces/${ws}/doc`, { body,
        headers: { 'content-type': 'application/json', 'content-length': String(payload.length) } });
      return { answer, release: () => release() };
    });
    await new Promise(r => setTimeout(r, 500));
    const t = Date.now();
    const third = await c.request('PUT', `/api/v1/workspaces/${ws}/doc`, { body: { path: 'third.md', content: '# Third\n' } });
    const thirdText = await third.text();
    const ms = Date.now() - t;
    check(third.status === 503 && third.headers.get('retry-after') === '1' && thirdText.includes('"busy"'),
      `a third request at once: ${third.status} ${thirdText}`);
    for (const h of held) h.release();
    for (const h of held) check((await h.answer).status === 200, 'a held write');
    const never = await c.request('GET', `/api/v1/workspaces/${ws}/doc?path=third.md`);
    check(never.status === 404, `the refused write ran: ${never.status}`);
    await never.arrayBuffer();
    // A body without a length is read up to the op body limit (8 MiB here), then 413.
    const big = new Uint8Array(9 * MiB).fill(0x20);
    const stream = new ReadableStream({ start(ctl) { for (let i = 0; i < big.length; i += MiB) ctl.enqueue(big.subarray(i, i + MiB)); ctl.close(); } });
    const nolen = await c.request('POST', `/api/v1/workspaces/${ws}/import/zip`, { body: stream, headers: { 'content-type': 'application/json' } })
      .then(async r => r.status, () => 'connection closed');
    check(nolen === 413 || nolen === 'connection closed', `9 MiB without a length: ${nolen}`);
    ok(`2 requests at once: a third 503 busy in ${ms} ms (retry-after), never run; a 9 MiB body without a length ${nolen}`);
    if (wrong) {
      // A wrong Redis password: the handshake is refused, writes go on, search answers 503.
      await c.json('PUT', `/api/v1/workspaces/${ws}/doc`, { path: 'after.md', content: 'still written\n' });
      const search = await c.request('GET', `/api/v1/workspaces/${ws}/search?q=written`);
      const searchText = await search.text();
      check(search.status === 503, `search with a wrong Redis password: ${search.status} ${searchText.slice(0, 200)}`);
      check(w.lines.some(l => l.includes('the Redis index is unreachable')), 'no word of the refused Redis');
      ok(`a wrong Redis password: writes go on, search 503 (${JSON.parse(searchText).code}), the refusal reported`);
    }
  } finally {
    await w.stop();
  }
}

async function walk(w) {
  const base = w.base;
  const anon = new Client(base);

  // --- the VM, its logger, its transport ------------------------------------------------
  const health = await anon.request('GET', '/healthz');
  check(health.status === 200 && (await health.text()) === 'ok', `healthz ${health.status}`);
  // HEAD answers what GET does, without the body (`/` is Workers Static Assets', the API Kozo's).
  const appHead = await anon.request('HEAD', '/');
  check(appHead.status === 200 && (await appHead.arrayBuffer()).byteLength === 0, `HEAD / ${appHead.status}`);
  const apiLength = (await (await anon.request('GET', '/api/v1/openapi.json')).arrayBuffer()).byteLength;
  const api = await anon.request('HEAD', '/api/v1/openapi.json');
  const apiHead = [api.status, api.headers.get('content-length'), (await api.arrayBuffer()).byteLength];
  check(JSON.stringify(apiHead) === JSON.stringify([200, String(apiLength), 0]), `HEAD /api/v1/openapi.json: ${apiHead}`);
  const bad = await anon.request('POST', '/mcp', { body: new Uint8Array([255, 254]), headers: { 'content-type': 'application/json' } });
  check(bad.status === 400 && (await bad.text()) === 'Bad request: Invalid UTF-8', `invalid UTF-8 ${bad.status}`);
  ok('VM up; HEAD as GET without the body; invalid UTF-8 400');

  const providers = await anon.json('GET', '/api/v1/auth/providers');
  check(providers.providers.map(p => p.id).join() === 'github,password', JSON.stringify(providers));

  // --- sign-in: GitHub through outbound fetch, every Set-Cookie kept ---------------------
  const { client: c, callbackCookies } = await signInWithGitHub(base);
  const names = callbackCookies.map(x => x.split('=')[0]);
  check(callbackCookies.length === 3 && names.includes('kozo_access') && names.includes('kozo_refresh') && names.includes('kozo_oauth'),
    `callback Set-Cookie: ${JSON.stringify(callbackCookies)}`);
  const me = await c.json('GET', '/api/v1/auth/me');
  check(me.user.name === 'Lin', JSON.stringify(me));
  ok(`GitHub sign-in via the stand-in provider: 303 with ${callbackCookies.length} Set-Cookie headers kept apart`);

  // --- refresh rotation, and a replay within the grace answers 409 ------------------------
  const oldRefresh = c.cookies.get('kozo_refresh');
  const oldAccess = c.cookies.get('kozo_access');
  const r1 = await c.request('POST', '/auth/refresh');
  check(r1.status === 200 && c.lastSetCookies.length === 2, `refresh ${r1.status} ${c.lastSetCookies.length}`);
  check(c.cookies.get('kozo_refresh') !== oldRefresh && c.cookies.get('kozo_access') !== oldAccess, 'refresh did not rotate');
  const replay = await fetch(`${base}/auth/refresh`, { method: 'POST', headers: { cookie: `kozo_refresh=${oldRefresh}` } });
  check(replay.status === 409, `replay of a rotated refresh token: ${replay.status}`);
  await c.json('GET', '/api/v1/auth/me');
  ok('/auth/refresh rotates both cookies; a replay within 10 s answers 409');

  const pw = new Client(base);
  await pw.json('POST', '/auth/password', { password: 'wrong' }, 401);
  await pw.json('POST', '/auth/password', { password: 'correct horse battery' });
  check(pw.lastSetCookies.length === 2, 'password sign-in cookies');
  ok('password sign-in: 401 then 200 with the cookie pair');

  // Two continent objects, and then a fresh VM, read the same R2 publication.
  const syncCreate = { name: 'R2 synchronized workspace', creation_id: 'workers-r2-sync-smoke' };
  const synchronized = (await c.json('POST', '/api/v1/sync/workspaces', syncCreate, 200, {
    headers: { 'x-kozo-test-continent': 'EU' },
  })).workspace;
  check(synchronized.sync_mode === 'sync_v1', `R2 sync mode: ${JSON.stringify(synchronized)}`);
  const retried = (await c.json('POST', '/api/v1/sync/workspaces', syncCreate, 200, {
    headers: { 'x-kozo-test-continent': 'AS' },
  })).workspace;
  check(retried.id === synchronized.id, 'R2 created a second workspace for the same creation ID');
  const snapshotPath = `/api/v1/workspaces/${synchronized.id}/sync/snapshot`;
  const before = await c.json('POST', snapshotPath, {});
  check(before.snapshot?.commit_id, `R2 snapshot has no commit: ${JSON.stringify(before)}`);
  await c.request('POST', '/__test/reset').then(resp => resp.arrayBuffer()).catch(() => undefined);
  const after = await c.json('POST', snapshotPath, {});
  check(JSON.stringify(after.snapshot) === JSON.stringify(before.snapshot), 'R2 published root did not survive VM reset');
  ok('R2 sync: conditional workspace creation replay across objects and the same published root after VM reset');

  // --- documents ----------------------------------------------------------------------------
  const ws = (await c.json('POST', '/api/v1/workspaces', { name: 'Workers E2E' })).workspace.id;
  const wsb = `/api/v1/workspaces/${ws}`;
  const path = 'notes/paper-and-ink.md';
  let doc = (await c.json('PUT', `${wsb}/doc`, { path, content: '# Paper and ink\n\nFirst draft.\n' })).doc;
  doc = (await c.json('POST', `${wsb}/doc/edit`, { path, base_rev: doc.rev, edits: [{ old_text: 'First draft.', new_text: '纸与墨，第二稿。' }] })).doc;
  const got = (await c.json('GET', `${wsb}/doc?path=${encodeURIComponent(path)}`)).doc;
  check(got.content === '# Paper and ink\n\n纸与墨，第二稿。\n' && got.rev === doc.rev, JSON.stringify(got));
  const conflict = await c.request('PUT', `${wsb}/doc`, { body: { path, base_rev: 'stale', content: 'x' } });
  check(conflict.status === 409, `stale base_rev: ${conflict.status}`);
  const listed = await c.json('GET', `${wsb}/docs?folder=notes&recursive=false`);
  check(JSON.stringify(listed).includes(path), JSON.stringify(listed));
  await c.json('PUT', `${wsb}/doc`, { path: 'scratch.md', content: 'gone soon\n' });
  await c.json('DELETE', `${wsb}/doc?path=scratch.md`);
  await c.json('GET', `${wsb}/doc?path=scratch.md`, undefined, 404);
  ok('documents: write, edit, get (rev), 409 on a stale rev, list a folder, delete to trash');

  // --- ZIP export and import, and the op body limit ------------------------------------------
  const exported = await c.json('GET', `${wsb}/export/workspace`);
  check(exported.content_type === 'application/zip' && exported.data_base64.length > 100, JSON.stringify(exported).slice(0, 200));
  const imported = await c.json('POST', `${wsb}/import/zip`, { folder: 'restored', data_base64: exported.data_base64 });
  check(imported.docs.some(d => d.startsWith('restored/')), JSON.stringify(imported));
  const big = await c.request('POST', `${wsb}/import/zip`, { body: { data_base64: 'A'.repeat(9 * MiB) } });
  check(big.status === 413, `a 9 MiB op body (limit 8 MiB): ${big.status}`);
  check((await anon.request('GET', '/healthz')).status === 200, 'the VM after a 413');
  ok(`ZIP: workspace exported (${exported.data_base64.length} B base64) and imported again; 9 MiB body 413, VM fine`);

  // Documents over KOZO_MAX_DOC_BYTES (512 KiB) are refused before the parser.
  const para = 'Some words of a paragraph. '.repeat(10) + '\n\n';
  const tooBig = await c.request('PUT', `${wsb}/doc`, { body: { path: 'too-big.md', content: para.repeat(Math.ceil(513 * 1024 / para.length)) } });
  const tooBigText = await tooBig.text();
  check(tooBig.status === 400 && tooBigText.includes('larger than 524288 bytes'), `a 513 KiB document: ${tooBig.status} ${tooBigText}`);
  const outside = new TextEncoder().encode('# Put there by another tool\n\n' + para.repeat(Math.ceil(600 * 1024 / para.length)));
  await anon.request('PUT', `/__test/r2put?key=workspaces/${ws}/outside.md`, { body: outside }).then(r => r.arrayBuffer());
  const huge = await c.request('GET', `${wsb}/doc?path=outside.md`);
  const hugeText = await huge.text();
  check(huge.status === 422 && hugeText.includes('not_text'), `reading a 600 KiB file: ${huge.status} ${hugeText}`);
  // Under the limit but the parser's worst shape (one long paragraph): it fits its request's
  // memory, or is refused alone with 413; never a bare 502, never the VM.
  const worst = await c.request('PUT', `${wsb}/doc`, { body: { path: 'one-paragraph.md', content: 'word '.repeat(Math.floor(120 * 1024 / 5)) } });
  const worstText = await worst.text();
  check(worst.status === 200 || (worst.status === 413 && worstText.includes('too_large')), `a 120 KiB paragraph: ${worst.status} ${worstText.slice(0, 200)}`);
  check((await anon.request('GET', '/healthz')).status === 200, 'the VM after the worst-shaped document');
  ok(`limits: 513 KiB document 400, a 600 KiB file read 422, a 120 KiB one-paragraph document ${worst.status}, VM fine`);

  // --- media: streamed up, Range read back; the three upload paths -------------------------------
  for (const [label, size] of [['under one part', 3 * MiB + 17], ['exactly one part', PART], ['three parts', 2 * PART + 5 * MiB + 3]]) {
    const bytes = mp4(size, size);
    const up = await c.request('PUT', `${wsb}/assets`, { body: bytes, headers: { 'content-type': 'video/mp4' } });
    const upText = await up.text();
    check(up.status === 201, `upload ${label}: ${up.status} ${upText}`);
    const asset = JSON.parse(upText);
    check(asset.hash === await sha256(bytes) && asset.size === size, `upload ${label}: ${upText}`);
    const url = `${wsb}/assets/${asset.hash}`;
    for (const [from, to] of [[0, 0], [1000, 1999], [PART - 7, PART + 6], [size - 100, size - 1]]) {
      if (to >= size) continue;
      const r = await c.request('GET', url, { headers: { range: `bytes=${from}-${to}` } });
      const part = new Uint8Array(await r.arrayBuffer());
      check(r.status === 206 && r.headers.get('content-range') === `bytes ${from}-${to}/${size}`
        && r.headers.get('content-length') === String(to - from + 1) && r.headers.get('accept-ranges') === 'bytes',
        `Range ${from}-${to}: ${r.status} ${JSON.stringify([...r.headers])}`);
      check(Buffer.compare(Buffer.from(part), Buffer.from(bytes.subarray(from, to + 1))) === 0, `Range ${from}-${to} bytes differ`);
    }
    const past = await c.request('GET', url, { headers: { range: `bytes=${size + 10}-` } });
    check(past.status === 416, `Range past the end: ${past.status}`);
    await past.arrayBuffer();
    const all = await c.request('GET', url);
    // Whole, the file streams in pieces without a content-length, as natively (chunked).
    check(all.status === 200 && all.headers.get('content-length') === null && all.headers.get('accept-ranges') === 'bytes',
      `whole download ${label}: ${all.status} ${JSON.stringify([...all.headers])}`);
    const whole = new Uint8Array(await all.arrayBuffer());
    check(whole.length === size && (await sha256(whole)) === asset.hash, `whole download ${label}`);
    ok(`media ${label} (${(size / MiB).toFixed(2)} MiB): uploaded, sha256 matches, Range 206 x4 byte-exact, 416 past the end, whole read back (content-length, content-range, accept-ranges as natively)`);
  }

  // Parts going up slower than the client sends: the upload's bytes here never run ahead of
  // the parts that went up by more than the part going up and one window (r2-driver.ts).
  await (await fetch(`${base}/__test/r2slow?ms=1500`, { method: 'POST' })).arrayBuffer();
  const slow = mp4(2 * PART + 5 * MiB + 3, 7);
  const slowUp = await c.request('PUT', `${wsb}/assets`, { body: slow, headers: { 'content-type': 'video/mp4' } });
  const slowText = await slowUp.text();
  const { ahead } = await (await fetch(`${base}/__test/r2slow?ms=0`, { method: 'POST' })).json();
  check(slowUp.status === 201 && JSON.parse(slowText).hash === await sha256(slow), `upload with slow parts: ${slowUp.status} ${slowText}`);
  check(ahead > PART && ahead <= PART + 256 * 1024, `upload with slow parts: ${ahead} B ahead of the parts that went up (bound ${PART + 256 * 1024})`);
  ok(`upload with each part held back 1.5 s: at most ${(ahead / MiB).toFixed(2)} MiB here ahead of the parts that went up (a part and a window)`);

  // A client that goes away mid-upload: the multipart upload is aborted, nothing appears.
  const gone = mp4(PART * 2 + 1234, 99);
  const goneHash = await sha256(gone);
  const abort = new AbortController();
  let sent = 0;
  const stream = new ReadableStream({
    async pull(controller) {
      if (sent >= PART + 3 * MiB) {
        await new Promise(r => setTimeout(r, 300));
        abort.abort();
        controller.error(new Error('client went away'));
        return;
      }
      const piece = gone.subarray(sent, sent + 256 * 1024);
      sent += piece.length;
      controller.enqueue(piece);
    },
  });
  const aborted = w.waitFor(/kozo:r2 aborted upload \.kozo\/\.uploads\//, 60_000);
  await c.request('PUT', `${wsb}/assets`, { body: stream, signal: abort.signal, headers: { 'content-type': 'video/mp4' } }).then(
    r => r.arrayBuffer(), () => undefined);
  await aborted;
  const ghost = await c.request('GET', `${wsb}/assets/${goneHash}`);
  check(ghost.status === 404, `an aborted upload became an asset: ${ghost.status}`);
  await ghost.arrayBuffer();
  ok(`client left after ${(sent / MiB).toFixed(0)} MiB: its multipart upload was aborted, no asset`);

  // --- public share -------------------------------------------------------------------------------
  const share = (await c.json('POST', `${wsb}/shares`, { path })).share;
  const page = await anon.request('GET', `/s/${share.token}`);
  const html = await page.text();
  check(page.status === 200 && html.includes('纸与墨') && html.includes('/fonts/kozo-fonts.css'), `share page ${page.status}`);
  const md = await anon.request('GET', `/s/${share.token}.md`);
  check(md.status === 200 && (await md.text()) === got.content, 'share .md');
  ok('public share: SSR page and .md, no credentials');

  // --- MCP with a personal access token ------------------------------------------------------------
  const secret = (await c.json('POST', '/api/v1/tokens', { name: 'agent', scopes: ['read'] })).secret;
  const mcp = async (method, params) => anon.json('POST', '/mcp', { jsonrpc: '2.0', id: method, method, params }, 200, { bearer: secret });
  const tools = await mcp('tools/list', {});
  check(tools.result.tools.some(t => t.name === 'doc_get'), 'MCP tools/list');
  const call = await mcp('tools/call', { name: 'doc_get', arguments: { workspace_id: ws, path } });
  check(call.result.structuredContent.doc.content === got.content, JSON.stringify(call).slice(0, 300));
  ok(`MCP: tools/list (${tools.result.tools.length} tools), tools/call doc_get with a PAT`);

  // --- Redis: events between the continents' objects, search ----------------------------------------
  if (REDIS) {
    const EU = { 'x-kozo-test-continent': 'EU' }, AS = { 'x-kozo-test-continent': 'AS' };
    check(await readers() === 0, 'an event reader before anyone listens');
    const eu = await c.request('GET', `${wsb}/events`, { headers: { accept: 'text/event-stream', ...EU } });
    check(eu.status === 200, `EU events ${eu.status}`);
    await until('the EU object\'s reader', async () => await readers() === 1);
    // Written on the AS object, heard on the EU one (again until the reader has its place).
    let heard = '';
    for (let n = 0; !heard && n < 5; n++) {
      await c.json('PUT', `${wsb}/doc`, { path: `far-${n}.md`, content: `from Asia ${n}\n` }, 200, { headers: AS });
      heard = await readEvents(eu.body, t => t.includes(`"path":"far-${n}.md"`), 2000).catch(() => '');
    }
    check(heard.includes('event: doc.changed'), 'EU never heard of the AS write');
    // The listener leaves: noticed at the stream's next write, then the reader ends within a read.
    // Cancel propagates asynchronously through wrangler's proxy to the EU object, so keep flushing
    // while waiting in case the first write landed before the EOF reached the SSE handler.
    await eu.body.cancel();
    let flushRev, flushN = 0;
    const flushEu = async () => {
      const content = flushN++ === 0 ? 'flush\n' : `flush ${flushN}\n`;
      const body = { path: 'flush.md', content, ...(flushRev ? { base_rev: flushRev } : {}) };
      flushRev = (await c.json('PUT', `${wsb}/doc`, body, 200, { headers: EU })).doc.rev;
    };
    await flushEu();
    let lastFlush = Date.now();
    await until('the reader to end', async () => {
      if (await readers() === 0) return true;
      if (Date.now() - lastFlush >= 1000) {
        await flushEu();
        lastFlush = Date.now();
      }
      return false;
    });
    ok('Redis: a write on the AS object reaches a listener of the EU object; its reader ends with its listener');
    // Search, from the index the objects keep (built in the background at first use).
    let found;
    await until('search', async () => {
      const r = await c.request('GET', `${wsb}/search?q=flush`, { headers: AS });
      found = { status: r.status, body: await r.text() };
      return r.status === 200 || (!REDIS_REQUIRED && found.body.includes('search_unavailable'));
    }, 20_000);
    if (found.status === 200) {
      check(found.body.includes('flush.md'), `search: ${found.body.slice(0, 300)}`);
      ok('Redis: search on Workers finds flush.md');
    } else {
      console.log('skipped: search (this Redis has no full-text search)');
    }
  }

  // --- events: live, a resync on Last-Event-ID ---------------------------------------------------------
  const ev = await c.request('GET', `${wsb}/events`, { headers: { accept: 'text/event-stream' } });
  check(ev.status === 200 && ev.headers.get('content-type') === 'text/event-stream', `events ${ev.status}`);
  const evReader = ev.body;
  await readEvents(evReader, t => t.includes(': keepalive'));
  await c.json('PUT', `${wsb}/doc`, { path: 'live.md', content: 'one\n' });
  const first = await readEvents(evReader, t => t.includes('"path":"live.md"'));
  const lastId = /id: (\S+)\nevent: doc\.changed\ndata: \{"path":"live\.md"/.exec(first)?.[1];
  check(lastId, `no doc.changed for live.md: ${first}`);
  await evReader.cancel();
  await c.json('PUT', `${wsb}/doc`, { path: 'missed.md', content: 'two\n' });
  const again = await c.request('GET', `${wsb}/events`, { headers: { 'last-event-id': lastId } });
  const resync = await readEvents(again.body, t => t.includes('"reason":"resync"'));
  check(!resync.includes('"path":'), `Last-Event-ID replayed events: ${resync}`);
  await again.body.cancel();
  ok(`events: keepalive, doc.changed live, Last-Event-ID ${lastId} gets a resync`);

  // --- continents: one object each, all on the same storage --------------------------------------------
  const seen = new Set();
  for (const continent of ['NA', 'SA', 'EU', 'AS', 'OC', 'AF', 'AN']) {
    const m = await anon.json('GET', '/__test/memory', undefined, 200, { headers: { 'x-kozo-test-continent': continent } });
    seen.add(m.object);
    const d = await c.json('GET', `${wsb}/doc?path=${encodeURIComponent(path)}`, undefined, 200, { headers: { 'x-kozo-test-continent': continent } });
    check(d.doc.rev === got.rev, `${continent} reads another revision`);
  }
  check(seen.size === 6 && !seen.has('AN'), `objects: ${[...seen]}`);
  ok('continents: NA SA EU AS OC AF each their own object (AN goes to NA), all reading the same document');

  // --- a VM that ends, an object that is reset: the next request starts afresh ------------------------------
  for (const [label, path_] of [['VM ended', '/__test/dispose'], ['object reset (eviction, crash)', '/__test/reset']]) {
    await anon.request('POST', path_).then(r => r.arrayBuffer()).catch(() => undefined);
    const t = Date.now();
    const h = await anon.request('GET', '/healthz');
    check(h.status === 200, `${label}: healthz ${h.status}`);
    const d = await c.json('GET', `${wsb}/doc?path=${encodeURIComponent(path)}`);
    check(d.doc.rev === got.rev, `${label}: the document`);
    ok(`${label}: next request ${Date.now() - t} ms, still signed in, data intact`);
  }

  const mem = await anon.json('GET', '/__test/memory');
  ok(`linear memory of the NA reactor after the walk: ${(mem.bytes / MiB).toFixed(1)} MiB`);

  // --- an object that fails with a request in it: that request 503, the next one a new object --
  // A write whose body is half sent is in the VM, waiting for the rest, when the object is
  // aborted (as a trap aborts it).
  const payload = new TextEncoder().encode(JSON.stringify({ path: 'cut.md', content: '# Cut\n' }));
  let release;
  const rest = new Promise(r => (release = r));
  const halfSent = new ReadableStream({
    async start(ctl) {
      ctl.enqueue(payload.slice(0, 8));
      await rest;
      try { ctl.enqueue(payload.slice(8)); ctl.close(); } catch {}
    },
  });
  const waiting = c.request('PUT', `${wsb}/doc`, { body: halfSent,
    headers: { 'content-type': 'application/json', 'content-length': String(payload.length) } });
  await new Promise(r => setTimeout(r, 500));
  await anon.request('POST', '/__test/reset').then(r => r.arrayBuffer()).catch(() => undefined);
  release();
  const cutOff = await waiting;
  const cutText = await cutOff.text();
  check(cutOff.status === 503 && cutOff.headers.get('retry-after') === '1' && cutText.includes('"restarted"'),
    `a write in the object when it failed: ${cutOff.status} ${cutText}`);
  const t = Date.now();
  const d = await c.json('GET', `${wsb}/doc?path=${encodeURIComponent(path)}`);
  check(d.doc.rev === got.rev, 'after the failure: the document');
  ok(`object failed with a write in it: 503 restarted, retry-after 1; the next request ${Date.now() - t} ms on a new object`);
}

main();
