// kozo.js and sw.js, run in node against the files themselves:
//   node ui/packages/kozo_web/test/kozo_js_test.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolveObjectURL } from 'node:buffer';
import vm from 'node:vm';
import { createHash, webcrypto } from 'node:crypto';
import { FakeCaches, FakeIndexedDB, IDBKeyRange, channels } from './fake_browser.mjs';

const sourceOf = (name) => readFileSync(new URL('../web/' + name, import.meta.url), 'utf8');
const src = ['vendor/sha256.js', 'vendor/zip-core.min.js', 'local_disk.js', 'local_files.js', 'kozo.js'].map(sourceOf).join('\n');
const el = () => ({ style: {}, appendChild() {}, addEventListener() {}, remove() {}, click() {} });

// A page of the browser: `tell` and the answers the program would read; `fetched` answers its requests.
const pageOf = ({ idb, Channel, fetched = () => new Promise(() => {}), pathname = '/', search = '', hash = '', sessionStore, onBlock, clipboard, ClipboardItem, script = src } = {}) => {
  const H = {};
  const listeners = {};
  const on = (n, f) => { (listeners[n] = listeners[n] || []).push(f); };
  const replaced = [];
  const assigned = [];
  const inputs = [];
  const downloads = [];
  const location = {
    origin: 'https://kozo.example',
    search,
    pathname,
    hash,
    href: `https://kozo.example${pathname}${search}${hash}`,
    assign(url) { assigned.push(url); },
  };
  const ss = sessionStore || new Map();
  const sessionStorage = {
    getItem: (k) => (ss.has(k) ? ss.get(k) : null),
    setItem: (k, v) => { ss.set(k, String(v)); },
    removeItem: (k) => { ss.delete(k); },
  };
  const ctx = {
    window: { __mbhost: H, addEventListener: on },
    document: {
      addEventListener: on,
      createElement: (tag) => {
        const node = el();
        if (tag === 'input') inputs.push(node);
        if (tag === 'a') node.click = () => {
          const blob = resolveObjectURL(node.href);
          downloads.push(new File([blob], node.download, { type: blob.type }));
        };
        return node;
      },
      head: el(), body: el(), fonts: { addEventListener() {} }, visibilityState: 'visible',
    },
    location,
    sessionStorage,
    history: {
      replaceState(_s, _t, url) {
        replaced.push(url);
        const u = new URL(url, location.origin);
        location.pathname = u.pathname;
        location.search = u.search;
        location.hash = u.hash;
        location.href = u.href;
      },
    },
    URL, URLSearchParams, Blob, TextEncoder, TextDecoder, TextDecoderStream, Uint8Array,
    ReadableStream, WritableStream, TransformStream, Response,
    AbortController, AbortSignal, setTimeout, clearTimeout, console, fetch: fetched, IDBKeyRange, crypto: webcrypto,
  };
  if (idb) ctx.indexedDB = idb;
  if (Channel) ctx.BroadcastChannel = Channel;
  if (clipboard) ctx.navigator = { clipboard };
  if (ClipboardItem) ctx.ClipboardItem = ClipboardItem;
  ctx.window.document = ctx.document;
  vm.createContext(ctx);
  vm.runInContext(script, ctx);
  if (onBlock) {
    const { block } = ctx.KozoDisk;
    ctx.KozoDisk.block = (blob, index) => {
      const inspect = onBlock(blob, index);
      return block(blob, index).then(inspect);
    };
  }
  const heard = [];
  const read = () => { const a = H.appCalls.said('kozo.answers'); if (a) heard.push(...JSON.parse(a)); return heard; };
  const until = async (want) => {
    for (let i = 0; i < 400; i++) {
      const found = read().find(want);
      if (found) { heard.splice(heard.indexOf(found), 1); return found; }
      await new Promise((r) => setTimeout(r, 5));
    }
    throw new Error(`nothing came: ${JSON.stringify(heard)}`);
  };
  let id = 0;
  return {
    H,
    zip: ctx.zip,
    location,
    replaced,
    assigned,
    inputs,
    downloads,
    sessionStore: ss,
    heard: read,
    until,
    fire: (n, ev = {}) => (listeners[n] || []).forEach((f) => f(ev)),
    tell: (n, a) => H.appCalls.tell(n, a),
    said: (n) => H.appCalls.said(n),
    ask: (op, rest = {}) => {
      const mine = ++id;
      H.appCalls.tell('kozo.store', JSON.stringify({ id: mine, op, ...rest }));
      return until((a) => a.store === mine);
    },
  };
};

let failed = 0;
const check = (label, got, want = true) => {
  const [g, w] = [JSON.stringify(got), JSON.stringify(want)];
  if (g === w) console.log(`ok   ${label}`);
  else { console.log(`FAIL ${label}: ${g} (want ${w})`); failed += 1; }
};
const doc = (key, words, more = {}) => ({ key, seq: 0, dirty: true, updated: 1, head: '{}', body: words, ...more });
const lin = 'https%3A%2F%2Fkozo.example/usr_1';
const mira = 'https%3A%2F%2Fkozo.example/usr_10';

// --- An invitation is removed only from the URL carrying that invitation. ---
{
  const initial = 'fixture-first';
  const replacement = 'fixture-second';
  const p = pageOf({ search: '?invite=' + initial });
  check('first invitation was handed to the application', p.said('kozo.invite') === initial);
  const later = new URL('/w/ws_2/note.md?invite=' + replacement + '&from=notes#part', p.location.origin);
  Object.assign(p.location, { href: later.href, pathname: later.pathname, search: later.search, hash: later.hash });
  p.tell('kozo.invite_taken', initial);
  check('late reception leaves the newer invitation and URL untouched', p.location.href === later.href && p.replaced.length === 0);
  p.tell('kozo.invite_taken', replacement);
  check('matching reception removes just the current invitation',
    p.location.href === new URL('/w/ws_2/note.md?from=notes#part', later).href && p.replaced.length === 1);
  p.tell('kozo.invite_taken', replacement);
  check('replayed invitation reception is harmless', p.replaced.length === 1);

  const legacy = pageOf({ pathname: '/w/ws_2', search: '?from=notes&invite=' + initial, hash: '#part' });
  legacy.tell('kozo.invite_taken');
  check('legacy bare invitation reception still clears the parameter',
    legacy.location.search === '?from=notes' && legacy.location.hash === '#part');
}

