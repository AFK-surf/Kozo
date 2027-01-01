// End-to-end smoke test of Kozo on Workers: the reactor built by scripts/build-workers.sh in
// real workerd (`wrangler dev --env test`, local R2 and Durable Objects), driven over HTTP.
// scripts/smoke-workers.sh runs it; CI runs it on every pull request.
import { randomUUID } from 'node:crypto';
import {
  Client, createWorkspace, fakeGitHub, mcpUpload, mp4, newDocument, sha256, signInWithGitHub,
  snapshot, stageOriginal, startStage, startWorker, syncGuard, targetOf, uploadAsset,
} from './harness.mjs';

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
  try {
    while (!until(text)) {
      const left = deadline - Date.now();
      if (left <= 0) throw new Error(`event stream: nothing matched in ${ms} ms; got ${JSON.stringify(text.slice(-300))}`);
      let timer;
      const next = await Promise.race([reader.read(), new Promise(r => { timer = setTimeout(() => r({ timeout: true }), left); })])
        .finally(() => clearTimeout(timer));
      if (next.timeout) continue;
      if (next.done) throw new Error(`event stream ended: ${JSON.stringify(text.slice(-300))}`);
      text += decoder.decode(next.value, { stream: true });
    }
    return text;
  } finally {
    reader.releaseLock();
  }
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

function waitForWrites(client, count) {
  return until(`${count} pending document PUT(s)`, async () => {
    const { pending } = await client.json('GET', '/__test/pending-writes');
    return pending === count;
  });
}

async function withHeldWrites(held, checkPressure) {
  const replies = Promise.allSettled(held.map(async ({ answer }) => {
    const response = await answer;
    const text = await response.text();
    check(response.status === 200, `held PUT /doc: ${response.status} ${text.slice(0, 200)}`);
  }));
  try {
    await checkPressure();
  } finally {
    for (const write of held) write.release();
    // Drain all the replies even if the pressure check failed.
    await replies;
  }
  for (const reply of await replies) {
    if (reply.status === 'rejected') throw reply.reason;
  }
}

