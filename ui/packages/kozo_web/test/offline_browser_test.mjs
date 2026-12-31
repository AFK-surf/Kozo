// KOZO_PLAYWRIGHT=/path/to/playwright-core/index.mjs KOZO_CHROME=/path/to/chrome-headless-shell
// node --test ui/packages/kozo_web/test/offline_browser_test.mjs
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

const scripts = ['host.js', 'vendor/sha256.js', 'vendor/zip-core.min.js', 'local_disk.js', 'local_files.js', 'kozo.js'];
const hash = (bytes) => createHash('sha256').update(bytes).digest('hex');
const html = (build) => '<!doctype html><meta charset="utf-8"><meta name="kozo-build" content="' + build + '">' +
  '<base href="/"><link rel="stylesheet" href="/fonts/kozo-fonts.css">' +
  scripts.map((name) => '<script defer src="/' + name + '"></script>').join('') +
  '<button id="pick">Choose file</button>';

test('Chromium IndexedDB upgrade, transaction abort, offline restart, tab CAS, range and ZIP', { timeout: process.env.KOZO_CORPUS ? 360_000 : 120_000 }, async () => {
  const { chromium } = await import(process.env.KOZO_PLAYWRIGHT || 'playwright-core');
  const corpus = process.env.KOZO_CORPUS;
  const expected = corpus ? JSON.parse(await readFile(process.env.KOZO_CORPUS_MANIFEST, 'utf8')) : null;
  const files = new Map();
  const preload = ['sw.js', ...scripts.slice(1)];
  for (const name of preload) files.set('/' + name, await readFile(new URL('../web/' + name, import.meta.url)));
  files.set('/host.js', 'window.__mbhost = {requestFrame(){}}');
  files.set('/kozo_web.wasm', Buffer.from([0, 97, 115, 109, 1, 0, 0, 0]));
  files.set('/fonts/kozo-fonts.css', '@font-face{font-family:offline;src:url("a.woff2")}');
  files.set('/fonts/a.woff2', 'font-fixture');
  const build = hash(JSON.stringify([...files].map(([path, body]) => [path, hash(body)])));
  files.set('/', html(build));
  const manifest = JSON.stringify({ build, files: [...files].map(([path, body]) => ({ path, sha256: hash(body) })) });
  files.set('/offline-shell.json', manifest);
  const fixture = Buffer.alloc(32 * 1024 * 1024 + 37);
  for (let i = 0; i < fixture.length; i++) fixture[i] = (i + (i >>> 20)) % 251;
  const fixtureHash = hash(fixture);
  const oldBody = '\uFEFF# V1\r\n\r\nold **raw**\r\n';
  const upPath = '/api/v1/workspaces/ws_1/stages/' + '1'.repeat(32) + '/parts/1048576';
  const bodyPath = '/api/v1/workspaces/ws_1/sync/content/' + hash(oldBody);
  const remoteBytes = fixture.subarray(0, 3 * 1024 * 1024 + 37);
  const remoteHash = hash(remoteBytes);
  const remotePath = '/api/v1/workspaces/ws_1/assets/' + remoteHash + '.webm';
  const remoteURL = remotePath + '?epoch=epoch_history&seq=41&commit_id=commit_original';
  const pullPath = '/api/v1/workspaces/ws_1/sync/pull';
  const eventsPath = '/api/v1/workspaces/ws_1/events';
  let sseClosed;
  const sseDone = new Promise((resolve) => { sseClosed = resolve; });
  let loginEnded = false;
  let authenticatedUser = 'usr_lin';
  let pullCalls = 0;
  const scopedCalls = [];
  const scopePaths = ['/api/v1/auth/providers', '/api/v1/system/health', '/api/v1/workspaces/ws_1', '/api/v1/sync/workspaces', '/api/v1/sync/tokens',
    '/api/v1/tokens', '/api/v1/tokens/status', '/api/v1/tokens/pat_1', '/api/v1/invites/accept'];
  const assetReads = [];
  let networkLocalRoutes = 0;
  let uploadCalls = 0;
  const server = createServer(async (req, res) => {
    const path = new URL(req.url, 'http://localhost').pathname;
    if (path.startsWith('/_kozo_local_')) {
      networkLocalRoutes++;
      res.writeHead(500).end();
      return;
    }
    if (path === '/api/v1/auth/me') {
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ user: { id: authenticatedUser } }));
      return;
    }
    if (path === '/auth/refresh' && loginEnded) {
      res.writeHead(401).end('{"code":"unauthenticated"}');
      return;
    }
    if (path === upPath || path === bodyPath || path === remotePath || path === pullPath || path === eventsPath) {
      if (req.headers['x-kozo-expected-user'] !== authenticatedUser) {
        res.writeHead(409, { 'Content-Type': 'application/json' }).end('{"code":"account_changed"}');
        return;
      }
    }
    if (scopePaths.includes(path)) {
      scopedCalls.push([req.method, path, req.headers['x-kozo-expected-user']]);
      res.writeHead(200).end('{}');
      return;
    }
    if (path === eventsPath) {
      res.once('close', sseClosed);
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      res.write('event: workspace.changed\ndata: {"reason":"resync"}\n\n');
      return;
    }
    if (path === pullPath) {
      if (loginEnded) { res.writeHead(401).end('{"code":"unauthenticated"}'); return; }
      pullCalls++;
      res.writeHead(200).end('{"status":"ok"}');
      return;
    }
    if (path === remotePath) {
      const range = req.headers.range;
      assetReads.push([req.url, range || '']);
      // Removed from the latest view. Only the published ancestor serves it.
      if (req.url !== remoteURL) { res.writeHead(404).end(); return; }
      if (!range) { res.writeHead(200).end(remoteBytes.subarray(0, 2 * 1024 * 1024 + 10)); return; }
      const from = Number(/bytes=(\d+)-/.exec(range)?.[1]);
      res.writeHead(206, { 'Content-Range': 'bytes ' + from + '-' + (remoteBytes.length - 1) + '/' + remoteBytes.length })
        .end(remoteBytes.subarray(from));
      return;
    }
    if (path === upPath && req.method === 'PUT') {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      uploadCalls++;
      const good = Buffer.concat(chunks).equals(fixture.subarray(1048576, 2097152));
      res.writeHead(good ? 200 : 400).end('{"next_offset":2097152}');
      return;
    }
    if (path === bodyPath) { res.writeHead(200).end(oldBody); return; }
    if (path === '/seed') { res.writeHead(200, { 'Content-Type': 'text/html' }).end('<!doctype html>'); return; }
    const file = files.get(path.startsWith('/w/') ? '/' : path);
    if (file === undefined) { res.writeHead(404).end(); return; }
    const type = path.endsWith('.js') ? 'text/javascript' : path.endsWith('.json') ? 'application/json'
      : path.endsWith('.css') ? 'text/css' : path.endsWith('.woff2') ? 'font/woff2' : 'text/html';
    res.writeHead(200, { 'Content-Type': type, 'Cache-Control': 'no-store' }).end(file);
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const dir = await mkdtemp(join(tmpdir(), 'kozo-browser-'));
  const origin = 'http://127.0.0.1:' + server.address().port;
  const owner = encodeURIComponent(origin) + '/usr_lin';
  const ws = 'ws_1';
  const oldKey = owner + '/' + ws + '/old.md';
  const spaceKey = owner + '/' + ws + '/%00sync%2Fspace';
  const syncKey = owner + '/' + ws + '/%00sync%2Fdoc%2Fd1';
  const original = { key: oldKey, seq: 7, dirty: true, head: '{"sent":["original"],"pending_create":true}', body: oldBody, updated: 0, by: 'v1' };
  const profile = join(dir, 'profile');
  const open = () => chromium.launchPersistentContext(profile, {
    executablePath: process.env.KOZO_CHROME, headless: true, acceptDownloads: true, args: ["--autoplay-policy=no-user-gesture-required"],
  });
  const record = (key, body, seq = 0) => ({ key, head: '{"kind":"doc"}', body, seq, dirty: true, updated: 0 });
  const initialize = async (page, url = origin) => {
    await page.goto(url);
    await page.waitForFunction(() => window.__mbhost?.appCalls);
    await page.evaluate(() => {
      window.listenKozo = (test) => new Promise((resolve) => {
        const read = () => {
          window.kozoHeard ||= [];
          const text = __mbhost.appCalls.said('kozo.answers');
          if (text) kozoHeard.push(...JSON.parse(text));
          const i = kozoHeard.findIndex(test);
          if (i !== -1) return resolve(kozoHeard.splice(i, 1)[0]);
          setTimeout(read, 5);
        };
        read();
      });
      window.kozoStore = async (a) => {
        const id = window.kozoRequest = (window.kozoRequest || 0) + 1;
        __mbhost.appCalls.tell('kozo.store', JSON.stringify({ ...a, id }));
        return listenKozo((reply) => reply.store === id);
      };
    });
  };
  const ask = (page, op, args = {}) => page.evaluate((a) => window.kozoStore(a), { op, ...args });
  const archiveStage = (page, scope, manifest) => page.evaluate((c) => {
    const { importKey, transact, asked, below } = KozoDisk;
    const key = importKey(c);
    return transact(['archives', 'chunks'], 'readonly', async (archives, chunks) => {
      const [header, parts, marker, blocks] = await Promise.all([
        asked(archives.get(key)), asked(archives.count(below(key + ':'))),
        asked(archives.get('export-stage:' + key)), asked(chunks.count()),
      ]);
      return { present: Boolean(header), parts, leased: Boolean(marker), blocks };
    });
  }, { ...scope, manifest });
  const range = (page, url, range) => page.evaluate(async ({ url, range }) => {
    const r = await fetch(url, { headers: { Range: range } });
    return { status: r.status, range: r.headers.get('Content-Range'), bytes: [...new Uint8Array(await r.arrayBuffer())] };
  }, { url, range });
  const pick = async (page, scope, path) => {
    await page.evaluate((c) => document.querySelector('#pick').onclick =
      () => __mbhost.appCalls.tell('kozo.pick', JSON.stringify({ ...c, local: true, uid: 51, object_id: 'd1', object_generation: 73 })), scope);
    const [choose] = await Promise.all([page.waitForEvent('filechooser'), page.locator('#pick').click()]);
    await choose.setFiles(path);
    const event = await page.evaluate(() => listenKozo((a) => a.host === 'picked'));
    return JSON.parse(event.value);
  };

  let ctx;
  try {
    ctx = await open();
    const a = ctx.pages()[0];
    await a.goto(origin + '/seed');
    await a.evaluate((r) => new Promise((resolve, reject) => {
      const req = indexedDB.open('kozo_offline_v1', 1);
      req.onerror = () => reject(req.error);
      req.onupgradeneeded = () => {
        for (const name of ['docs', 'folders', 'meta', 'session']) req.result.createObjectStore(name, { keyPath: 'key' });
        req.transaction.objectStore('docs').put(r);
        req.transaction.objectStore('meta').put({ key: 'seq', value: r.seq });
      };
      req.onsuccess = () => { req.result.close(); resolve(); };
    }), original);
    await initialize(a);
    await a.evaluate(() => listenKozo((a) => a.host === 'shell_ready'));
    assert.equal((await ask(a, 'storage')).shell_ready, true);
    await a.evaluate(async () => {
      __mbhost.appCalls.tell('kozo.request', JSON.stringify({ id: 500, path: '/api/v1/auth/me', method: 'GET' }));
      if ((await listenKozo((r) => r.id === 500)).status !== 200) throw new Error('auth fixture failed');
    });
    const storedSession = JSON.stringify({ user: { id: 'usr_lin' }, ended: false });
    assert.equal((await ask(a, 'keep_session', { key: encodeURIComponent(origin), value: storedSession })).ok, true);
    const ca = { ws, owner, generation: (await ask(a, 'unlock', { owner })).generation };
    const b = await ctx.newPage();
    await initialize(b);
    const cb = { ws, owner, generation: (await ask(b, 'unlock', { owner })).generation };
    assert.ok(ca.generation && cb.generation);
    const old = await ask(a, 'get', { ...ca, key: oldKey });
    assert.equal(old.doc.body, oldBody);
    assert.equal(old.doc.head, original.head);
    const state = await ask(a, 'commit', { ...ca, put: [record(spaceKey, '{"mode":"sync"}'), record(syncKey, oldBody)] });
    assert.equal(state.ok, true);
    assert.ok(state.seqs[0] > 7);
    const wake = await b.evaluate(() => listenKozo((message) => message.sync_changed !== undefined));
    assert.deepEqual(wake.sync_changed, { owner, ws, seq: state.seqs[1] });
    const noPerKeyNotice = await b.evaluate(() => kozoHeard.some((message) => message.stored || message.sync_changed));
    assert.equal(noPerKeyNotice, false);
    const first = await ask(a, 'open', { ...ca, ws: '' });
    assert.deepEqual([first.owner, first.ws, first.generation], [owner, '', ca.generation]);
    assert.equal(first.docs.find((r) => r.key === syncKey).body, '');
    assert.equal(first.docs.find((r) => r.key === oldKey).body, oldBody);
    assert.equal(await a.evaluate(async (key) => {
      try {
        await KozoDisk.transact(['meta'], 'readwrite', (meta) => {
          meta.put({ key, value: 'must roll back' });
          throw new Error('after put');
        });
      } catch (e) { if (e.message !== 'after put') throw e; }
      return (await KozoDisk.transact(['meta'], 'readonly', (meta) => KozoDisk.asked(meta.get(key)))) || null;
    }, 'throw-test'), null);
    const [one, two] = await Promise.all([ask(a, 'commit', { ...ca, put: [record(syncKey, 'a', state.seqs[1])] }),
      ask(b, 'commit', { ...cb, put: [record(syncKey, 'b', state.seqs[1])] })]);
    assert.equal(Number(one.ok) + Number(two.ok), 1);
    const conflict = one.ok ? two : one;
    assert.equal(conflict.clash[0].body, one.ok ? 'a' : 'b');
    const staleView = await ask(a, 'get', { ...ca, key: syncKey, seq: state.seqs[1] });
    assert.equal(staleView.error, 'view_changed');
    assert.equal(staleView.doc, undefined);
    assert.deepEqual([conflict.owner, conflict.ws, conflict.generation], [owner, ws, one.ok ? cb.generation : ca.generation]);
    const archived = { ...original, seq: original.seq - 1, body: oldBody + 'unique archived text' };
    await a.evaluate((r) => KozoDisk.transact(['archives'], 'readwrite', (archives) =>
      KozoDisk.asked(archives.put({ key: 'legacy:' + r.key, original: r }))), archived);
    const recoveredKey = oldKey.slice(0, oldKey.lastIndexOf('/') + 1) + '%00legacy%2F' +
      oldKey.slice(oldKey.lastIndexOf('/') + 1) + '%2F' + archived.seq;
    const openedWithArchive = await ask(a, 'open', ca);
    assert.equal(openedWithArchive.docs.find((r) => r.key === recoveredKey).body, archived.body);
    assert.equal((await ask(a, 'get', { ...ca, key: oldKey })).doc.body, oldBody);
    const oldRaw = await a.evaluate((key) => KozoDisk.transact(['archives'], 'readonly', (s) =>
      KozoDisk.asked(s.get('legacy:' + key))), oldKey);
    assert.equal(oldRaw, undefined);
    const inline = [oldBody, '文字🦊', ''].map((text) => ({ text, sha256: hash(text), size: Buffer.byteLength(text) }));
    const scopedPage = await ask(a, 'sha256', { ...ca, items: inline });
    assert.deepEqual({ ...scopedPage, store: null }, { ...ca, ok: true, store: null });
    assert.equal((await ask(a, 'sha256', { text: oldBody })).sha256, hash(oldBody));
    const incorrect = await ask(a, 'sha256', { ...ca, items: [inline[0], { ...inline[1], sha256: hash('wrong') }] });
    assert.deepEqual({ ...incorrect, store: null }, { ...ca, ok: false, error: 'checksum_mismatch', store: null });
    assert.equal((await ask(a, 'sha256', { ...ca, items: [inline[0], { ...inline[1], size: inline[1].text.length }] })).error, 'length_mismatch');
    assert.equal((await ask(a, 'sha256', { ...ca, items: [inline[0], { ...inline[1], text: '\ud800' }] })).error, 'invalid_body_page');
    assert.equal((await ask(a, 'sha256', { ...ca, generation: cb.generation, items: inline })).error, 'locked');
    const body = await ask(a, 'body_fetch', { ...ca, server_ws: ws, url: bodyPath, sha256: hash(oldBody), size: Buffer.byteLength(oldBody) });
    assert.equal(body.text, oldBody);
    const remote = { url: remoteURL, sha256: remoteHash, ext: 'webm', size: remoteBytes.length };
    for (const url of [remotePath, remoteURL.replace('ws_1/', 'ws_2/'), remoteURL.replace(remoteHash, 'e'.repeat(64)),
      remoteURL.replace('.webm?', '.mp4?'), remoteURL.replace('&seq=41', ''), remoteURL + '&seq=42',
      remoteURL.replace('epoch=epoch_history&seq=41', 'seq=41&epoch=epoch_history')]) {
      const unsafe = await ask(a, 'asset_stage', { ...ca, server_ws: ws, remote: { ...remote, url } });
      assert.equal(unsafe.error, 'invalid_source', url);
    }
    assert.deepEqual(assetReads, []);
    const partial = await ask(a, 'asset_stage', { ...ca, server_ws: ws, remote });
    assert.equal(partial.error, 'length_mismatch', JSON.stringify(partial));
    assert.equal((await ask(a, 'asset_open', { ...ca, hash: remoteHash, ext: 'webm' })).error, 'missing_asset');
    assert.deepEqual(assetReads, [[remoteURL, '']]);
    const path = join(dir, 'large.mp4');
    await writeFile(path, fixture);
    const chosen = await pick(a, ca, path);
    assert.equal(chosen.uid, 51);
    assert.equal(chosen.object_id, 'd1');
    assert.equal((await ask(b, 'asset_stage', { ...cb, source: chosen.source })).error, 'missing_source');
    const stage = await ask(a, 'asset_stage', { ...ca, source: chosen.source });
    assert.equal(stage.ok, true, JSON.stringify(stage));
    assert.equal(stage.asset.hash, fixtureHash);
    assert.equal(stage.asset.size, fixture.length);
    const up = await ask(a, 'asset_send', {
      ...ca, upload_id: '1'.repeat(32), server_ws: ws, sha256: fixtureHash, ext: 'mp4', offset: 1048576, length: 1048576,
    });
    assert.deepEqual([up.ok, up.status, up.body, uploadCalls], [true, 200, '{"next_offset":2097152}', 1]);
    const asset = { hash: fixtureHash, ext: 'mp4' };
    const local = await ask(a, 'asset_open', { ...ca, ...asset });
    assert.equal(local.ok, true, JSON.stringify(local));
    assert.equal((await ask(a, 'asset_open', { ...ca, ...asset })).url, local.url);
    const workerCDP = await ctx.newCDPSession(a);
    await workerCDP.send('ServiceWorker.enable');
    await workerCDP.send('ServiceWorker.stopAllWorkers');
    assert.equal((await range(a, local.url, 'bytes=0-1')).status, 206);
    assert.equal((await range(b, local.url, 'bytes=0-1')).status, 404);
    assert.deepEqual(await range(a, local.url, 'bytes=1048574-1048578'), {
      status: 206, range: 'bytes 1048574-1048578/' + fixture.length, bytes: [...fixture.subarray(1048574, 1048579)],
    });
    assert.equal((await range(a, local.url, 'bytes=' + fixture.length + '-')).status, 416);
    assert.equal(networkLocalRoutes, 0);

    const videoBytes = await a.evaluate(async () => {
      const canvas = document.createElement('canvas');
      canvas.width = 32;
      canvas.height = 24;
      const g = canvas.getContext('2d');
      const stream = canvas.captureStream(12);
      const audio = new AudioContext();
      const tone = audio.createOscillator();
      const track = audio.createMediaStreamDestination();
      tone.connect(track);
      stream.addTrack(track.stream.getAudioTracks()[0]);
      const recorder = new MediaRecorder(stream, { mimeType: 'video/webm;codecs=vp8,opus' });
      const chunks = [];
      recorder.ondataavailable = (e) => chunks.push(e.data);
      const stopped = new Promise((resolve) => { recorder.onstop = resolve; });
      await audio.resume();
      tone.start();
      recorder.start();
      for (let i = 0; i < 8; i++) {
        g.fillStyle = i % 2 ? 'orange' : 'blue';
        g.fillRect(0, 0, 32, 24);
        await new Promise((resolve) => setTimeout(resolve, 85));
      }
      recorder.stop();
      await stopped;
      tone.stop();
      await audio.close();
      return [...new Uint8Array(await new Blob(chunks).arrayBuffer())];
    });
    const videoPath = join(dir, 'with-audio.webm');
    await writeFile(videoPath, Buffer.from(videoBytes));
    const videoPick = await pick(a, ca, videoPath);
    const video = await ask(a, 'asset_stage', { ...ca, source: videoPick.source });
    assert.equal(video.ok, true);
    const videoAsset = { hash: video.asset.hash, ext: 'webm' };

    const winner = one.ok ? one : two;
    const failureKey = syncKey + '-too-big';
    // Inject a quota error at the IDB boundary, after one actual write was
    // queued. This exercises Chromium's real transaction and rollback while
    // leaving other profiles and the host disk untouched.
    const failed = await a.evaluate(async ({ c, key, first, second }) => {
      const put = IDBObjectStore.prototype.put;
      IDBObjectStore.prototype.put = function(row) {
        if (this.name === 'docs' && row.key === key) throw new DOMException('Storage full', 'QuotaExceededError');
        return put.call(this, row);
      };
      try { return await kozoStore({ op: 'commit', ...c, put: [first, second] }); }
      finally { IDBObjectStore.prototype.put = put; }
    }, { c: ca, key: failureKey, first: record(syncKey, 'cannot become visible', winner.seqs[0]),
      second: record(failureKey, 'overflow') });
    assert.equal(failed.error, 'quota');
    assert.equal((await ask(a, 'get', { ...ca, key: syncKey })).doc.body, one.ok ? 'a' : 'b');
    assert.equal((await ask(a, 'get', { ...ca, key: failureKey })).doc, null);

    await ctx.setOffline(true);
    const videoLoc = await ask(a, 'asset_open', { ...ca, ...videoAsset });
    assert.equal(videoLoc.ok, true);
    const played = await a.evaluate(async (url) => {
      const player = document.createElement('video');
      player.muted = true;
      player.src = url;
      try {
        await player.play();
        const progress = new Promise((resolve, reject) => {
          player.ontimeupdate = () => { if (player.currentTime > 0.1) resolve(); };
          player.onerror = () => reject(new Error(player.error.message));
        });
        await progress;
        return [player.videoWidth, player.videoHeight, player.currentTime > 0.1];
      } finally {
        player.pause();
        player.removeAttribute('src');
        player.load();
      }
    }, videoLoc.url);
    assert.deepEqual(played, [32, 24, true]);
    const audioFixtures = await readFile(process.env.KOZO_AUDIO_FIXTURES ||
      new URL('../../../../server/test/kozo/media_fixtures.gleam', import.meta.url), 'utf8');
    for (const [extension, mime] of [['mp3', 'audio/mpeg'], ['m4a', 'audio/mp4']]) {
      const bytes = Buffer.from(new RegExp('pub const ' + extension + '_silence\\s*=\\s*"([^"]+)"')
        .exec(audioFixtures)[1], 'base64');
      const audioPath = join(dir, 'silence.' + extension);
      await writeFile(audioPath, bytes);
      const choice = await pick(a, ca, audioPath);
      const staged = await ask(a, 'asset_stage', { ...ca, source: choice.source });
      assert.deepEqual([staged.asset.hash, staged.asset.ext, staged.asset.mime], [hash(bytes), extension, mime]);
      const access = await ask(a, 'asset_open', { ...ca, ...staged.asset });
      assert.equal(access.ok, true);
      const sound = await a.evaluate(async (url) => {
        const response = await fetch(url, { method: 'HEAD' });
        const element = document.createElement('audio');
        element.src = url;
        try {
          await element.play();
          return await new Promise((resolve, reject) => {
            element.onended = () => resolve([response.headers.get('Content-Type'), element.duration > 0]);
            element.onerror = () => reject(new Error(element.error.message));
            if (element.ended) resolve([response.headers.get('Content-Type'), element.duration > 0]);
          });
        } finally {
          element.removeAttribute('src');
          element.load();
        }
      }, access.url);
      assert.deepEqual(sound, [mime, true]);
    }
    const archive = await ask(a, 'zip_begin', { ...ca, backup: true, name: 'Kozo.zip' });
    assert.equal(archive.ok, true, JSON.stringify(archive));
    const fileName = 'assets/' + fixtureHash.slice(0, 2) + '/' + fixtureHash + '.mp4';
    const entry = [{ path: 'docs/A.markdown', text: oldBody }, { path: 'assets', kind: 'folder' }, { path: fileName, asset }];
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: archive.manifest, part: 0, entries: entry })).next_part, 1);
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: archive.manifest, part: 0, entries: entry })).next_part, 1);
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: archive.manifest, part: 0,
      entries: [{ path: 'wrong.md', text: 'different' }] })).error, 'archive_part_conflict');
    const anotherExport = await ask(b, 'zip_begin', { ...cb, name: 'other-page.zip' });
    const otherEntry = [{ path: 'other.md', text: 'other page' }];
    assert.equal((await ask(b, 'zip_add', { ...cb, manifest: anotherExport.manifest, part: 0, entries: otherEntry })).next_part, 1);
    assert.equal((await ask(a, 'zip_save', { ...ca, manifest: anotherExport.manifest, parts: 1 })).error, 'locked');
    const beforeSave = await archiveStage(a, ca, archive.manifest);
    assert.deepEqual(beforeSave, { present: true, parts: 1, leased: true, blocks: beforeSave.blocks });
    const savedDownload = a.waitForEvent('download', { timeout: 15000 });
    const saved = await ask(a, 'zip_save', { ...ca, manifest: archive.manifest, parts: 1 });
    assert.equal(saved.ok, true, JSON.stringify(saved));
    const downloaded = await savedDownload;
    assert.deepEqual(await archiveStage(a, ca, archive.manifest),
      { present: false, parts: 0, leased: false, blocks: beforeSave.blocks });
    assert.equal((await ask(a, 'zip_save', { ...ca, manifest: archive.manifest, parts: 1 })).error, 'locked');
    const stillOpen = { present: true, parts: 1, leased: true, blocks: beforeSave.blocks };
    assert.deepEqual(await archiveStage(b, cb, anotherExport.manifest), stillOpen);
    const savedPath = join(dir, 'from-kozo.zip');
    await downloaded.saveAs(savedPath);

    const retryCleanup = await ask(a, 'zip_begin', { ...ca, name: 'retry-cleanup.zip' });
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: retryCleanup.manifest, part: 0, entries: otherEntry })).ok, true);
    await a.evaluate((c) => {
      const marker = 'export-stage:' + KozoDisk.importKey(c);
      const original = IDBObjectStore.prototype.delete;
      IDBObjectStore.prototype.delete = function (key) {
        if (key === marker && this.name === 'archives') {
          IDBObjectStore.prototype.delete = original;
          throw new DOMException('injected archive cleanup failure', 'QuotaExceededError');
        }
        return original.call(this, key);
      };
    }, { ...ca, manifest: retryCleanup.manifest });
    const deliveredBeforeCleanup = a.waitForEvent('download', { timeout: 15000 });
    assert.equal((await ask(a, 'zip_save', { ...ca, manifest: retryCleanup.manifest, parts: 1 })).ok, true);
    await (await deliveredBeforeCleanup).saveAs(join(dir, 'retry-cleanup.zip'));
    assert.deepEqual(await archiveStage(a, ca, retryCleanup.manifest), stillOpen);
    assert.equal((await ask(a, 'zip_save', { ...ca, manifest: retryCleanup.manifest, parts: 1 })).error, 'locked');

    const interruptedPage = await ctx.newPage();
    await initialize(interruptedPage);
    const stopped = { owner, ws, generation: (await ask(interruptedPage, 'unlock', { owner })).generation };
    const interruptedExport = await ask(interruptedPage, 'zip_begin', stopped);
    assert.equal((await ask(interruptedPage, 'zip_add', { ...stopped, manifest: interruptedExport.manifest,
      part: 0, entries: otherEntry })).next_part, 1);
    await interruptedPage.close();
    const cleaner = await ctx.newPage();
    await initialize(cleaner);
    const cleanup = await cleaner.evaluate(async ({ owner, ws, manifests }) => {
      const { importKey, transact, asked } = KozoDisk;
      const keys = manifests.map((manifest) => importKey({ owner, ws, manifest }));
      for (let i = 0; i < 100; i++) {
        const rows = await transact(['archives'], 'readonly', (archives) => Promise.all(keys.flatMap((key) =>
          [key, key + ':0', 'export-stage:' + key].map((row) => asked(archives.get(row))))));
        if (!rows.some(Boolean)) return true;
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
      return false;
    }, { owner, ws, manifests: [interruptedExport.manifest, retryCleanup.manifest] });
    assert.equal(cleanup, true);
    assert.deepEqual(await archiveStage(b, cb, anotherExport.manifest), stillOpen);
    await cleaner.close();
    const zipFile = await pick(a, ca, savedPath);
    assert.deepEqual([zipFile.uid, zipFile.object_id, zipFile.object_generation], [51, 'd1', 73]);
    const zipResult = await ask(a, 'zip_stage', { ...ca, source: zipFile.source });
    assert.equal(zipResult.ok, true, JSON.stringify(zipResult));
    assert.equal(zipResult.remaining, 2);
    const op_id = 'offline_archive';
    const metadata = await ask(a, 'zip_page', { ...ca, manifest: zipResult.manifest, metadata: true, op_id });
    const importedId = 'obj_' + hash(op_id + '\0document\0docs/A.md');
    assert.deepEqual(metadata.items, [{ path: 'docs/A.markdown', target_path: 'docs/A.md', kind: 'doc',
      object_id: importedId, parents: [{ path: 'docs', object_id: 'obj_' + hash(op_id + '\0folder\0docs') }] }]);
    const p1 = await ask(a, 'zip_page', { ...ca, manifest: zipResult.manifest, after: '', op_id });
    assert.equal(p1.items[0].content, oldBody);
    assert.equal(p1.items[0].object_id, importedId);
    const p2 = await ask(a, 'zip_page', { ...ca, manifest: zipResult.manifest, after: p1.next });
    assert.equal(p2.items[0].asset.hash, fixtureHash);
    assert.equal(p2.next, '');

    const pageBodies = [
      ['docs/alpha.markdown', '\uFEFF树🌳\r\n'],
      ['docs/tiny.md', 'z'],
      ['docs/large.md', '\uFEFF# 巨页\r\n' + '树🌳'.repeat(20)],
      ['docs/end.md', 'end\r\n'],
      ['docs/next.md', 'later\r\n'],
      ...Array.from({ length: 61 }, (_, index) => ['extras/' + index + '.md', 'extra']),
    ];
    const pageZip = await a.evaluate(async (entries) => {
      const writer = new zip.ZipWriter(new zip.Uint8ArrayWriter(), { useWebWorkers: false, level: 0 });
      for (const [path, text] of entries) await writer.add(path, new zip.TextReader(text));
      return Array.from(await writer.close());
    }, pageBodies);
    const pagePath = join(dir, 'pages.zip');
    await writeFile(pagePath, Buffer.from(pageZip));
    const pageChoice = await pick(a, ca, pagePath);
    const pageStage = await ask(a, 'zip_stage', { ...ca, source: pageChoice.source });
    assert.equal(pageStage.remaining, pageBodies.length);
    const page = (options) => ask(a, 'zip_page', { ...ca, manifest: pageStage.manifest, op_id, ...options });
    for (const invalid of [{ limit: 0 }, { limit: 1.5 }, { max_bytes: -1 }, { limit: '2', max_bytes: 24 }]) {
      assert.equal((await page(invalid)).error, 'invalid_archive_page');
    }
    assert.equal((await page({ limit: 64 })).items.length, 1);
    assert.equal((await page({ max_bytes: 24 })).items.length, 1);
    const metaFirst = await page({ metadata: true, limit: 100, max_bytes: 1 });
    assert.equal(metaFirst.next, '64');
    assert.deepEqual(metaFirst.items.map((item) => item.path), pageBodies.slice(0, 64).map(([path]) => path));
    assert.equal(metaFirst.items.every((item) => item.content === undefined), true);
    assert.equal(metaFirst.items[0].target_path, 'docs/alpha.md');
    assert.equal(metaFirst.items[0].object_id, 'obj_' + hash(op_id + '\0document\0docs/alpha.md'));
    assert.deepEqual(metaFirst.items[0].parents, [{ path: 'docs', object_id: 'obj_' + hash(op_id + '\0folder\0docs') }]);
    const metaTail = await page({ metadata: true, after: metaFirst.next, limit: 64, max_bytes: 1 });
    assert.deepEqual(metaTail.items.map((item) => item.path), pageBodies.slice(64).map(([path]) => path));
    assert.equal(metaTail.next, '');
    const rawBytes = Buffer.byteLength(pageBodies[0][1], 'utf8');
    for (const [start, end] of [[0, 1], [1, 2], [2, 3], [3, 5]]) {
      const read = await page({ after: String(start), limit: 64, max_bytes: rawBytes });
      assert.deepEqual(read.items.map((item) => [item.path, item.content]), pageBodies.slice(start, end));
      assert.equal(read.next, String(end));
    }
    const twoRows = await page({ after: '3', limit: 2, max_bytes: 1024 * 1024 });
    assert.deepEqual(twoRows.items.map((item) => [item.path, item.content]), pageBodies.slice(3, 5));
    assert.equal(twoRows.next, '5');
    const exhausted = await page({ after: String(pageBodies.length), limit: 64, max_bytes: 1 });
    assert.deepEqual([exhausted.items, exhausted.next], [[], '']);
    await a.evaluate((c) => KozoDisk.transact(['archives'], 'readwrite', async (archives) => {
      const row = await KozoDisk.asked(archives.get(KozoDisk.importKey(c) + ':1'));
      archives.put({ ...row, raw: { ...row.raw, hash: '0'.repeat(64) } });
    }), { ...ca, manifest: pageStage.manifest });
    const brokenPage = await page({ limit: 2, max_bytes: 1024 * 1024 });
    assert.deepEqual([brokenPage.ok, brokenPage.error, brokenPage.items], [false, 'checksum_mismatch', undefined]);

    const putArchiveKey = owner + '/' + ws + '/%00sync%2Fdoc%2F' + importedId;
    const part = { ...ca, manifest: zipResult.manifest, part: 0, records: [record(putArchiveKey, oldBody)] };
    assert.equal((await ask(a, 'zip_add', part)).next_part, 1);
    assert.equal((await ask(a, 'zip_add', part)).next_part, 1);
    assert.equal((await ask(a, 'zip_add', { ...part, records: [record(putArchiveKey, 'changed')] })).error, 'archive_part_conflict');
    assert.equal((await ask(b, 'get', { ...cb, key: putArchiveKey })).doc, null);
    const auxiliaryKey = owner + '/' + ws + '/%00sync%2Fdoc%2Faux';
    const publish = { ...ca, import: { manifest: zipResult.manifest, parts: 1, workspace_version: zipResult.workspace_version },
      put: [record(auxiliaryKey, 'manifest ready')] };
    const savedZip = await ask(a, 'commit', publish);
    assert.equal(savedZip.ok, true, JSON.stringify(savedZip));
    assert.equal(savedZip.import.manifest, zipResult.manifest);
    assert.ok(savedZip.import.workspace_version > zipResult.workspace_version);
    assert.deepEqual((await ask(a, 'commit', publish)).import, savedZip.import);
    assert.equal((await ask(a, 'zip_add', part)).next_part, 1);
    assert.equal((await ask(b, 'get', { ...cb, key: putArchiveKey })).doc.body, oldBody);
    const staleSource = await pick(a, ca, savedPath);
    const staleZip = await ask(a, 'zip_stage', { ...ca, source: staleSource.source });
    const moved = await ask(b, 'commit', { ...cb, put: [record(auxiliaryKey, 'other tab', savedZip.seqs[0])] });
    assert.equal(moved.ok, true);
    const staleKey = owner + '/' + ws + '/%00sync%2Fdoc%2Fdiscarded';
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: staleZip.manifest, part: 0, records: [record(staleKey, oldBody)] })).next_part, 1);
    const stalePublish = await ask(a, 'commit', { ...ca,
      import: { manifest: staleZip.manifest, parts: 1, workspace_version: staleZip.workspace_version } });
    assert.equal(stalePublish.error, 'view_changed');
    assert.equal((await ask(a, 'get', { ...ca, key: staleKey })).doc, null);
    assert.equal((await ask(a, 'get', { ...ca, key: auxiliaryKey })).doc.body, 'other tab');

    const recordsOnly = await ask(a, 'zip_begin', { ...ca, records: true });
    assert.ok(recordsOnly.manifest?.startsWith('zip:'));
    assert.equal(recordsOnly.workspace_version, moved.seqs[0]);
    const existing = record(auxiliaryKey, 'pulled replacement', moved.seqs[0]);
    assert.equal((await ask(b, 'zip_add', { ...cb, manifest: recordsOnly.manifest, part: 0, records: [existing] })).error, 'locked');
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: recordsOnly.manifest, part: 0, records: [existing] })).next_part, 1);
    assert.equal((await ask(b, 'get', { ...cb, key: auxiliaryKey })).doc.body, 'other tab');
    const recordsImport = { manifest: recordsOnly.manifest, parts: 1, workspace_version: recordsOnly.workspace_version };
    assert.equal((await ask(b, 'commit', { ...cb, import: recordsImport })).error, 'locked');
    const directA = owner + '/' + ws + '/%00sync%2Fdoc%2Fdirect_a';
    const directB = owner + '/' + ws + '/%00sync%2Fdoc%2Fdirect_b';
    const direct = [record(directA, 'direct first'), record(directB, 'direct second')];
    const mixed = { ...ca, import: recordsImport, put: direct };
    const updated = await ask(a, 'commit', mixed);
    assert.equal(updated.ok, true, JSON.stringify(updated));
    const [savedA, savedB, savedReplacement] = await Promise.all([directA, directB, auxiliaryKey]
      .map((key) => ask(b, 'get', { ...cb, key })));
    assert.deepEqual(updated.seqs, [savedA.doc.seq, savedB.doc.seq]);
    assert.equal(updated.import.workspace_version, savedReplacement.doc.seq);
    assert.equal(savedReplacement.doc.body, 'pulled replacement');
    assert.deepEqual(await ask(a, 'commit', mixed).then(({ seqs, import: receipt }) => ({ seqs, receipt })),
      { seqs: updated.seqs, receipt: updated.import });

    const duplicate = await ask(a, 'zip_begin', { ...ca, records: true });
    const newKey = owner + '/' + ws + '/%00sync%2Fdoc%2Fduplicated';
    const extraKey = owner + '/' + ws + '/%00sync%2Fdoc%2Fextra';
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: duplicate.manifest, part: 0,
      records: [record(newKey, 'first appearance')] })).next_part, 1);
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: duplicate.manifest, part: 1,
      records: [record(newKey, 'second appearance')] })).next_part, 2);
    const duplicateCommit = await ask(a, 'commit', { ...ca,
      import: { manifest: duplicate.manifest, parts: 2, workspace_version: duplicate.workspace_version },
      put: [record(extraKey, 'queued before the staged parts')] });
    assert.equal(duplicateCommit.error, 'duplicate_record');
    assert.equal((await ask(b, 'get', { ...cb, key: newKey })).doc, null);
    assert.equal((await ask(b, 'get', { ...cb, key: extraKey })).doc, null);
    const replacementStage = await ask(a, 'zip_begin', { ...ca, records: true });
    assert.equal(replacementStage.workspace_version, updated.import.workspace_version);
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: duplicate.manifest, part: 0,
      records: [record(newKey, 'first appearance')] })).error, 'invalid_archive_part');

    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: replacementStage.manifest, part: 0,
      records: [record(auxiliaryKey, 'must not replace or delete', updated.import.workspace_version)] })).next_part, 1);
    const doubleAction = await ask(a, 'commit', { ...ca,
      import: { manifest: replacementStage.manifest, parts: 1, workspace_version: replacementStage.workspace_version },
      del: [{ key: auxiliaryKey, seq: updated.import.workspace_version }] });
    assert.equal(doubleAction.error, 'duplicate_record');
    assert.equal((await ask(b, 'get', { ...cb, key: auxiliaryKey })).doc.body, 'pulled replacement');

    const interrupted = await ask(a, 'zip_begin', { ...ca, records: true });
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: interrupted.manifest, part: 0,
      records: [record(newKey, 'locks remove the unpublished stage')] })).next_part, 1);
    assert.equal((await ask(a, 'lock', ca)).ok, true);
    assert.equal((await ask(a, 'unlock', ca)).ok, true);
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: interrupted.manifest, part: 0,
      records: [record(newKey, 'locks remove the unpublished stage')] })).error, 'invalid_archive_part');

    const abandoned = await ask(a, 'zip_begin', { ...ca, records: true });
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: abandoned.manifest, part: 0,
      records: [record(newKey, 'discard removes pending bytes')] })).next_part, 1);
    assert.equal((await ask(b, 'zip_discard', { ...cb, manifest: abandoned.manifest })).error, 'locked');
    assert.equal((await ask(a, 'zip_discard', { ...ca, manifest: abandoned.manifest })).ok, true);
    assert.equal((await ask(a, 'zip_discard', { ...ca, manifest: abandoned.manifest })).ok, true);
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: abandoned.manifest, part: 0,
      records: [record(newKey, 'discard removes pending bytes')] })).error, 'invalid_archive_part');

    const nestedBytes = await a.evaluate(async () => {
      const writer = new zip.ZipWriter(new zip.BlobWriter(), { useWebWorkers: false, level: 0 });
      await writer.add('original.md', new zip.TextReader('\uFEFF# Original\r\n'));
      return Array.from(new Uint8Array(await (await writer.close()).arrayBuffer()));
    });
    const nestedPath = join(dir, 'unpublished.zip');
    await writeFile(nestedPath, Buffer.from(nestedBytes));
    const originalSelection = await pick(a, ca, nestedPath);
    const originalStage = await ask(a, 'zip_stage', { ...ca, source: originalSelection.source });
    assert.equal(originalStage.ok, true, JSON.stringify(originalStage));
    const originalAsset = { hash: hash(Buffer.from(nestedBytes)), size: nestedBytes.length, ext: 'zip' };
    assert.equal(originalStage.source.sha256, originalAsset.hash);
    const originalName = 'kozo-backup/originals/' + originalAsset.hash + '.zip';
    const originalEntry = { path: originalName, asset: originalAsset };
    const library = await ask(a, 'zip_begin', { ...ca, name: 'ordinary.zip' });
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: library.manifest, part: 0,
      entries: [originalEntry] })).error, 'reserved_archive_path');
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: library.manifest, part: 0,
      entries: [{ ...originalEntry, path: 'unpublished.zip' }] })).error, 'reserved_archive_path');

    const backup = await ask(a, 'zip_begin', { ...ca, backup: true, name: 'private.zip' });
    const marker = '{"format":"kozo-local-backup","version":1}';
    const hidden = JSON.stringify({ path: 'secret.md', private: true, local_body: oldBody });
    assert.equal((await ask(a, 'zip_add', { ...ca, manifest: backup.manifest, part: 0, entries: [
      { path: 'kozo-backup/manifest.json', text: marker }, { path: 'kozo-backup/records/0.json', text: hidden },
      originalEntry,
    ] })).next_part, 1);
    const backupDownload = a.waitForEvent('download', { timeout: 15000 });
    assert.equal((await ask(a, 'zip_save', { ...ca, manifest: backup.manifest, parts: 1 })).ok, true);
    const backupPath = join(dir, 'private.zip');
    await (await backupDownload).saveAs(backupPath);
    const accidentally = await pick(a, ca, backupPath);
    assert.equal((await ask(a, 'zip_stage', { ...ca, source: accidentally.source })).error, 'backup_restore_required');
    const restoreScope = { ...ca, ws: 'ws_restore_smoke', restore: true };
    const chosenBackup = await pick(a, restoreScope, backupPath);
    const restored = await ask(a, 'zip_stage', { ...restoreScope, source: chosenBackup.source });
    assert.equal(restored.ok, true, JSON.stringify(restored));
    assert.deepEqual([restored.workspace_version, restored.restore, restored.source], [0, true, undefined]);
    const firstMetadata = await ask(a, 'zip_page', { ...restoreScope, manifest: restored.manifest, metadata: true, op_id });
    assert.deepEqual(firstMetadata.items, [{ path: 'kozo-backup/manifest.json', kind: 'backup', content: marker }]);
    const recovery = await ask(a, 'zip_page', { ...restoreScope, manifest: restored.manifest, after: firstMetadata.next, op_id });
    assert.deepEqual(recovery.items, [{ path: 'kozo-backup/records/0.json', kind: 'backup', content: hidden }]);
    const originalItem = { ...originalEntry, kind: 'original' };
    for (const metadata of [true, false]) {
      const page = await ask(a, 'zip_page', { ...restoreScope, manifest: restored.manifest, after: recovery.next, metadata, op_id });
      assert.deepEqual(page.items, [originalItem]);
      assert.equal(page.next, '');
    }
    for (const metadata of [true, false]) {
      const batched = await ask(a, 'zip_page', { ...restoreScope, manifest: restored.manifest,
        metadata, op_id, limit: 64, max_bytes: 1024 * 1024 });
      assert.deepEqual(batched.items.map((item) => item.kind), ['backup', 'backup', 'original']);
      assert.equal(batched.items[0].content, marker);
      assert.equal(batched.items[1].content, metadata ? undefined : hidden);
      assert.deepEqual(batched.items[2].asset, originalAsset);
      assert.equal(batched.items[2].content, undefined);
      assert.equal(batched.next, '');
    }
    const attemptedOriginalUpload = await ask(a, 'asset_send', { ...restoreScope, server_ws: ws, ext: 'zip',
      sha256: originalAsset.hash, upload_id: '1'.repeat(32), offset: 0, length: originalAsset.size });
    assert.equal(attemptedOriginalUpload.error, 'backup_upload_forbidden');
    const attemptedBackupWrite = await ask(a, 'asset_send', { ...restoreScope, server_ws: ws, ext: 'zip',
      sha256: hash(await readFile(backupPath)), upload_id: '1'.repeat(32), offset: 0, length: 1 });
    assert.equal(attemptedBackupWrite.error, 'backup_upload_forbidden');
    const recoveryKey = owner + '/' + restoreScope.ws + '/%00sync%2Fdoc%2Fprivate_recovery';
    assert.equal((await ask(a, 'zip_add', { ...restoreScope, manifest: restored.manifest, part: 0,
      records: [record(recoveryKey, oldBody)] })).next_part, 1);
    const recoverySaved = await ask(a, 'commit', { ...restoreScope, import: { manifest: restored.manifest, parts: 1, workspace_version: 0 },
      put: [record(owner + '/' + restoreScope.ws + '/%00sync%2Fspace', '{"server_id":"","local_only":true}')] });
    assert.equal(recoverySaved.ok, true, JSON.stringify(recoverySaved));
    assert.equal((await ask(b, 'get', { ...restoreScope, generation: cb.generation, key: recoveryKey })).doc.body, oldBody);

    const wrongSize = await ask(a, 'zip_begin', { ...restoreScope, backup: true, name: 'bad-length.zip' });
    const markerEntry = { path: 'kozo-backup/manifest.json', text: marker };
    assert.equal((await ask(a, 'zip_add', { ...restoreScope, manifest: wrongSize.manifest, part: 0, entries: [
      markerEntry, { ...originalEntry, asset: { ...originalAsset, size: originalAsset.size + 1 } },
    ] })).ok, true);
    assert.equal((await ask(a, 'zip_save', { ...restoreScope, manifest: wrongSize.manifest, parts: 1 })).error,
      'invalid_archive_original');
    const failedExport = await archiveStage(a, restoreScope, wrongSize.manifest);
    assert.deepEqual(failedExport, { present: false, parts: 0, leased: false, blocks: failedExport.blocks });
    const reexport = await ask(a, 'zip_begin', { ...restoreScope, backup: true, name: 'recovery-backup.zip' });
    assert.equal((await ask(a, 'zip_add', { ...restoreScope, manifest: reexport.manifest, part: 0,
      entries: [markerEntry, originalEntry] })).ok, true);
    const reexportDownload = a.waitForEvent('download', { timeout: 15000 });
    assert.equal((await ask(a, 'zip_save', { ...restoreScope, manifest: reexport.manifest, parts: 1 })).ok, true);
    const reexportPath = join(dir, 'recovery-backup.zip');
    await (await reexportDownload).saveAs(reexportPath);
    const reexportBytes = Array.from(await readFile(reexportPath));
    const recoveredBytes = await a.evaluate(async ({ bytes, name }) => {
      const reader = new zip.ZipReader(new zip.Uint8ArrayReader(Uint8Array.from(bytes)), { useWebWorkers: false });
      try {
        const entries = await reader.getEntries();
        const nested = entries.find((entry) => entry.filename === name);
        return Array.from(await nested.getData(new zip.Uint8ArrayWriter(), { checkSignature: true }));
      } finally { await reader.close(); }
    }, { bytes: reexportBytes, name: originalName });
    assert.deepEqual(recoveredBytes, nestedBytes);

    const damagedBytes = await a.evaluate(async ({ marker, name, nestedBytes }) => {
      const writer = new zip.ZipWriter(new zip.BlobWriter(), { useWebWorkers: false, level: 0 });
      await writer.add('kozo-backup/manifest.json', new zip.TextReader(marker));
      nestedBytes[0] ^= 1;
      await writer.add(name, new zip.Uint8ArrayReader(Uint8Array.from(nestedBytes)));
      return Array.from(new Uint8Array(await (await writer.close()).arrayBuffer()));
    }, { marker, name: originalName, nestedBytes });
    const damagedPath = join(dir, 'damaged-original.zip');
    await writeFile(damagedPath, Buffer.from(damagedBytes));
    const damagedScope = { ...ca, ws: 'ws_damaged_original', restore: true };
    const damagedSelection = await pick(a, damagedScope, damagedPath);
    assert.equal((await ask(a, 'zip_stage', { ...damagedScope, source: damagedSelection.source })).error, 'checksum_mismatch');

    const guestOwner = encodeURIComponent(origin) + '/local';
    const guest = await ctx.newPage();
    await initialize(guest);
    const guestWs = 'guest_local_1';
    const g = { owner: guestOwner, ws: guestWs, generation: (await ask(guest, 'unlock', { owner: guestOwner })).generation };
    const gSpace = guestOwner + '/' + guestWs + '/%00sync%2Fspace';
    const gDoc = guestOwner + '/' + guestWs + '/%00sync%2Fdoc%2Fd1';
    const savedGuest = await ask(guest, 'commit', { ...g, put: [
      record(gSpace, '{"name":"First drafts","server_id":"","replica":"pure-local","batch_id":0}'),
      record(gDoc, oldBody),
    ] });
    assert.equal(savedGuest.ok, true);
    const guestPicked = await pick(guest, g, videoPath);
    assert.equal((await ask(guest, 'asset_stage', { ...g, source: guestPicked.source })).ok, true);
    assert.equal((await ask(a, 'open', { owner: guestOwner })).error, 'locked');
    const seen = (await ask(a, 'guest_list', ca)).guests;
    assert.deepEqual(seen, [{ ws: guestWs, name: 'First drafts', seq: savedGuest.seqs[1] }]);
    await ask(guest, 'commit', { ...g, put: [record(gDoc, oldBody + 'last edit', savedGuest.seqs[1])] });
    assert.equal((await ask(a, 'guest_claim', { ...ca, ws: guestWs, seq: seen[0].seq })).error, 'guest_changed');
    const latestGuest = (await ask(a, 'guest_list', ca)).guests[0];
    const claims = await Promise.all([ca, cb].map((scope, i) =>
      ask(i ? b : a, 'guest_claim', { ...scope, ws: guestWs, seq: latestGuest.seq })));
    assert.deepEqual(claims.map((x) => [x.ok, x.ws]), [[true, guestWs], [true, guestWs]]);
    const claimedKey = owner + '/' + guestWs + '/%00sync%2Fdoc%2Fd1';
    assert.equal((await ask(a, 'get', { ...ca, ws: guestWs, key: claimedKey })).doc.body, oldBody + 'last edit');
    assert.equal((await ask(guest, 'get', { ...g, key: gDoc })).error, 'locked');
    assert.equal((await ask(a, 'guest_list', ca)).guests.length, 0);
    assert.equal((await ask(a, 'asset_open', { ...ca, ws: guestWs, ...videoAsset })).ok, true);
    if (corpus) {
      const started = performance.now();
      const chosen = await pick(a, ca, corpus);
      const checked = await ask(a, 'zip_stage', { ...ca, source: chosen.source });
      assert.equal(checked.ok, true, JSON.stringify(checked));
      assert.equal(checked.remaining, Object.keys(expected).length);
      for (const index of [0, 1, 5000, checked.remaining - 2, checked.remaining - 1]) {
        const { items } = await ask(a, 'zip_page', { ...ca, manifest: checked.manifest, after: String(index) });
        assert.equal(items.length, 1);
        const [item] = items;
        assert.equal(item.asset ? item.asset.hash : hash(item.content), expected[item.path].sha256);
      }
      console.log('Corpus entries verified and staged:', checked.remaining, 'ms:', Math.round(performance.now() - started));
    }

    await ctx.close();
    ctx = await open();
    await ctx.setOffline(true);
    const restart = ctx.pages()[0];
    await initialize(restart, origin + '/w/' + ws + '/old.md');
    await restart.evaluate(() => listenKozo((a) => a.host === 'shell_ready'));
    const rc = { owner, ws, generation: (await ask(restart, 'unlock', { owner })).generation };
    assert.ok(rc.generation);
    assert.equal((await ask(restart, 'get', { ...rc, key: syncKey })).doc.body, one.ok ? 'a' : 'b');
    assert.equal((await range(restart, local.url, 'bytes=0-1')).status, 404);
    const reopened = await ask(restart, 'asset_open', { ...rc, ...asset });
    assert.equal((await range(restart, reopened.url, 'bytes=-37')).bytes.length, 37);
    assert.equal((await ask(restart, 'asset_open', { ...rc, ...asset })).url, reopened.url);
    await ask(restart, 'lock', rc);
    assert.equal((await range(restart, reopened.url, 'bytes=0-2')).status, 404);
    assert.equal((await ask(restart, 'get', { ...rc, key: syncKey })).error, 'locked');
    assert.equal((await ask(restart, 'unlock', rc)).ok, true);
    assert.equal((await range(restart, reopened.url, 'bytes=0-2')).status, 404);
    const reopenedAfterLock = await ask(restart, 'asset_open', { ...rc, ...asset });
    assert.ok(reopenedAfterLock.url && reopenedAfterLock.url !== reopened.url);
    assert.equal((await range(restart, reopenedAfterLock.url, 'bytes=0-2')).status, 206);
    await ctx.setOffline(false);
    const resumed = await ask(restart, 'asset_stage', { ...rc, server_ws: ws, remote });
    assert.equal(resumed.ok, true, JSON.stringify(resumed));
    assert.equal(resumed.asset.hash, remoteHash);
    assert.deepEqual(assetReads, [[remoteURL, ''], [remoteURL, 'bytes=2097152-']]);
    const wired = { ...rc, server_ws: ws };
    const event = await restart.evaluate(async (c) => {
      __mbhost.appCalls.tell('kozo.subscribe', JSON.stringify(c));
      return listenKozo((message) => message.sse !== undefined);
    }, wired);
    assert.deepEqual([event.event, event.owner, event.ws, event.generation, event.server_ws],
      ['workspace.changed', owner, ws, rc.generation, ws]);
    await ask(restart, 'lock', rc);
    await sseDone;
    await ask(restart, 'unlock', rc);
    const rpc = (c, id) => restart.evaluate(async (input) => {
      __mbhost.appCalls.tell('kozo.request', JSON.stringify(input));
      return listenKozo((r) => r.id === input.id);
    }, { ...c, id, path: pullPath, method: 'POST', body: '{}' });
    assert.equal((await rpc({}, 601)).status, 0);
    assert.equal((await rpc({ ...rc, server_ws: ws }, 602)).status, 200);
    const account = { ...rc, ws: '', server_ws: '' };
    const call = (args) => restart.evaluate(async (input) => {
      __mbhost.appCalls.tell('kozo.request', JSON.stringify(input));
      return listenKozo((r) => r.id === input.id);
    }, args);
    assert.equal((await call({ ...account, id: 663, method: 'POST', path: '/api/v1/sync/tokens', body: '{"operation_id":"token_1"}' })).status, 200);
    assert.equal((await call({ ...account, id: 664, method: 'POST', path: '/api/v1/tokens', body: '{}' })).status, 0);
    assert.equal((await call({ ...rc, server_ws: '', id: 665, method: 'POST', path: '/api/v1/sync/workspaces', body: '{}' })).status, 200);
    assert.equal((await call({ ...rc, server_ws: ws, id: 666, method: 'PATCH', path: '/api/v1/workspaces/ws_1', body: '{}' })).status, 200);
    assert.equal((await call({ ...account, id: 667, method: 'DELETE', path: '/api/v1/tokens/pat_1' })).status, 200);
    assert.equal((await call({ ...account, id: 668, method: 'POST', path: '/api/v1/invites/accept', body: '{}' })).status, 200);
    const providers = await call({ ...account, id: 669, method: 'GET', path: '/api/v1/auth/providers' });
    assert.deepEqual([providers.status, providers.owner, providers.generation, providers.ws, providers.server_ws],
      [200, account.owner, account.generation, '', '']);
    const health = await call({ ...account, id: 670, method: 'GET', path: '/api/v1/system/health' });
    assert.deepEqual([health.status, health.owner, health.generation, health.ws, health.server_ws],
      [200, account.owner, account.generation, '', '']);
    assert.equal((await call({ ...account, id: 671, method: 'POST', path: '/api/v1/system/health', body: '{}' })).status, 0);
    assert.equal((await call({ ...rc, server_ws: ws, id: 672, method: 'GET', path: '/api/v1/system/health' })).status, 0);
    assert.deepEqual(scopedCalls, [
      ['POST', '/api/v1/sync/tokens', 'usr_lin'], ['POST', '/api/v1/sync/workspaces', 'usr_lin'],
      ['PATCH', '/api/v1/workspaces/ws_1', 'usr_lin'], ['DELETE', '/api/v1/tokens/pat_1', 'usr_lin'],
      ['POST', '/api/v1/invites/accept', 'usr_lin'], ['GET', '/api/v1/auth/providers', 'usr_lin'],
      ['GET', '/api/v1/system/health', 'usr_lin'],
    ]);
    authenticatedUser = 'usr_other';
    const mismatched = await rpc({ ...rc, server_ws: ws }, 603);
    assert.deepEqual([mismatched.status, JSON.parse(mismatched.body).code, mismatched.owner, mismatched.server_ws],
      [409, 'account_changed', owner, ws]);
    assert.equal(pullCalls, 1);
    const switcher = await ctx.newPage();
    await initialize(switcher);
    await switcher.evaluate(async () => {
      __mbhost.appCalls.tell('kozo.request', JSON.stringify({ id: 604, path: '/api/v1/auth/me', method: 'GET' }));
      if ((await listenKozo((r) => r.id === 604)).status !== 200) throw new Error('switched auth fixture failed');
    });
    assert.equal((await ask(restart, 'get', { ...rc, key: syncKey })).error, 'locked');
    assert.equal((await ask(restart, 'get', { key: oldKey })).error, 'locked');
    const otherOwner = encodeURIComponent(origin) + '/usr_other';
    const other = { owner: otherOwner, ws, generation: (await ask(switcher, 'unlock', { owner: otherOwner })).generation, server_ws: ws };
    assert.equal((await ask(switcher, 'guest_claim', { ...other, ws: guestWs, seq: latestGuest.seq })).error, 'guest_already_claimed');
    loginEnded = true;
    const expired = await switcher.evaluate(async (input) => {
      __mbhost.appCalls.tell('kozo.request', JSON.stringify(input));
      const reply = await listenKozo((r) => r.id === input.id);
      return { reply, unauthenticated: kozoHeard.some((r) => r.unauthenticated) };
    }, { ...other, id: 605, path: pullPath, method: 'POST', body: '{}' });
    assert.deepEqual([expired.reply.status, expired.reply.owner, expired.reply.server_ws, expired.unauthenticated],
      [401, otherOwner, ws, false]);
    assert.equal(networkLocalRoutes, 0);
    console.log('Verified v1 bytes and baseline, rollback, tab CAS, quota rollback, 32 MiB + 37 B media, offline video/MP3/M4A, ZIP and records-only staged publish/restore, guest claim, profile restart, pinned asset Range resume, scoped SSE, UTF-8 page verification and account change');
  } finally {
    await ctx?.close();
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
    await rm(dir, { recursive: true, force: true });
  }
});