// --- clean path-based route ---
{
  const p = pageOf({ pathname: '/w/ws_1/notes/paper%20and%20ink.md', search: '?invite=abc' });
  check('initial route parses workspace and decoded doc path', p.said('kozo.route'), 'ws_1\nnotes/paper and ink.md');
  p.tell('kozo.route', '/w/ws_1/notes/second.md');
  check('tell kozo.route updates pathname via replaceState preserving search', [p.location.pathname, p.location.search, p.replaced.length], ['/w/ws_1/notes/second.md', '?invite=abc', 1]);
  p.tell('kozo.route', '/w/ws_1/notes/second.md');
  check('identical route does not call replaceState again', p.replaced.length, 1);
  const wsOnly = pageOf({ pathname: '/w/ws_2' });
  check('workspace-only route parses cleanly', wsOnly.said('kozo.route'), 'ws_2\n');
  const rootPage = pageOf({ pathname: '/' });
  check('root pathname yields empty route', rootPage.said('kozo.route'), '');
  // OAuth deep-link round-trip: unauthenticated visit to /w/<ws>/<doc> -> signIn -> callback lands on / -> restores route.
  const ss = new Map();
  const beforeOAuth = pageOf({ pathname: '/w/ws_team/notes/spec.md', sessionStore: ss });
  for (const url of ['//evil.com', '/\\evil.com', '/\t/evil.com', '/auth/\x00', '/auth/\x7f']) {
    beforeOAuth.tell('kozo.sign_in', url);
  }
  check('signIn rejects external and control-character URLs before touching navigation state', [beforeOAuth.assigned.length, ss.has('kozo_pending_route')], [0, false]);
  beforeOAuth.tell('kozo.sign_in', '/auth/github');
  check('signIn encodes return_to and stashes pending route in sessionStorage', [beforeOAuth.assigned[0], ss.get('kozo_pending_route')], ['/auth/github?return_to=%2Fw%2Fws_team%2Fnotes%2Fspec.md', '/w/ws_team/notes/spec.md']);
  const afterOAuth = pageOf({ pathname: '/', sessionStore: ss });
  check('landing on / after OAuth restores stashed workspace and doc route via replaceState', [afterOAuth.said('kozo.route'), afterOAuth.location.pathname, ss.has('kozo_pending_route')], ['ws_team\nnotes/spec.md', '/w/ws_team/notes/spec.md', false]);
  // Empty route while loading does not clobber pathname.
  afterOAuth.tell('kozo.route', '');
  check('empty route tell does not clobber deep-link pathname', afterOAuth.location.pathname, '/w/ws_team/notes/spec.md');
}

// --- keepalive: only as the page goes, and only under the browser's 64 KiB cap in UTF-8 bytes ---
{
  const sent = [];
  const p = pageOf({ fetched: async (path, init) => { sent.push(init.keepalive); return { status: 200, ok: true, text: async () => '{}' }; } });
  const put = async (id, method, body) => {
    p.tell('kozo.request', JSON.stringify({ id, method, path: '/api/v1/x', body }));
    await p.until((x) => x.id === id);
  };
  await put(1, 'PUT', 'short');
  p.fire('pagehide');
  await put(2, 'PUT', 'short');
  await put(3, 'PUT', '字'.repeat(30000)); // 30 000 UTF-16 units, 90 000 UTF-8 bytes
  await put(4, 'GET', '');
  check('keepalive: never on an ordinary write; as the page goes on a small one only, never on a GET', sent, [false, true, false, false]);
}

// A retained older book is scoped to its account and keeps every row on sign-out.
{
  const idb = new FakeIndexedDB();
  const Channel = channels();
  const a = pageOf({ idb, Channel });
  const b = pageOf({ idb, Channel });
  const origin = 'https%3A%2F%2Fkozo.example';
  const saved = '{"user":{"id":"usr_1"}}';
  await a.ask('keep_session', { key: origin, value: saved });
  const ca = { owner: lin, ws: 'ws_1', generation: (await a.ask('unlock', { owner: lin })).generation };
  const cb = { ...ca, generation: (await b.ask('unlock', { owner: lin })).generation };
  const oldKey = lin + '/ws_1/notes%2F%E7%BA%B8.md';
  const opened = doc(oldKey, '纸 "与" 字\r\n', { dirty: true, seq: 1 });
  const clean = doc(lin + '/ws_1/clean.md', 'published copy', { dirty: false, seq: 2 });
  for (const row of [opened, clean]) {
    idb.data.get('docs').set(row.key, row);
    idb.data.get('heads').set(row.key, { ...row, body: undefined });
  }
  for (const row of [opened, clean]) {
    check('owner reads their original byte for byte', (await b.ask('get', { ...cb, key: row.key })).doc.body, row.body);
  }
  check('no other account may open the book', (await b.ask('open', { ...cb, owner: mira })).error, 'locked');
  check('who was signed in', (await b.ask('session', { key: origin })).value, saved);
  await a.ask('keep_session', { key: origin, value: '' });
  const notice = await b.until((x) => x.host === 'signed_out');
  check('signing out locks other windows', [notice.value, (await b.ask('open', cb)).error], ['', 'locked']);
  check('signing out keeps old source rows intact', [...idb.data.get('docs').values()], [opened, clean]);
  check('signed out: no session', (await b.ask('session', { key: origin })).value, '');
}

// Workspace events use the signed-in account and stop on a workspace change.
{
  const idb = new FakeIndexedDB();
  const opened = [];
  const p = pageOf({
    idb,
    fetched: async (path, init) => {
      const stream = new ReadableStream({
        start(controller) {
          init.signal.addEventListener('abort', () => controller.close(), { once: true });
          controller.enqueue(new TextEncoder().encode('event: changed\r\ndata: {"wake":true}\r\n\r\n'));
        },
      });
      opened.push({ path, init });
      return new Response(stream, { headers: { 'Content-Type': 'text/event-stream' } });
    },
  });
  await p.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{"id":"usr_1"}}' });
  const auth = { owner: lin, generation: (await p.ask('unlock', { owner: lin })).generation };
  const first = { owner: auth.owner, ws: 'workspace_local', generation: auth.generation, server_ws: 'ws_1' };
  const next = { ...first, ws: 'workspace_next', server_ws: 'ws_2' };
  try {
    p.tell('kozo.subscribe', JSON.stringify(first));
    check('workspace event carries the originating scope', await p.until((x) => x.event === 'changed'),
      { sse: '{"wake":true}', event: 'changed', ...first });
    p.tell('kozo.subscribe', JSON.stringify(next));
    check('next stream publishes its own scope', await p.until((x) => x.event === 'changed'),
      { sse: '{"wake":true}', event: 'changed', ...next });
    check('scoped SSE uses the server workspace and expected user', opened.map(({ path, init }) =>
      [path, init.headers['X-Kozo-Expected-User']]), [
      ['/api/v1/workspaces/ws_1/events', 'usr_1'],
      ['/api/v1/workspaces/ws_2/events', 'usr_1'],
    ]);
    check('switching workspaces aborts the previous stream', opened[0].init.signal.aborted);
  } finally {
    p.tell('kozo.subscribe', '');
  }
  check('empty subscribe closes the current stream', opened[1].init.signal.aborted);
}

