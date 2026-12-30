// kozo.js and sw.js, run in node against the files themselves:
//   node ui/packages/kozo_web/test/kozo_js_test.mjs
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { createHash, webcrypto } from 'node:crypto';
import { FakeCaches, FakeIndexedDB, IDBKeyRange, channels } from './fake_browser.mjs';

const sourceOf = (name) => readFileSync(new URL('../web/' + name, import.meta.url), 'utf8');
const src = ['local_disk.js', 'local_files.js', 'kozo.js'].map(sourceOf).join('\n');
const el = () => ({ style: {}, appendChild() {}, addEventListener() {}, remove() {}, click() {} });

// A page of the browser: `tell` and the answers the program would read; `fetched` answers its requests.
const pageOf = ({ idb, Channel, fetched = () => new Promise(() => {}), EventSource, pathname = '/', search = '', hash = '', sessionStore } = {}) => {
  const H = {};
  const listeners = {};
  const on = (n, f) => { (listeners[n] = listeners[n] || []).push(f); };
  const replaced = [];
  const assigned = [];
  const inputs = [];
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
    URL, URLSearchParams, TextEncoder, AbortController, setTimeout, clearTimeout, console, fetch: fetched, IDBKeyRange, EventSource, crypto: webcrypto,
  };
  if (idb) ctx.indexedDB = idb;
  if (Channel) ctx.BroadcastChannel = Channel;
  ctx.window.document = ctx.document;
  vm.createContext(ctx);
  vm.runInContext(src, ctx);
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
    location,
    replaced,
    assigned,
    inputs,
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

// --- the store ---
{
  const idb = new FakeIndexedDB();
  const a = pageOf({ idb });
  const key = `${lin}/ws_1/notes%2F%E7%BA%B8.md`;
  const r = await a.ask('commit', { put: [doc(key, '纸 "与" 字\r\n'), doc(`${lin}/ws_1/clean.md`, 'x', { dirty: false })], del: [] });
  check('a commit is kept, each record numbered', [r.ok, r.seqs], [true, [1, 2]]);
  await a.ask('keep_folder', { key: `${lin}/ws_1/`, value: '{"docs":[]}' });
  await a.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '{"user":{}}' });
  // Another page, later: the same device.
  const b = pageOf({ idb });
  const open = await b.ask('open', { owner: lin });
  check('read again whole where it is unsent, its head only where it is not', open.docs.map((d) => [d.key, d.dirty, d.body]), [[`${lin}/ws_1/clean.md`, false, ''], [key, true, '纸 "与" 字\r\n']]);
  check('folders too', open.folders.length, 1);
  check('one document', (await b.ask('get', { key: `${lin}/ws_1/clean.md` })).doc.body, 'x');
  check('none', (await b.ask('get', { key: 'nothing' })).doc, null);
  check('who was signed in', (await b.ask('session', { key: 'https%3A%2F%2Fkozo.example' })).value, '{"user":{}}');
  // Another person on the same device, whose id starts as hers does.
  const m = await b.ask('open', { owner: mira });
  check('nothing of it is another person\'s', [m.docs, m.folders], [[], []]);
  await b.ask('commit', { put: [doc(`${mira}/ws_1/a.md`, 'mira', { dirty: false })], del: [] });
  await b.ask('forget', { owner: lin });
  const left = await b.ask('open', { owner: lin });
  check('signing out forgets what the server has, keeps what it does not', [left.docs.map((d) => d.key), left.folders], [[key], []]);
  check('and nothing of anyone else\'s', (await b.ask('open', { owner: mira })).docs.length, 1);
  check('signed out: no session', [(await b.ask('keep_session', { key: 'https%3A%2F%2Fkozo.example', value: '' })).ok, (await b.ask('session', { key: 'https%3A%2F%2Fkozo.example' })).value], [true, '']);
}

