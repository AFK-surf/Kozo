import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { readFile, mkdtemp, rm } from 'node:fs/promises';
import { resolve, extname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { test } from 'node:test';
const { chromium } = await import(process.env.KOZO_PLAYWRIGHT || 'playwright-core');
const dist = resolve(process.env.KOZO_APP_DIST || 'server/priv');
const types = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript', '.mjs': 'text/javascript',
  '.woff2': 'font/woff2', '.json': 'application/json', '.wasm': 'application/wasm', '.svg': 'image/svg+xml' };
test('Production Pion shell and every bundled font open with no network after Chromium restart', { timeout: 90000 }, async () => {
  let ready;
  const firstBoot = new Promise((resolve) => { ready = resolve; });
  const manifest = JSON.parse(await readFile(join(dist, 'offline-shell.json'), 'utf8'));
  let unreachable = false;
  const server = createServer(async (req, res) => {
    if (unreachable) { req.socket.destroy(); return; }
    const path = new URL(req.url, 'http://localhost').pathname;
    if (path === '/diag') { res.writeHead(200, { 'Content-Type': 'text/html' }).end('<!doctype html>'); return; }
    if (/^\/(api|auth)(\/|$)/.test(path)) {
      if (path === '/api/v1/auth/me') ready();
      res.writeHead(401, { 'Content-Type': 'application/json' }).end('{"code":"unauthenticated"}');
      return;
    }
    const absolute = resolve(dist, path === '/' || path.startsWith('/w/') ? 'index.html' : '.' + path);
    if (!absolute.startsWith(dist + '/')) { res.writeHead(404).end(); return; }
    try {
      const bytes = await readFile(absolute);
      res.writeHead(200, { 'Content-Type': types[extname(absolute)] || 'application/octet-stream', 'Cache-Control': 'no-store' }).end(bytes);
    } catch (_) { res.writeHead(404).end(); }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const url = 'http://127.0.0.1:' + server.address().port;
  const profile = await mkdtemp(join(tmpdir(), 'kozo-production-shell-'));
  const launch = () => chromium.launchPersistentContext(profile, { executablePath: process.env.KOZO_CHROME,
    headless: true, args: ['--enable-unsafe-swiftshader'] });
  const sampleBody = '\uFEFF# Boot sample\r\n持久化\r\n';
  const writeReplica = (page) => page.evaluate(async ({ sampleBody }) => {
    const owner = encodeURIComponent(location.origin) + '/local';
    const ws = 'ws_boot_sample';
    const key = owner + '/' + ws + '/%00sync%2Fdoc%2Fproof';
    const bridge = __mbhost.appCalls;
    const original = bridge.said;
    const seen = [];
    bridge.said = function (name) {
      const value = original.call(this, name);
      if (value && name === 'kozo.answers') seen.push(...JSON.parse(value));
      return value;
    };
    const ask = async (id, payload) => {
      bridge.tell('kozo.store', JSON.stringify({ id, ...payload }));
      for (let n = 0; n < 500; n++) {
        bridge.said('kozo.answers');
        const response = seen.find((message) => message.store === id);
        if (response) return response;
        await new Promise((resolve) => setTimeout(resolve, 10));
      }
      throw new Error('bridge response missing');
    };
    try {
      const { generation } = await ask(921000, { op: 'unlock', owner });
      return await ask(921001, { op: 'commit', owner, ws, generation,
        put: [{ key, seq: 0, head: '{"kind":"doc"}', body: sampleBody, dirty: true, updated: 0 }] });
    } finally {
      bridge.said = original;
    }
  }, { sampleBody });
  const state = (page) => page.evaluate(async ({ build, sampleBody }) => {
    const owner = encodeURIComponent(location.origin) + '/local';
    const key = owner + '/ws_boot_sample/%00sync%2Fdoc%2Fproof';
    const disk = globalThis.KozoDisk;
    if (!disk || !navigator.serviceWorker.controller) return;
    return disk.transact(['meta', 'shell', 'docs'], 'readonly', async (meta, shell, docs) => {
      const [pointer, files, record] = await Promise.all([disk.asked(meta.get('offline-shell')),
        disk.asked(shell.getAllKeys(disk.below('kozo-shell-' + build + ':'))), disk.asked(docs.get(key))]);
      return { pointer: pointer?.value, count: files.length, persisted: record?.body === sampleBody };
    });
  }, { build: manifest.build, sampleBody });
  const complete = async (page) => {
    const end = Date.now() + 45_000;
    let snapshot;
    do {
      snapshot = await state(page);
      if (snapshot?.pointer === 'kozo-shell-' + manifest.build && snapshot.count === manifest.files.length) return snapshot;
      await new Promise((resolve) => setTimeout(resolve, 100));
    } while (Date.now() < end);
    assert.fail('Shell was not published: ' + JSON.stringify(snapshot));
  };
  let ctx;
  try {
    const start = performance.now();
    ctx = await launch();
    const page = ctx.pages()[0];
    await page.goto(url);
    await firstBoot;
    assert.equal(await page.locator('canvas').count() > 0, true);
    await complete(page);
    const saved = await writeReplica(page);
    assert.equal(saved.ok, true, JSON.stringify(saved));
    const warmState = await state(page);
    assert.deepEqual(warmState, { pointer: 'kozo-shell-' + manifest.build, count: manifest.files.length, persisted: true });
    console.log('Warm state:', warmState);
    const cold = Math.round(performance.now() - start);
    await ctx.close();
    const at = performance.now();
    unreachable = true;
    ctx = await launch();
    const restart = ctx.pages()[0];
    const session = await ctx.newCDPSession(restart);
    await session.send('ServiceWorker.enable');
    session.on('ServiceWorker.workerErrorReported', (event) => console.log('Worker error:', JSON.stringify(event)));
    session.on('ServiceWorker.workerRegistrationUpdated', ({ registrations }) =>
      console.log('Registrations:', registrations.map(({ scopeURL, isDeleted }) => ({ scopeURL, isDeleted }))));
    session.on('ServiceWorker.workerVersionUpdated', ({ versions }) =>
      console.log('Versions:', versions.map(({ runningStatus, status }) => ({ runningStatus, status }))));
    let answer;
    try {
      answer = await restart.goto(url + '/w/ws_smoke/notes.md');
    } catch (error) {
      unreachable = false;
      const diagnose = await ctx.newPage();
      await diagnose.goto(url + '/diag');
      await diagnose.addScriptTag({ content: await readFile(join(dist, 'local_disk.js'), 'utf8') });
      console.log('Restarted state:', await state(diagnose));
      throw error;
    }
    assert.equal(answer.fromServiceWorker(), true);
    await complete(restart);
    const coldState = await state(restart);
    assert.deepEqual(coldState, warmState);
    console.log('Cold state:', coldState);
    assert.equal(await restart.locator('canvas').count() > 0, true);
    const assets = await restart.evaluate(async (files) => {
      for (const { path } of files) {
        if (path === '/') continue;
        const asset = await fetch(path);
        if (!asset.ok) return path;
      }
      return '';
    }, manifest.files);
    assert.equal(assets, '');
    console.log('Production assets:', manifest.files.length,
      'fonts:', manifest.files.filter(({ path }) => path.endsWith('.woff2')).length,
      'initial browser + boot + preparation ms:', cold, 'offline browser restart ms:', Math.round(performance.now() - at));
  } finally {
    await ctx?.close();
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
    await rm(profile, { recursive: true, force: true });
  }
});