// A full store aborts all writes and reports quota without changing the old sources.
{
  const idb = new FakeIndexedDB();
  const owner = 'https%3A%2F%2Fkozo.example/local';
  const p = pageOf({ idb });
  const scope = { owner, ws: 'w', generation: (await p.ask('unlock', { owner })).generation };
  const prefix = owner + '/w/%00sync%2Fobject%2F';
  const old = prefix + 'old';
  const next = prefix + 'new';
  const { seqs } = await p.ask('commit', { ...scope, put: [doc(old, 'kept')] });
  idb.room = idb.size(idb.data) + 1024;
  const no = await p.ask('commit', { ...scope, put: [doc(old, 'changed', { seq: seqs[0] }), doc(next, 'h'.repeat(5000))] });
  check('no room: all changes roll back', [
    no.ok, no.error, (await p.ask('get', { ...scope, key: old })).doc.body, (await p.ask('get', { ...scope, key: next })).doc,
  ], [false, 'quota', 'kept', null]);
  idb.room = Infinity;
  check('write recovers after quota is available', (await p.ask('commit', { ...scope, put: [doc(next, 'h')] })).ok);
  check('current writes require an unlocked scope', (await p.ask('commit', { put: [doc(next, 'stale')] })).error, 'locked');
}

// --- the network ---
{
  const a = pageOf();
  a.fire('offline');
  a.fire('online');
  check('the browser\'s offline and online are said', a.heard().map((x) => x.host), ['offline', 'online']);
  const reply = (status, body = '{}') => ({ status, ok: status >= 200 && status < 300, text: async () => body });
  const ask = (p) => { p.tell('kozo.request', JSON.stringify({ id: 1, method: 'PUT', path: '/api/v1/x', body: '{}' })); return p.until((x) => x.id === 1); };
  const down = pageOf({ fetched: async () => { throw new TypeError('Failed to fetch'); } });
  const r = await ask(down);
  check('no network: status 0, offline', [r.status, JSON.parse(r.body).code], [0, 'offline']);
  // The 15 minutes are over, and the renewal finds no server: offline, never signed out.
  for (const [what, renew] of [['finds no network', async () => { throw new TypeError('x'); }], ['finds a server in trouble', async () => reply(502)]]) {
    const p = pageOf({ fetched: (path) => (path === '/auth/refresh' ? renew() : Promise.resolve(reply(401))) });
    const got = await ask(p);
    check(`a session renewal that ${what}: offline, not signed out`, [got.status, p.heard().some((x) => x.unauthenticated)], [0, false]);
  }
  const over = pageOf({ fetched: async () => reply(401) });
  const last = await ask(over);
  check('one that is refused ends the session', [last.status, over.heard().some((x) => x.unauthenticated)], [401, true]);
  let sentToServer = 0;
  const picker = pageOf({ idb: new FakeIndexedDB(), fetched: async () => { sentToServer++; return reply(500); } });
  const owner = 'https%3A%2F%2Fkozo.example/local';
  const { generation } = await picker.ask('unlock', { owner });
  const target = (ws, uid, target_path = '') => JSON.stringify({ owner, generation, ws, local: true, uid, target_path });
  picker.tell('kozo.pick', target('ws_1', 11));
  picker.tell('kozo.pick', target('ws_2', 12));
  const [first, second] = picker.inputs;
  first.files = [{ name: 'a.png', type: 'image/png', size: 20 }];
  second.files = [{ name: 'b.png', type: 'image/png', size: 21 }];
  second.onchange();
  first.onchange();
  const pickedFile = async (name) => {
    const event = await picker.until((x) => x.host === 'picked' && JSON.parse(x.value).name === name);
    return JSON.parse(event.value);
  };
  const [ansB, ansA] = [await pickedFile('b.png'), await pickedFile('a.png')];
  check('concurrent local picks retain their target and source', [ansA, ansB].map((x) => [x.ws, x.uid, x.kind, x.size]),
    [['ws_1', 11, 'asset', 20], ['ws_2', 12, 'asset', 21]]);
  picker.tell('kozo.pick_context', target('ws_2', 13, 'notes/right.md'));
  picker.fire('drop', { preventDefault() {}, dataTransfer: { files: [{ name: 'c.png', type: 'image/png', size: 22 }] } });
  const dropped = await pickedFile('c.png');
  check('drop uses frozen local target', [dropped.ws, dropped.uid, dropped.target_path], ['ws_2', 13, 'notes/right.md']);
  picker.tell('kozo.pick_import', target('ws_personal', 14));
  const input = picker.inputs[2];
  check('pick_import creates multiple .md/.markdown/.zip input', [input.multiple, input.accept], [true, '.md,.markdown,.zip']);
  input.files = [{ name: 'note.md', type: 'text/markdown', size: 8 }];
  input.onchange();
  const md = await pickedFile('note.md');
  check('chosen Markdown is a scoped local source', [md.ws, md.kind, md.size, sentToServer], ['ws_personal', 'markdown', 8, 0]);

}