// --- two pages ---
{
  const idb = new FakeIndexedDB();
  const Channel = channels();
  const [a, b] = [pageOf({ idb, Channel }), pageOf({ idb, Channel })];
  const key = `${lin}/ws_1/a.md`;
  await a.ask('commit', { put: [doc(key, 'from a')], del: [] });
  const told = await b.until((x) => x.stored);
  check('the other page is told what was written', [told.stored.key, told.stored.body, told.stored.seq], [key, 'from a', 1]);
  const other = `${lin}/ws_1/b.md`;
  const refused = await b.ask('commit', { put: [doc(other, 'b too'), doc(key, 'from b')], del: [] });
  check('unsent words of one page are not written over by the other', [refused.ok, refused.clash.map((d) => d.body)], [false, ['from a']]);
  check('and nothing of that commit is there', (await b.ask('get', { key: other })).doc, null);
  const merged = await b.ask('commit', { put: [doc(key, 'from a and b', { seq: 1 })], del: [] });
  check('made on what is there it is kept', merged.ok);
  const again = await a.ask('commit', { put: [doc(key, 'a on', { seq: 1 })], del: [] });
  check('and the first page is refused in its turn', again.clash && again.clash[0].seq, 2);
  await a.ask('keep_session', { key: 'k', value: '{"user":{"id":"usr_1"}}' });
  await a.ask('keep_session', { key: 'k', value: '{"leaving":true}' });
  await a.ask('keep_session', { key: 'k', value: '' });
  const outs = [await b.until((x) => x.host === 'signed_out'), await b.until((x) => x.host === 'signed_out')];
  check('signed out in one page: said to the other, a sign-in is not', [outs.map((x) => x.value), b.heard().some((x) => x.host)], [['leaving', ''], false]);
  // Both at once: one of them, whole.
  const k2 = `${lin}/ws_1/race.md`;
  const both = await Promise.all([a.ask('commit', { put: [doc(k2, 'A')], del: [] }), b.ask('commit', { put: [doc(k2, 'B')], del: [] })]);
  check('two commits at the same moment: one is kept, the other refused', both.map((x) => !!x.ok).sort(), [false, true]);
  // Let go of: told, with where it went; not where the other page has written since.
  await b.ask('commit', { put: [doc(`${lin}/ws_1/c.md`, 'from a and b')], del: [{ key, to: `${lin}/ws_1/c.md`, seq: 2 }] });
  const gone = await a.until((x) => x.unstored);
  check('a renamed one is told', [gone.unstored, gone.to], [key, `${lin}/ws_1/c.md`]);
  await a.ask('commit', { put: [], del: [{ key: `${lin}/ws_1/c.md`, to: '', seq: 0 }] });
  check('unsent words another page has there are not deleted', (await a.ask('get', { key: `${lin}/ws_1/c.md` })).doc.body, 'from a and b');
}