async function main() {
  const gh = await fakeGitHub();
  const w = await startWorker({
    quiet: !process.env.KOZO_SMOKE_VERBOSE,
    vars: {
      KOZO_PUBLIC_URL: 'http://localhost',
      KOZO_STORAGE: 'r2://smoke-prefix',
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
    await small();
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
    const ws = await createWorkspace(c, 'small');
    const holdWrite = (view, name) => {
      const payload = Buffer.from(JSON.stringify(newDocument(view, `${name}.md`, `# ${name}\n`)));
      let release;
      const rest = new Promise(r => { release = r; });
      const body = new ReadableStream({
        async start(ctl) { ctl.enqueue(payload.slice(0, 8)); await rest; ctl.enqueue(payload.slice(8)); ctl.close(); },
      });
      const answer = c.request('PUT', `${ws}/doc`, { body,
        headers: { 'content-type': 'application/json', 'content-length': String(payload.length) } });
      return { answer, release: () => release() };
    };
    const view = await snapshot(c, ws);
    // Two writes to distinct documents from the same snapshot hold both places.
    const held = ['a', 'b'].map(name => holdWrite(view, name));
    let ms;
    await withHeldWrites(held, async () => {
      await waitForWrites(c, 2);
      const t = Date.now();
      const third = await c.request('PUT', `${ws}/doc`, { body: newDocument(view, 'third.md', '# Third\n') });
      const thirdText = await third.text();
      ms = Date.now() - t;
      check(third.status === 503 && third.headers.get('retry-after') === '1' && thirdText.includes('"busy"'),
        `a third request at once: ${third.status} ${thirdText}`);
    });
    const never = await c.request('GET', `${ws}/doc?path=third.md`);
    check(never.status === 404, `the refused write ran: ${never.status}`);
    await never.arrayBuffer();
    // A body without a length is read up to the op body limit (8 MiB here), then 413.
    const big = new Uint8Array(9 * MiB).fill(0x20);
    const stream = new ReadableStream({ start(ctl) { for (let i = 0; i < big.length; i += MiB) ctl.enqueue(big.subarray(i, i + MiB)); ctl.close(); } });
    const nolen = await c.request('POST', `${ws}/import/zip`, { body: stream, headers: { 'content-type': 'application/json' } })
      .then(async r => { await r.arrayBuffer(); return r.status; }).catch(() => 'connection closed');
    check(nolen === 413 || nolen === 'connection closed', `9 MiB without a length: ${nolen}`);
    ok(`2 requests at once: a third 503 busy in ${ms} ms (retry-after), never run; a 9 MiB body without a length ${nolen}`);
    if (wrong) {
      // A wrong Redis password: the handshake is refused, writes go on, search answers 503.
      await c.json('PUT', `${ws}/doc`, newDocument(await snapshot(c, ws), 'after.md', 'still written\n'));
      const search = await c.request('GET', `${ws}/search?q=written`);
      const searchText = await search.text();
      check(search.status === 503, `search with a wrong Redis password: ${search.status} ${searchText.slice(0, 200)}`);
      check(w.lines.some(l => l.includes('the Redis index is unreachable')), 'no word of the refused Redis');
      ok(`a wrong Redis password: writes go on, search 503 (${JSON.parse(searchText).code}), the refusal reported`);
    }
    const events = await c.request('GET', `${ws}/events`);
    check(events.status === 200, 'first SSE stream');
    const overflow = await c.request('GET', `${ws}/events`);
    check(overflow.status === 503 && (await overflow.json()).code === 'busy', 'SSE reserve returns 503');
    const eventWrite = holdWrite(await snapshot(c, ws), 'event-write');
    await withHeldWrites([eventWrite], async () => {
      await waitForWrites(c, 1);
      const health = await c.json('GET', '/healthz', undefined, 503);
      check(health.code === 'busy', `healthz with SSE and a held write: ${JSON.stringify(health)}`);
      await events.body.cancel();
    });
    // The local proxy can deliver EOF on the next event write. The held
    // write publishes one on completion, and a second write covers the race
    // where it reaches the guest before the proxy has forwarded cancellation.
    let wake = 0;
    let lastWake = 0;
    await until('SSE cancellation released its slot', async () => {
      const stream = await c.request('GET', `${ws}/events`);
      if (stream.status === 200) {
        await stream.body.cancel();
        return true;
      }
      check(stream.status === 503 && (await stream.json()).code === 'busy', 'expected SSE slot pressure');
      if (Date.now() - lastWake >= 1000) {
        lastWake = Date.now();
        await c.json('PUT', `${ws}/doc`, newDocument(await snapshot(c, ws), `wake-${wake++}.md`, '# Wake\n'));
      }
      return false;
    });
    ok('streamed SSE occupies its slot, leaves room for RPC, and releases on cancellation');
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
  check(appHead.headers.get('referrer-policy') === 'no-referrer'
    && appHead.headers.get('x-frame-options') === 'DENY'
    && appHead.headers.get('content-security-policy') === "frame-ancestors 'none'", 'SPA security headers');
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

  // Both first sign-ins opened their personal workspace through normal synchronization.
  for (const account of [c, pw]) {
    const { workspaces } = await account.json('GET', '/api/v1/workspaces');
    const personal = workspaces.find(workspace => workspace.id !== synchronized.id);
    check(personal?.sync_mode === 'sync_v1', `first sign-in workspace: ${JSON.stringify(workspaces)}`);
    check((await snapshot(account, `/api/v1/workspaces/${personal.id}`)).snapshot?.commit_id,
      'first sign-in workspace has no published root');
  }
  const obsolete = await c.request('POST', '/api/v1/workspaces', { body: { name: 'obsolete' } });
  check(obsolete.status === 404 || obsolete.status === 405, `obsolete workspace creation: ${obsolete.status}`);
  await obsolete.arrayBuffer();
  ok('both sign-in providers publish their default workspace; the old creation route is closed');

  const wsb = await createWorkspace(c, 'Workers E2E');
  const ws = wsb.split('/').at(-1);
  const view = (options) => snapshot(c, wsb, options);
  const write = async (path, content, options) =>
    c.json('PUT', `${wsb}/doc`, newDocument(await view(options), path, content), 200, options);
  const folder = randomUUID();
  await c.json('POST', `${wsb}/folders`, {
    path: 'notes', sync: syncGuard(await view(), { object_id: folder, parent_id: null }),
  });
  const path = 'notes/paper-and-ink.md';
  await c.json('PUT', `${wsb}/doc`, newDocument(await view(), path, '# Paper and ink\n\nFirst draft.\n', folder));
  const draft = await view();
  const doc = (await c.json('POST', `${wsb}/doc/edit`, {
    path, sync: syncGuard(draft, targetOf(draft, path)),
    edits: [{ old_text: 'First draft.', new_text: '纸与墨，第二稿。' }],
  })).doc;
  const got = (await c.json('GET', `${wsb}/doc?path=${encodeURIComponent(path)}`)).doc;
  check(got.content === '# Paper and ink\n\n纸与墨，第二稿。\n' && got.rev === doc.rev, JSON.stringify(got));
  await c.json('PUT', `${wsb}/doc`, { path, content: 'stale', sync: syncGuard(draft, targetOf(draft, path)) }, 409);
  await c.json('PUT', `${wsb}/doc`, { path, content: 'missing preconditions' }, 428);
  const listed = await c.json('GET', `${wsb}/docs?folder=notes&recursive=false`);
  check(JSON.stringify(listed).includes(path), JSON.stringify(listed));
  await write('scratch.md', 'gone soon\n');
  const beforeDelete = await view();
  const { trashed } = await c.json('DELETE', `${wsb}/doc?path=scratch.md`, {
    sync: syncGuard(beforeDelete, targetOf(beforeDelete, 'scratch.md')),
  });
  check(trashed.original_path === 'scratch.md', JSON.stringify(trashed));
  await c.json('GET', `${wsb}/doc?path=scratch.md`, undefined, 404);
  ok('documents: write, edit, get (rev), stale revision 409, missing guards 428, list a folder, delete to trash');

  const beforeExport = await view();
  const exported = await c.json('POST', `${wsb}/export/snapshot`, { object_id: targetOf(beforeExport, path).object_id });
  const archive = await c.request('GET', exported.url);
  const zip = Buffer.from(await archive.arrayBuffer());
  check(archive.status === 200 && exported.content_type === 'application/zip'
    && zip.length === exported.size && zip.length > 100, JSON.stringify(exported));
  const restore = randomUUID();
  await c.json('POST', `${wsb}/folders`, {
    path: 'restored', sync: syncGuard(await view(), { object_id: restore, parent_id: null }),
  });
  const beforeImport = await view();
  const stagedZip = await stageOriginal(c, wsb, beforeImport, 'zip', zip);
  await c.json('POST', `${stagedZip.url}/seal`, {});
  const { manifest } = await c.json('POST', `${wsb}/import/prepare`, { upload_id: stagedZip.id, name: exported.name });
  const imported = await c.json('POST', `${wsb}/import/zip`, {
    sync: syncGuard(beforeImport, { manifest, parent_id: restore }),
  });
  check(imported.docs.some(d => d.startsWith('restored/')), JSON.stringify(imported));
  const big = await c.request('POST', `${wsb}/import/zip`, { body: { data_base64: 'A'.repeat(9 * MiB) } });
  check(big.status === 413, `a 9 MiB op body (limit 8 MiB): ${big.status}`);
  check((await anon.request('GET', '/healthz')).status === 200, 'the VM after a 413');
  ok(`ZIP: published document exported (${zip.length} bytes) and imported through its staged original; 9 MiB body 413, VM fine`);

  // Documents over KOZO_MAX_DOC_BYTES (512 KiB) are refused before the parser.
  const beforeLimits = await view();
  const para = 'Some words of a paragraph. '.repeat(10) + '\n\n';
  const tooBig = await c.request('PUT', `${wsb}/doc`, {
    body: newDocument(beforeLimits, 'too-big.md', para.repeat(Math.ceil(513 * 1024 / para.length))),
  });
  const tooBigText = await tooBig.text();
  check(tooBig.status === 400 && JSON.parse(tooBigText).message.includes('invalid document byte size'),
    `a 513 KiB document: ${tooBig.status} ${tooBigText}`);
  const worst = await c.request('PUT', `${wsb}/doc`, {
    body: newDocument(beforeLimits, 'one-paragraph.md', 'word '.repeat(Math.floor(120 * 1024 / 5))),
  });
  const worstText = await worst.text();
  check(worst.status === 200 || (worst.status === 413 && worstText.includes('too_large')),
    `a 120 KiB paragraph: ${worst.status} ${worstText.slice(0, 200)}`);
  check((await anon.request('GET', '/healthz')).status === 200, 'the VM after the worst-shaped document');
  ok(`limits: 513 KiB document refused, a 120 KiB one-paragraph document ${worst.status}, VM fine`);

  // --- media: streamed up, Range read back; the three upload paths -------------------------------
  for (const [label, size] of [['under one part', 3 * MiB + 17], ['exactly one part', PART], ['three parts', 2 * PART + 5 * MiB + 3]]) {
    const bytes = mp4(size, size);
    const asset = await uploadAsset(c, wsb, bytes);
    check(asset.hash === await sha256(bytes) && asset.size === size, `upload ${label}: ${JSON.stringify(asset)}`);
    const url = `${wsb}/assets/${asset.hash}`;
    for (const [from, to] of [[0, 0], [1000, 1999], [PART - 7, PART + 6], [size - 100, size - 1]]) {
      if (to >= size) continue;
      const r = await c.request('GET', url, { headers: { range: `bytes=${from}-${to}` } });
      const part = new Uint8Array(await r.arrayBuffer());
      const length = r.headers.get('content-length');
      check(r.status === 206 && r.headers.get('content-range') === `bytes ${from}-${to}/${size}`
        && r.headers.get('accept-ranges') === 'bytes' && part.length === to - from + 1
        && (length === null || length === String(part.length)),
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
    ok(`media ${label} (${(size / MiB).toFixed(2)} MiB): uploaded, sha256 matches, Range 206 x4 byte-exact, 416 past the end, whole read back (range headers and exact response length)`);
  }

  // Seal a staged original while R2 is slow: the host's buffer still stays bounded.
  const slow = mp4(2 * PART + 5 * MiB + 3, 7);
  const slowStage = await stageOriginal(c, wsb, await view(), 'asset', slow);
  await (await fetch(`${base}/__test/r2slow?ms=1500`, { method: 'POST' })).arrayBuffer();
  const sealed = await c.json('POST', `${slowStage.url}/seal`, {});
  const { ahead } = await (await fetch(`${base}/__test/r2slow?ms=0`, { method: 'POST' })).json();
  check(sealed.sealed && sealed.sha256 === await sha256(slow), JSON.stringify(sealed));
  check(ahead > PART && ahead <= PART + 256 * 1024, `upload with slow parts: ${ahead} bytes ahead`);
  ok(`upload with each part held back 1.5 s: at most ${(ahead / MiB).toFixed(2)} MiB ahead of the completed parts`);

  // A client that leaves halfway through a part has no recorded bytes at that offset.
  const partial = mp4(512 * 1024, 23);
  const incomplete = await startStage(c, wsb, await view(), 'asset', partial);
  const partAbort = new AbortController();
  const partialBody = new ReadableStream({
    async start(controller) {
      controller.enqueue(partial.subarray(0, partial.length / 2));
      await new Promise(resolve => setTimeout(resolve, 250));
      partAbort.abort();
      controller.error(new Error('client left while sending a part'));
    },
  });
  await c.request('PUT', `${incomplete.url}/parts/0`, {
    body: partialBody, signal: partAbort.signal,
    headers: { 'content-length': String(partial.length) },
  }).then(response => response.arrayBuffer(), () => undefined);
  const left = await c.json('GET', incomplete.url);
  check(left.next_offset === 0 && !left.sealed, JSON.stringify(left));
  const sent = await c.json('PUT', `${incomplete.url}/parts/0`, partial);
  check(sent.next_offset === partial.length, JSON.stringify(sent));
  ok('client left mid-part: no partial slot, same upload can resume');

  // Fail writes during streaming and commit, then resume the seal and lose its response.
  const interrupted = mp4(PART * 2 + 1234, 99);
  const original = await stageOriginal(c, wsb, await view(), 'asset', interrupted);
  for (const part of [1, 3]) {
    await (await fetch(`${base}/__test/r2slow?fail=${part}`, { method: 'POST' })).arrayBuffer();
    const aborted = w.waitFor(/kozo:r2 aborted upload smoke-prefix\/\.kozo\/\.uploads\//, 20_000);
    const sealFailed = await c.request('POST', `${original.url}/seal`, { body: {} });
    check(sealFailed.status === 503, `R2 part ${part} failure: ${sealFailed.status} ${await sealFailed.text()}`);
    await aborted;
    const failedStage = await c.json('GET', original.url);
    check(!failedStage.sealed && failedStage.next_offset === interrupted.length, JSON.stringify(failedStage));
  }

  await (await fetch(`${base}/__test/r2slow?ms=1500`, { method: 'POST' })).arrayBuffer();
  const sealReplyLost = new AbortController();
  const sealing = c.request('POST', `${original.url}/seal`, { body: {}, signal: sealReplyLost.signal }).then(
    r => r.arrayBuffer(), () => undefined);
  await until('R2 multipart upload started', async () => (await anon.json('GET', '/__test/r2slow')).started > 0);
  sealReplyLost.abort();
  await sealing;
  let recovered;
  await until('seal completed after lost reply', async () => {
    recovered = await c.json('GET', original.url);
    return recovered.sealed;
  }, 20_000);
  await (await fetch(`${base}/__test/r2slow?ms=0`, { method: 'POST' })).arrayBuffer();
  check(recovered.next_offset === interrupted.length && recovered.sha256 === original.hash, JSON.stringify(recovered));
  const replayed = await c.json('POST', `${original.url}/seal`, {});
  check(replayed.sealed && replayed.sha256 === original.hash, JSON.stringify(replayed));
  const ghost = await c.request('GET', `${wsb}/assets/${original.hash}`);
  check(ghost.status === 404, `a sealed upload was published without a batch: ${ghost.status}`);
  await ghost.arrayBuffer();
  ok('R2 multipart failure cleaned up; retry survived a lost receipt; no asset published');

  // --- public share -------------------------------------------------------------------------------
  const beforeShare = await view();
  const share = (await c.json('POST', `${wsb}/shares`, {
    path, sync: syncGuard(beforeShare, { ...targetOf(beforeShare, path), nonce: randomUUID() }),
  })).share;
  const page = await anon.request('GET', `/s/${share.token}`);
  const html = await page.text();
  check(page.status === 200 && html.includes('纸与墨') && html.includes('/fonts/kozo-fonts.css'), `share page ${page.status}`);
  const md = await anon.request('GET', `/s/${share.token}.md`);
  check(md.status === 200 && (await md.text()) === got.content, 'share .md');
  ok('public share: SSR page and .md, no credentials');

  // --- MCP with a personal access token ------------------------------------------------------------
  const secret = (await c.json('POST', '/api/v1/sync/tokens', { name: 'agent', scopes: ['read', 'write'], operation_id: randomUUID() })).secret;
  const mcp = async (method, params) => anon.json('POST', '/mcp', { jsonrpc: '2.0', id: method, method, params }, 200, { bearer: secret });
  const tools = await mcp('tools/list', {});
  check(tools.result.tools.some(t => t.name === 'doc_get'), 'MCP tools/list');
  const call = await mcp('tools/call', { name: 'doc_get', arguments: { workspace_id: ws, path } });
  check(call.result.structuredContent.doc.content === got.content, JSON.stringify(call).slice(0, 300));
  const image = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64');
  const media = await mcpUpload(anon, 'asset_upload', {
    workspace_id: ws, sync: syncGuard(await view(), {}),
  }, image, secret, 'NA', 'EU', true);
  check(media.markdown === `![](${media.path})` && media.hash === await sha256(image), 'MCP image metadata');
  const uploadedImage = await anon.request('GET', `${wsb}/assets/${media.hash}`, { bearer: secret });
  check(uploadedImage.status === 200 && Buffer.from(await uploadedImage.arrayBuffer()).equals(image), 'MCP image bytes');
  const note = `图片\r\n${media.markdown}\r\n`;
  await mcpUpload(anon, 'doc_write_upload', {
    workspace_id: ws, path: 'upload.md',
    sync: syncGuard(await view(), { object_id: randomUUID(), parent_id: null }),
  }, note, secret, 'EU', 'NA', true);
  const read = await c.json('GET', `${wsb}/doc?path=upload.md`);
  check(read.doc.content === note, 'MCP Markdown with uploaded image');
  ok('MCP tools/list, PAT read, cross-object image and Markdown uploads with retry');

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
      await write(`far-${n}.md`, `from Asia ${n}\n`, { headers: AS });
      heard = await readEvents(eu.body, t => t.includes('"reason":"sync"'), 2000).catch(() => '');
    }
    check(heard.includes('event: workspace.changed'), 'EU never heard of the AS write');
    // The listener leaves: noticed at the stream's next write, then the reader ends within a read.
    // Cancel propagates asynchronously through wrangler's proxy to the EU object, so keep flushing
    // while waiting in case the first write landed before the EOF reached the SSE handler.
    await eu.body.cancel();
    let flushN = 0;
    const flushEu = async () => {
      const current = await view({ headers: EU });
      const content = `flush ${flushN++}\n`;
      const body = flushN === 1 ? newDocument(current, 'flush.md', content) : {
        path: 'flush.md', content, sync: syncGuard(current, targetOf(current, 'flush.md')),
      };
      await c.json('PUT', `${wsb}/doc`, body, 200, { headers: EU });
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
  await write('live.md', 'one\n');
  const first = await readEvents(evReader, t => t.includes('"reason":"sync"'));
  const lastId = /id: (\S+)\nevent: workspace\.changed/.exec(first)?.[1];
  check(lastId, `no workspace.changed for the live write: ${first}`);
  await evReader.cancel();
  await write('missed.md', 'two\n');
  const again = await c.request('GET', `${wsb}/events`, { headers: { 'last-event-id': lastId } });
  const resync = await readEvents(again.body, t => t.includes('"reason":"resync"'));
  check(!resync.includes('"path":'), `Last-Event-ID replayed events: ${resync}`);
  await again.body.cancel();
  ok(`events: keepalive, workspace.changed live, Last-Event-ID ${lastId} gets a resync`);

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
  const payload = Buffer.from(JSON.stringify(newDocument(await view(), 'cut.md', '# Cut\n')));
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
  try {
    await waitForWrites(c, 1);
    await anon.request('POST', '/__test/reset').then(r => r.arrayBuffer()).catch(() => undefined);
  } finally {
    release();
  }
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