// A reserved sync key compares every sequence, including clean writes and tombstones.
{
  const idb = new FakeIndexedDB();
  const Channel = channels();
  const a = pageOf({ idb, Channel });
  const b = pageOf({ idb, Channel });
  const owner = 'https%3A%2F%2Fkozo.example/local';
  const ws = 'local_1';
  const key = owner + '/' + ws + '/%00sync%2Fdoc%2F1';
  const ga = await a.ask('unlock', { owner });
  const gb = await b.ask('unlock', { owner });
  const ca = { owner, ws, generation: ga.generation };
  const cb = { owner, ws, generation: gb.generation };
  const oldKey = owner + '/' + ws + '/legacy.md';
  const oldSeq = 1, newSeq = 2;
  const legacy = doc(oldKey, 'new original', { seq: newSeq, dirty: false });
  idb.data.get('docs').set(oldKey, legacy);
  idb.data.get('heads').set(oldKey, legacy);
  idb.data.get('meta').set('seq', { key: 'seq', value: newSeq });
  const migrate = (scope, seq) => a.ask('commit', {
    ...scope, put: [doc(key, 'copied')], del: [{ key: oldKey, seq }],
  });
  const lost = await migrate(ca, oldSeq);
  check('stale legacy delete rejects all changes even in the same window', [
    lost.ok, lost.clash?.map(({ key, seq, body }) => [key, seq, body]), (await a.ask('get', { ...ca, key })).doc,
  ], [false, [[oldKey, newSeq, 'new original']], null]);
  const missingKey = owner + '/' + ws + '/missing.md';
  const missing = await b.ask('commit', { ...cb, put: [doc(key, 'copy')], del: [{ key: missingKey, seq: 19 }] });
  check('a vanished source aborts the transaction with a clash', [missing.ok, missing.clash?.[0]?.key], [false, missingKey]);

  const result = await a.ask('commit', { ...ca, put: [doc(key, 'base', { dirty: false })] });
  check('sync clean commit is durable', [result.ok, result.seqs?.length], [true, 1]);
  check('stale sync write conflicts with clean head', (await b.ask('commit', { ...cb, put: [doc(key, 'stale')] })).clash?.[0]?.body, 'base');
  check('compare delete before publishing tombstone', (await b.ask('commit', { ...cb, del: [{ key, seq: 0 }] })).ok, false);
  await a.ask('commit', { ...ca, del: [{ key, seq: result.seqs[0] }] });
  check('deleted sync key still rejects a blind recreate', (await b.ask('commit', { ...cb, put: [doc(key, 'stale')] })).ok, false);
  const recoveryKey = owner + '/' + ws + '/%00sync%2Fobject%2Frecovery';
  const recovery = await b.ask('commit', { ...cb, put: [doc(recoveryKey, 'new original')], del: [{ key: oldKey, seq: newSeq }] });
  check('current legacy sequence can move both records atomically', [
    recovery.ok, (await b.ask('get', { ...cb, key: recoveryKey })).doc?.body, (await a.ask('get', { ...ca, key: oldKey })).doc,
  ], [true, 'new original', null]);
  check('shared workspace lock persists across pages', [
    (await a.ask('lock', { ...ca })).ok,
    (await b.ask('get', { ...cb, key })).error,
  ], [true, 'locked']);
}

// Existing browsers can hold the only copy of a dirty draft in the old archive table.
{
  const idb = new FakeIndexedDB();
  const page = pageOf({ idb });
  const owner = 'https%3A%2F%2Fkozo.example/local';
  const { generation } = await page.ask('unlock', { owner });
  const scope = { owner, ws: 'ws_legacy', generation };
  const prefix = owner + '/' + scope.ws + '/';
  const oldKey = prefix + 'edited.md';
  const copyOf = (path, seq) => prefix + '%00legacy%2F' + path + '%2F' + seq;
  const source = doc(oldKey, 'original\r\n', { seq: 3, head: '{"path":"edited.md"}' });
  const orphan = doc(prefix + 'orphan.md', 'only copy', { seq: 4 });
  const clean = doc(prefix + 'old-clean.md', 'former published bytes', { seq: 5, dirty: false });
  const discarded = doc(prefix + 'discarded.md', 'older discarded words', { seq: 6 });
  const duplicate = doc(prefix + 'still.md', 'same copy', { seq: 7 });
  const foreign = doc(lin + '/ws_legacy/foreign.md', 'other account', { seq: 8 });
  for (const original of [source, orphan, clean, discarded, duplicate, foreign]) {
    const key = 'legacy:' + original.key;
    idb.data.get('archives').set(key, { key, original });
  }
  for (const row of [
    doc(oldKey, 'new draft', { seq: 9 }),
    { ...discarded, head: '', body: '', seq: 10, tombstone: true }, duplicate,
  ]) {
    idb.data.get('docs').set(row.key, row);
    idb.data.get('heads').set(row.key, row);
  }
  const first = await page.ask('open', scope);
  const baseRows = [oldKey, duplicate.key, copyOf('edited.md', 3), copyOf('orphan.md', 4)].sort();
  check('archive source feeds shared migration once and leaves live draft', first.docs?.map((r) => r.key).sort(), baseRows);
  check('original survives byte for byte as a guarded record',
    (await page.ask('get', { ...scope, key: copyOf('edited.md', 3), seq: 3 })).doc,
    { ...source, key: copyOf('edited.md', 3) });
  check('other account archive remains private', [...idb.data.get('archives').keys()], ['legacy:' + foreign.key]);
  const replay = 'legacy:' + source.key;
  idb.data.get('archives').set(replay, { key: replay, original: source });
  const reopened = pageOf({ idb });
  const auth = await reopened.ask('unlock', { owner });
  check('reopening after a replayed archive write does not duplicate restored rows',
    (await reopened.ask('open', { ...scope, generation: auth.generation })).docs?.map((r) => r.key).sort(), baseRows);
  check('the repeated archive was consumed', idb.data.get('archives').has(replay), false);
}

// The first stream ends after one durable block. Subsequent responses may be capped by the server.
{
  const idb = new FakeIndexedDB();
  const block = 1024 * 1024;
  const bytes = Buffer.alloc(11 * block + 17, 31);
  bytes[block] = 0;
  const sha256 = createHash('sha256').update(bytes).digest('hex');
  const url = `/api/v1/workspaces/ws_1/assets/${sha256}.png?epoch=e1&seq=1&commit_id=first`;
  const offsets = [];
  const page = pageOf({ idb, fetched: async (path, init) => {
    assert.equal(path, url);
    const start = init.headers.Range ? Number(/bytes=(\d+)-/.exec(init.headers.Range)[1]) : 0;
    offsets.push(start);
    if (!start) return new Response(bytes.subarray(0, block));
    const end = Math.min(start + 8 * block, bytes.length);
    const delivered = offsets.length === 2 ? start + block : end;
    return new Response(bytes.subarray(start, delivered), { status: 206,
      headers: { 'Content-Range': `bytes ${start}-${end - 1}/${bytes.length}` } });
  } });
  await page.ask('unlock', { owner: 'https%3A%2F%2Fkozo.example/local' });
  idb.data.get('access').set('account', { key: 'account', owner: lin, epoch: 'fixture' });
  const { generation } = await page.ask('unlock', { owner: lin });
  const request = { owner: lin, ws: 'ws_1', server_ws: 'ws_1', generation,
    remote: { url, size: bytes.length, sha256, ext: 'png' } };
  check('short 200 preserves exactly the durable download prefix', (await page.ask('asset_stage', request)).error, 'length_mismatch');
  check('short 206 is rejected before requesting the next window',
    [(await page.ask('asset_stage', request)).error, [...offsets]], ['length_mismatch', [0, block]]);
  const resumed = await page.ask('asset_stage', request);
  check('capped 206 responses finish one verified original', [resumed.error, resumed.asset?.hash, resumed.asset?.size, offsets],
    [undefined, sha256, bytes.length, [0, block, 2 * block, 10 * block]]);
  check('completed ranged download removes its partial record',
    [...idb.data.get('archives').keys()].some((key) => key.startsWith('partial:')), false);
}