// --- best effort ---
{
  const a = pageOf();
  const r = await a.ask('commit', { put: [doc('k', 'x')], del: [] });
  check('no IndexedDB: answered, not thrown', [r.ok, typeof r.error], [false, 'string']);
  check('opened all the same', (await a.ask('open', { owner: lin })).ok, false);
  const idb = new FakeIndexedDB();
  idb.broken = 'a private window';
  check('one that does not open', (await pageOf({ idb }).ask('commit', { put: [doc('k', 'x')], del: [] })).ok, false);
  const full = new FakeIndexedDB();
  const p = pageOf({ idb: full });
  await p.ask('commit', { put: [doc(`${lin}/w/old.md`, 'o'.repeat(500), { dirty: false }), doc(`${lin}/w/mine.md`, 'unsent')], del: [] });
  const measured = new FakeIndexedDB();
  await pageOf({ idb: measured }).ask('commit', {
    put: [doc(`${lin}/w/mine.md`, 'unsent'), doc(`${lin}/w/new.md`, 'n'.repeat(300))],
  });
  full.room = measured.size(measured.data);
  const made = await p.ask('commit', { put: [doc(`${lin}/w/new.md`, 'n'.repeat(300))], del: [] });
  check('full: room is made of what the server has', [made.ok, (await p.ask('get', { key: `${lin}/w/old.md` })).doc, (await p.ask('get', { key: `${lin}/w/mine.md` })).doc.body], [true, null, 'unsent']);
  const no = await p.ask('commit', { put: [doc(`${lin}/w/mine.md`, 'changed'), doc(`${lin}/w/huge.md`, 'h'.repeat(5000))], del: [] });
  check('no room at all: no write becomes visible, old data stays', [
    no.ok, no.error, (await p.ask('get', { key: `${lin}/w/new.md` })).doc.body.length,
    (await p.ask('get', { key: `${lin}/w/mine.md` })).doc.body,
    (await p.ask('get', { key: `${lin}/w/huge.md` })).doc,
  ], [false, 'quota', 300, 'unsent', null]);
  full.room = Infinity;
  check('room again: kept again', (await p.ask('commit', { put: [doc(`${lin}/w/huge.md`, 'h')], del: [] })).ok);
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
  let source;
  const p = pageOf({ EventSource: class { constructor() { source = this; this.on = {}; } addEventListener(n, f) { this.on[n] = f; } close() {} } });
  p.tell('kozo.subscribe', 'ws_1');
  check('every event the program reads is followed', Object.keys(source.on), ['doc.changed', 'doc.moved', 'doc.deleted', 'folder.moved', 'folder.deleted', 'workspace.changed']);
  source.onopen();
  const before = p.heard().length;
  source.onopen();
  check('followed again after a gap: said', [before, p.heard().map((x) => x.host)], [0, ['resumed']]);
  // SSE carries the EventSource's originating workspace even if another subscribe happens later.
  const firstSource = source;
  p.tell('kozo.subscribe', 'ws_2');
  firstSource.on['doc.deleted']({ data: '{"path":"a.md"}' });
  const sseMsg = await p.until((x) => x.sse);
  check('SSE carries its connection originating workspace', [sseMsg.ws, sseMsg.event], ['ws_1', 'doc.deleted']);

  // Concurrent pick uploads preserve (ws, uid) independently; drop upload freezes currentRoute (ws, docPath).
  const up = pageOf({
    pathname: '/w/ws_1/notes/left.md',
    fetched: async (path) => reply(201, JSON.stringify({ path })),
  });
  up.tell('kozo.pick', 'ws_1\n11');
  up.tell('kozo.pick', 'ws_2\n12');
  up.inputs[0].files = [{ name: 'a.png', type: 'image/png' }];
  up.inputs[1].files = [{ name: 'b.png', type: 'image/png' }];
  up.inputs[1].onchange();
  up.inputs[0].onchange();
  const ansB = await up.until((x) => x.upload === 'b.png');
  const ansA = await up.until((x) => x.upload === 'a.png');
  check('concurrent pick uploads keep distinct (ws, uid)', [[ansA.ws, ansA.uid, ansA.target_path], [ansB.ws, ansB.uid, ansB.target_path]], [['ws_1', 11, ''], ['ws_2', 12, '']]);
  up.tell('kozo.route', '/w/ws_2/notes/right.md');
  up.fire('drop', { preventDefault() {}, dataTransfer: { files: [{ name: 'c.png', type: 'image/png' }] } });
  const ansC = await up.until((x) => x.upload === 'c.png');
  check('drop upload freezes current route (ws, target_path)', [ansC.ws, ansC.uid, ansC.target_path], ['ws_2', 0, 'notes/right.md']);

  // kozo.pick_import opens a native file input filtered to Markdown & ZIP and imports selected files.
  const imp = pageOf({
    fetched: async (path, init) => reply(201, JSON.stringify({ path, body: init.body })),
  });
  imp.tell('kozo.pick_import', 'ws_personal');
  check('pick_import creates multiple .md/.markdown/.zip input', [imp.inputs.length, imp.inputs[0].multiple, imp.inputs[0].accept], [1, true, '.md,.markdown,.zip']);
  imp.inputs[0].files = [{ name: 'note.md', type: 'text/markdown', async text() { return '# Hello\n'; } }];
  imp.inputs[0].onchange();
  const ansImp = await imp.until((x) => x.import === 'note.md');
  check('pick_import sends import.markdown for chosen file', [ansImp.ws, ansImp.status], ['ws_personal', 201]);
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
  const result = await a.ask('commit', { ...ca, put: [doc(key, 'base', { dirty: false })] });
  check('sync clean commit is durable', [result.ok, result.seqs?.length], [true, 1]);
  check('stale sync write conflicts with clean head', (await b.ask('commit', { ...cb, put: [doc(key, 'stale')] })).clash?.[0]?.body, 'base');
  check('compare delete before publishing tombstone', (await b.ask('commit', { ...cb, del: [{ key, seq: 0 }] })).ok, false);
  await a.ask('commit', { ...ca, del: [{ key, seq: result.seqs[0] }] });
  check('deleted sync key still rejects a blind recreate', (await b.ask('commit', { ...cb, put: [doc(key, 'stale')] })).ok, false);
  check('shared workspace lock persists across pages', [
    (await a.ask('lock', { ...ca })).ok,
    (await b.ask('get', { ...cb, key })).error,
  ], [true, 'locked']);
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
}

if (failed) process.exit(1);
console.log('kozo.js, sw.js: all passed');
process.exit(0);