// Real ZIPs with small entries keep the byte-budget boundary quick to exercise.
{
  for (const [error, script, count, directory] of [
    ['too_many_archive_entries', src, 10_001, true],
    ['archive_too_large', src.replace('const maxImportBytes = 2 * 1024 ** 3;', 'const maxImportBytes = 3;'), 2, false],
    ['archive_text_too_large', src.replace('const maxArchiveTextBytes = 64 * 1024 ** 2;', 'const maxArchiveTextBytes = 1;'), 1, false],
  ]) {
    const idb = new FakeIndexedDB();
    const page = pageOf({ idb, script });
    const owner = 'https%3A%2F%2Fkozo.example/local';
    const { generation } = await page.ask('unlock', { owner });
    const scope = { owner, generation, ws: 'local_import' };
    const { ZipWriter, BlobWriter, TextReader } = page.zip;
    const zip = new ZipWriter(new BlobWriter(), { useWebWorkers: false });
    for (let i = 0; i < count; i++) {
      await zip.add(directory ? `folder-${i}/` : `note-${i}.md`, directory ? undefined : new TextReader('ok'),
        { directory, level: 0 });
    }
    page.tell('kozo.pick_import', JSON.stringify({ ...scope, local: true, uid: 1 }));
    const input = page.inputs.at(-1);
    input.files = [new File([await zip.close()], 'fixture.zip', { type: 'application/zip' })];
    input.onchange();
    const { source } = JSON.parse((await page.until((event) => event.host === 'picked')).value);
    const result = await page.ask('zip_stage', { ...scope, source });
    check(`ZIP import rejects ${error} and removes all staged data`,
      [result.error, ...['archives', 'chunks', 'objects'].map((name) => idb.data.get(name).size)], [error, 0, 0, 0]);
  }
}

// The same numbered backup records from a private draft export must remain readable by Restore.
{
  const idb = new FakeIndexedDB();
  const reads = [];
  const materialized = [];
  let onRead;
  let trackBytes = false;
  const page = pageOf({ idb, onBlock(blob, index) {
    reads.push([blob, index]);
    onRead?.();
    if (!trackBytes) return;
    const track = (bytes) => ({
      size: bytes.size,
      slice: (...args) => track(bytes.slice(...args)),
      arrayBuffer() {
        materialized.push(bytes.size);
        return bytes.arrayBuffer();
      },
    });
    return track;
  } });
  const owner = 'https%3A%2F%2Fkozo.example/local';
  const { generation } = await page.ask('unlock', { owner });
  const scope = { owner, generation, ws: 'ws_private' };
  const marker = { path: 'kozo-backup/manifest.json', text: '{"format":"kozo-local-backup","version":1}' };
  const pickOne = async (command, target, file) => {
    page.tell(command, JSON.stringify({ ...target, local: true, uid: 1 }));
    const input = page.inputs.at(-1);
    input.files = [file];
    input.onchange();
    const picked = JSON.parse((await page.until((event) => event.host === 'picked')).value);
    assert.ok(picked.source, picked.error);
    return picked.source;
  };
  const assetSource = await pickOne('kozo.pick', scope, new File(['abc'], 'fixture.png', { type: 'image/png' }));
  const media = await page.ask('asset_stage', { ...scope, source: assetSource });
  assert.equal(media.ok, true, media.error);
  const { hash, ext } = media.asset;
  const assetPath = `assets/${hash.slice(0, 2)}/${hash}.${ext}`;
  const versions = [
    ['Private.md', `\uFEFF# T2\r\n![](${assetPath})\r\n`],
    ['Private.md', '\uFEFF# T1\r\n已提交\r\n'],
    ['Second.md', '# Another draft\r\n原稿\r\n'],
  ];
  const drafts = versions.map(([path, local_body], index) => ({
    path: `kozo-backup/records/${index + 1}.json`,
    text: JSON.stringify({ path, kind: 'doc', title: '', trashed: false, private: true, base_body: '', local_body,
      pending: [], assets: index === 0 ? [assetPath] : [] }),
  }));
  const blockSize = 1024 * 1024;
  const padding = { path: 'Padding.md', text: 'p'.repeat(blockSize - Buffer.byteLength(marker.text) - 1) };
  const split = { path: 'Split.md', text: '\uFEFF# A split BOM\r\n汉字\r\n' };
  const entries = [marker, { path: assetPath, asset: { hash, ext } }, padding, split, ...drafts];

  const started = await page.ask('zip_begin', { ...scope, backup: true, name: 'private.zip' });
  assert.equal(started.ok, true, started.error);
  const { manifest } = started;
  const added = await page.ask('zip_add', { ...scope, manifest, part: 0, entries });
  assert.equal(added.next_part, 1, added.error);
  const saved = await page.ask('zip_save', { ...scope, manifest, parts: 1 });
  assert.equal(saved.ok, true, saved.error);
  assert.equal(page.downloads.length, 1);
  assert.equal(page.downloads[0].name, 'private.zip');

  const restore = { ...scope, ws: 'local_restored', restore: true };
  const source = await pickOne('kozo.pick_import', restore, page.downloads[0]);
  trackBytes = true;
  reads.length = materialized.length = 0;
  const staged = await page.ask('zip_stage', { ...restore, source });
  assert.equal(staged.ok, true, staged.error);
  assert.deepEqual([staged.restore, staged.workspace_version, staged.remaining], [true, 0, entries.length]);
  console.log(`ZIP stage Blob reads: ${materialized.length} for ${reads.length} block lookups`);
  const stageReads = [...materialized];
  const stageBlocks = reads.map(([, index]) => Math.min(blockSize, page.downloads[0].size - index * blockSize));
  const request = { ...restore, manifest: staged.manifest, limit: 64, max_bytes: blockSize };
  const first = await page.ask('zip_page', request);
  assert.equal(first.ok, true, first.error);
  assert.equal(first.next, '3');
  assert.deepEqual(first.items, [
    { path: marker.path, kind: 'backup', content: marker.text },
    { path: assetPath, kind: 'asset', asset: media.asset },
    { path: padding.path, target_path: padding.path, kind: 'doc', content: padding.text },
  ]);
  reads.length = materialized.length = 0;
  const read = await page.ask('zip_page', { ...request, after: first.next });
  assert.equal(read.ok, true, read.error);
  assert.equal(read.next, '');
  assert.deepEqual(read.items, [
    { path: split.path, target_path: split.path, kind: 'doc', content: split.text },
    ...drafts.map(({ path, text }) => ({ path, kind: 'backup', content: text })),
  ]);
  const readIndexes = () => reads.map(([, index]) => index);
  assert.deepEqual(readIndexes(), [0, 1], 'one read per block, including a UTF-8 character split across blocks');
  assert.equal(reads[0][0], reads[1][0], 'all rows on the page were read from the staged text blob');
  console.log(`ZIP body page Blob reads: ${materialized.length} for ${reads.length} block lookups`);
  assert.deepEqual(stageReads, stageBlocks, 'materialize each ZIP block lookup once');
  assert.deepEqual(materialized, [blockSize, Buffer.byteLength(split.text + drafts.map(({ text }) => text).join('')) - 1],
    'materialize each text block once');
  check(`private ZIP Restore reads ${versions.length} numbered records and preserves the original Markdown bytes`,
    read.items.slice(1).map(({ content }) => {
      const { path, local_body } = JSON.parse(content);
      return [path, Buffer.from(local_body)];
    }), versions.map(([path, body]) => [path, Buffer.from(body)]));

  const chunks = idb.data.get('chunks');
  const blockKey = reads[1][0] + ':000000000001';
  const original = chunks.get(blockKey);
  chunks.set(blockKey, { ...original, bytes: new Blob([original.bytes.slice(0, 2), '!', original.bytes.slice(3)]) });
  const corrupt = await page.ask('zip_page', { ...request, after: first.next });
  assert.deepEqual([corrupt.ok, corrupt.error, corrupt.items], [false, 'checksum_mismatch', undefined]);
  idb.data.get('chunks').set(blockKey, original);
  console.log('ok   ZIP Restore rejects changed staged bytes');

  const locked = 'blocked:' + JSON.stringify([owner, restore.ws]);
  for (const [after, index] of [[first.next, 0], ['4', 1]]) {
    reads.length = 0;
    // A persisted revocation can reach the store before this page receives any broadcast.
    onRead = () => idb.data.get('access').set(locked, { key: locked });
    const denied = await page.ask('zip_page', { ...request, after });
    assert.deepEqual([denied.ok, denied.error, denied.items], [false, 'locked', undefined]);
    assert.deepEqual(readIndexes(), [index]);
    idb.data.get('access').delete(locked);
  }
  console.log('ok   ZIP Restore checks persisted revocation before the next block and before returning cached text');
}

const browserCache = new FakeCaches();
const shellDB = new FakeIndexedDB();
const origin = 'https://kozo.example';
const build = '1'.repeat(64);
const hash = (text) => createHash('sha256').update(text).digest('hex');
const paths = ['/', '/host.js', '/kozo.js', '/kozo_web.wasm', '/fonts/kozo-fonts.css', '/fonts/a.woff2'];
const manifest = { build, files: paths.map((path) => ({ path, sha256: hash('build:' + path) })) };
const shellFiles = (id) => (path) => new Response(path === '/offline-shell.json' ?
  JSON.stringify({ ...manifest, build: id }) : 'build:' + path,
  path === '/' ? { headers: { 'Content-Type': 'text/html; charset=utf-8' } } : undefined);
let network = shellFiles(build);
function workerOf(fetched = (path) => network(path), windows = async () => []) {
  const on = {};
  const ctx = {
    self: { addEventListener: (name, fn) => { on[name] = fn; }, location: { href: origin + '/sw.js', origin },
      clients: { matchAll: windows } },
    caches: browserCache, indexedDB: shellDB, IDBKeyRange, Response, URL, AbortController, setTimeout, clearTimeout, crypto: webcrypto, console,
    fetch: async (r) => fetched(new URL(typeof r === 'string' ? r : r.url).pathname),
  };
  ctx.importScripts = (name) => vm.runInContext(sourceOf(name), ctx);
  vm.createContext(ctx);
  vm.runInContext(sourceOf('sw.js'), ctx);
  return {
    async get(path, { mode = 'cors', clientId = 'c1', resultingClientId = '', method = 'GET' } = {}) {
      let answer;
      on.fetch({ request: { url: origin + path, method, mode, destination: '' }, clientId, resultingClientId,
        respondWith: (out) => { answer = out; } });
      if (!answer) return 'the browser’s own';
      try {
        const r = await answer;
        return r.ok ? r.text() : r.status;
      } catch (_) { return 'no answer'; }
    },
    async prepare(id) {
      return new Promise((resolve) => on.message({ data: { build: id }, ports: [{ postMessage: resolve }], waitUntil() {} }));
    },
  };
}
{
  const worker = workerOf();
  check('API and auth are left to the network', [
    await worker.get('/api/v1/auth/me'), await worker.get('/s/tok', { mode: 'navigate' }),
    await worker.get('/auth/github', { mode: 'navigate' }), await worker.get('/x', { method: 'PUT' }),
  ], Array(4).fill('the browser’s own'));
  check('verified shell includes every listed font', (await worker.prepare(build)).ready, true);
  network = () => { throw new Error('offline'); };
  check('offline workspace route opens the stored page', await worker.get('/w/ws_1/a.md', { mode: 'navigate', resultingClientId: 'c2' }), 'build:/');
  network = (path) => new Response('new:' + path);
  const restarted = workerOf();
  check('offline client retains its shell and font after worker restart', [
    await restarted.get('/kozo_web.wasm', { clientId: 'c2' }), await restarted.get('/fonts/a.woff2', { clientId: 'c2' }),
    await restarted.get('/other.js', { clientId: 'c2' }), await restarted.get('/kozo_web.wasm', { clientId: 'c3' }),
  ], ['build:/kozo_web.wasm', 'build:/fonts/a.woff2', 404, 'new:/kozo_web.wasm']);
  const mismatch = '2'.repeat(64);
  network = (path) => new Response(path === '/offline-shell.json' ? JSON.stringify({ ...manifest, build: mismatch })
    : path === '/fonts/a.woff2' ? 'different' : 'build:' + path);
  check('mismatched font does not publish its shell', (await restarted.prepare(mismatch)).error, 'shell_integrity');
  network = () => new Response(null, { status: 503 });
  check('gateway failure falls back to the last complete build', await restarted.get('/', { mode: 'navigate' }), 'build:/');
  check('unknown local-media route is handled without network', await restarted.get('/_kozo_local_media/unknown'), 404);
}

{
  const original = 'kozo-shell-' + build;
  shellDB.data.get('shell').delete(original + ':/');
  shellDB.data.get('shell').delete(original + ':/fonts/a.woff2');
  check('a published shell with a missing root or font is fetched and verified again',
    [(await workerOf(shellFiles(build)).prepare(build)).ready, shellDB.data.get('shell').has(original + ':/'),
      shellDB.data.get('shell').has(original + ':/fonts/a.woff2')], [true, true, true]);
  const build2 = '3'.repeat(64);
  const files = shellFiles(build2);
  let stalled;
  const reachedFont = new Promise((resolve) => { stalled = resolve; });
  let finish;
  const interrupted = new Promise((resolve) => { finish = resolve; });
  let offline = false;
  const old = workerOf(async (path) => {
    if (offline) throw new Error('offline');
    if (path === '/fonts/a.woff2') {
      stalled();
      await interrupted;
      return new Response(null, { status: 503 });
    }
    return files(path);
  });
  const attempted = old.prepare(build2);
  await reachedFont;
  check('a second worker can publish the complete set while an older fetch is pending',
    (await workerOf(files).prepare(build2)).ready);
  finish();
  const failed = await attempted;
  offline = true;
  check('a late failed preparation cannot delete the currently published set',
    [failed.error, await old.get('/w/ws_1/a.md', { mode: 'navigate' })], ['shell_unavailable', 'build:/']);
  check('the failed cleanup left the exact file set under its pointer',
    [...shellDB.data.get('shell').keys()].filter((key) => key.startsWith('kozo-shell-' + build2 + ':')).length, paths.length);

  let aboutToPublish;
  const wroteFiles = new Promise((resolve) => { aboutToPublish = resolve; });
  let publish;
  const waitForPublication = new Promise((resolve) => { publish = resolve; });
  const late = '4'.repeat(64);
  const newer = '5'.repeat(64);
  const candidate = workerOf(shellFiles(late), async () => {
    aboutToPublish();
    await waitForPublication;
    return [];
  }).prepare(late);
  await wroteFiles;
  check('a concurrent complete build can publish and reclaim another candidate',
    (await workerOf(shellFiles(newer)).prepare(newer)).ready);
  publish();
  const stale = await candidate;
  check('a candidate removed before publication cannot replace the complete pointer',
    [stale.error, shellDB.data.get('meta').get('offline-shell')?.value,
      shellDB.data.get('shell').has('kozo-shell-' + newer + ':/')], ['shell_incomplete', 'kozo-shell-' + newer, true]);

  // Online-booted client falls back to verified shell font binaries (not CSS or JS/Wasm) when offline or on 503.
  network = () => { throw new Error('offline'); };
  check('online-booted tab falls back to verified /fonts/*.woff2 offline without serving mismatched CSS/Wasm',
    [await workerOf().get('/fonts/a.woff2', { clientId: 'online-tab' }),
      await workerOf().get('/fonts/kozo-fonts.css', { clientId: 'online-tab' }),
      await workerOf().get('/kozo_web.wasm', { clientId: 'online-tab' })],
    ['build:/fonts/a.woff2', 'no answer', 'no answer']);
}

// Scoped 401 expiry notifies both originating and sibling tabs with unauthenticated instead of wedging,
// and small scoped sync writes inherit keepalive on pagehide.
{
  const idb = new FakeIndexedDB();
  const Channel = channels();
  const seenKeepalive = [];
  const a = pageOf({
    idb, Channel,
    fetched: async (path, init) => {
      seenKeepalive.push([path, !!init.keepalive]);
      if (path === '/auth/refresh') return { status: 401, ok: false, text: async () => '{}' };
      return { status: 401, ok: false, text: async () => '{"code":"unauthenticated"}' };
    },
  });
  const b = pageOf({ idb, Channel });
  await a.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{"id":"usr_1"}}' });
  const ga = (await a.ask('unlock', { owner: lin })).generation;
  await b.ask('unlock', { owner: lin });
  a.fire('pagehide');
  a.tell('kozo.request', JSON.stringify({
    id: 50, method: 'POST', path: '/api/v1/workspaces/ws_1/sync/push', body: '{"ok":1}',
    owner: lin, ws: 'ws_1', generation: ga, server_ws: 'ws_1',
  }));
  const ans = await a.until((x) => x.id === 50);
  const tabAUnauth = await a.until((x) => x.unauthenticated === true);
  const tabBUnauth = await b.until((x) => x.unauthenticated === true);
  check('scoped 401 notifies both originating and sibling tabs and keeps small writes keepalive on pagehide',
    [ans.status, tabAUnauth.unauthenticated, tabBUnauth.unauthenticated, seenKeepalive[0]],
    [401, true, true, ['/api/v1/workspaces/ws_1/sync/push', true]]);
}

// Explicit logout in tab A must NOT broadcast unauthenticated (session expired) to sibling tab B.
{
  const idb = new FakeIndexedDB();
  const Channel = channels();
  const a = pageOf({
    idb, Channel,
    fetched: async () => ({ status: 204, ok: true, text: async () => '' }),
  });
  const b = pageOf({ idb, Channel });
  await a.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{"id":"usr_1"}}' });
  await a.ask('unlock', { owner: lin });
  await b.ask('unlock', { owner: lin });
  a.tell('kozo.request', JSON.stringify({ id: 51, method: 'POST', path: '/auth/logout', body: '' }));
  const logoutAns = await a.until((x) => x.id === 51);
  await new Promise((r) => setTimeout(r, 20));
  const rawB = b.said('kozo.answers');
  const bHeard = rawB ? JSON.parse(rawB) : [];
  check('explicit logout does not broadcast unauthenticated to sibling tab',
    [logoutAns.status, bHeard.some((x) => x.unauthenticated === true)],
    [204, false]);
}

// beforeunload keeps keepalive=true for immediate async scoped flush writes, then resets leaving=false if canceled.
{
  const idb = new FakeIndexedDB();
  const seenKeepalive = [];
  const a = pageOf({
    idb,
    fetched: async (path, init) => {
      seenKeepalive.push([path, Boolean(init.keepalive)]);
      return { status: 200, ok: true, text: async () => '{}' };
    },
  });
  await a.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{"id":"usr_1"}}' });
  const ga = (await a.ask('unlock', { owner: lin })).generation;
  a.tell('kozo.unsaved', '1');
  a.fire('beforeunload', { preventDefault() {}, returnValue: undefined });
  a.tell('kozo.request', JSON.stringify({
    id: 52, method: 'POST', path: '/api/v1/workspaces/ws_1/sync/push', body: '{"ok":2}',
    owner: lin, ws: 'ws_1', generation: ga, server_ws: 'ws_1',
  }));
  const immediateAns = await a.until((x) => x.id === 52);
  await new Promise((r) => setTimeout(r, 3300));
  a.tell('kozo.request', JSON.stringify({
    id: 53, method: 'POST', path: '/api/v1/workspaces/ws_1/sync/push', body: '{"ok":3}',
    owner: lin, ws: 'ws_1', generation: ga, server_ws: 'ws_1',
  }));
  const laterAns = await a.until((x) => x.id === 53);
  check('beforeunload preserves keepalive for immediate flush then resets leaving if canceled',
    [immediateAns.status, seenKeepalive[0], laterAns.status, seenKeepalive[1]],
    [200, ['/api/v1/workspaces/ws_1/sync/push', true], 200, ['/api/v1/workspaces/ws_1/sync/push', false]]);
}

// asset_save and asset_copy deliver exact bytes, preserve Safari/Chrome user activation via sync clipboard.write, and enforce scope/missing checks.
{
  const idb = new FakeIndexedDB();
  let syncWriteCalls = 0;
  const writtenItems = [];
  class FakeClipboardItem {
    constructor(items) { this.items = items; }
  }
  const clipboard = {
    write(items) {
      syncWriteCalls += 1;
      return Promise.all(items.map(async (it) => {
        const blob = await it.items['image/png'];
        writtenItems.push({ type: blob.type, bytes: new Uint8Array(await blob.arrayBuffer()) });
      }));
    },
  };
  const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4]);
  const p = pageOf({ idb, clipboard, ClipboardItem: FakeClipboardItem });
  await p.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{"id":"usr_1"}}' });
  const gen = (await p.ask('unlock', { owner: lin })).generation;
  const scope = { owner: lin, ws: 'ws_1', generation: gen };
  const hash = createHash('sha256').update(pngBytes).digest('hex');
  const blobId = 'blob-png-1';
  const objKey = JSON.stringify([lin, 'ws_1', hash, 'png']);
  const chunkKey = `${blobId}:${'0'.padStart(12, '0')}`;
  idb.data.get('chunks').set(chunkKey, { key: chunkKey, bytes: new Blob([pngBytes]) });
  idb.data.get('objects').set(objKey, {
    key: objKey, hash, ext: 'png', size: pngBytes.length, mime: 'image/png', kind: 'asset', blob: blobId,
  });

  // 1. Download via asset_save delivers exact bytes with sanitized filename.
  const saveRes = await p.ask('asset_save', { ...scope, hash, ext: 'png', name: '../晨光/书桌:1.png' });
  const dl = p.downloads.at(-1);
  const dlBytes = dl ? [...new Uint8Array(await dl.arrayBuffer())] : [];
  check('asset_save delivers exact original bytes and sanitizes download filename',
    [saveRes.ok, saveRes.name, dl?.name, dlBytes],
    [true, '晨光-书桌-1.png', '晨光-书桌-1.png', [...pngBytes]]);

  // 2. Copy via asset_copy invokes navigator.clipboard.write synchronously before tell() returns.
  const beforeCalls = syncWriteCalls;
  const copyId = 9001;
  p.tell('kozo.store', JSON.stringify({ id: copyId, op: 'asset_copy', ...scope, hash, ext: 'png' }));
  const calledSynchronously = syncWriteCalls === beforeCalls + 1;
  const copyRes = await p.until((a) => a.store === copyId);
  check('asset_copy invokes clipboard.write synchronously in user gesture and writes exact PNG bytes',
    [calledSynchronously, copyRes.ok, writtenItems.length, writtenItems[0]?.type, [...(writtenItems[0]?.bytes || [])]],
    [true, true, 1, 'image/png', [...pngBytes]]);

  // 3. Missing asset and unavailable clipboard return clean errors.
  const missingHash = 'f'.repeat(64);
  const missingSave = await p.ask('asset_save', { ...scope, hash: missingHash, ext: 'png', name: 'missing.png' });
  const missingCopy = await p.ask('asset_copy', { ...scope, hash: missingHash, ext: 'png' });
  const noClip = pageOf({ idb });
  const gen2 = (await noClip.ask('unlock', { owner: lin })).generation;
  const unavailCopy = await noClip.ask('asset_copy', { owner: lin, ws: 'ws_1', generation: gen2, hash, ext: 'png' });
  check('asset_save and asset_copy fail cleanly on missing asset or missing clipboard API',
    [missingSave.ok, missingSave.error, missingCopy.ok, missingCopy.error, unavailCopy.ok, unavailCopy.error],
    [false, 'missing_asset', false, 'missing_asset', false, 'clipboard_unavailable']);
}

// A network that is there and answers nothing ends the transfer, so the workspace can try again.
{
  const idb = new FakeIndexedDB();
  const silent = (_path, init) => new Promise((_, reject) => {
    init.signal.addEventListener('abort', () => reject(init.signal.reason), { once: true });
  });
  // Answers the start of the body and then nothing.
  const halfway = async (_path, init) => new Response(new ReadableStream({
    start(out) {
      out.enqueue(new Uint8Array([35]));
      init.signal.addEventListener('abort', () => out.error(init.signal.reason), { once: true });
    },
  }));
  const bytes = new Uint8Array([1, 2, 3, 4]);
  const hash = createHash('sha256').update(bytes).digest('hex');
  for (const [label, fetched] of [['silent', silent], ['half-open', halfway]]) {
    const p = pageOf({ idb, fetched, script: src.replace('readWait = 60_000', 'readWait = 50').replace('partWait = 300_000', 'partWait = 50') });
    await p.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{"id":"usr_1"}}' });
    const generation = (await p.ask('unlock', { owner: lin })).generation;
    const scope = { owner: lin, ws: 'ws_1', server_ws: 'ws_1', generation };
    idb.data.get('chunks').set(`blob-part:${'0'.padStart(12, '0')}`, { key: `blob-part:${'0'.padStart(12, '0')}`, bytes: new Blob([bytes]) });
    const key = JSON.stringify([lin, 'ws_1', hash, 'png']);
    idb.data.get('objects').set(key, { key, hash, ext: 'png', size: bytes.length, mime: 'image/png', kind: 'asset', blob: 'blob-part' });
    const sent = await p.ask('asset_send', { ...scope, upload_id: 'a'.repeat(32), sha256: hash, ext: 'png', offset: 0, length: bytes.length });
    const body = await p.ask('body_fetch', { ...scope, url: '/api/v1/workspaces/ws_1/sync/content/x/' + hash, sha256: hash, size: 4 });
    const other = 'b'.repeat(64);
    const asset = await p.ask('asset_stage', { ...scope, remote: {
      url: `/api/v1/workspaces/ws_1/assets/${other}.png?epoch=e1&seq=2&commit_id=c2`, sha256: other, ext: 'png', size: 4 } });
    check(`a ${label} network ends an upload, a document and an original as offline`,
      [sent, body, asset].map((a) => [a.ok, a.error]), [[false, 'offline'], [false, 'offline'], [false, 'offline']]);
  }
}

if (failed) process.exit(1);
console.log('kozo.js, sw.js: all passed');
process.exit(0);
