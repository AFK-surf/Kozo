// The app and its fonts are published as one verified set. API responses and
// authorized local byte streams are never added to the app cache.
importScripts('./local_disk.js');

const SETS = 'kozo-shell-';
const LEGACY_SETS = 'kozo-app-';
const CURRENT = 'kozo-current';
const WARMUP = 5000;
const origin = self.location.origin;
const urlOf = (p) => new URL(p, self.location.href).href;
const manifestURL = urlOf('./offline-shell.json');
const pointer = 'offline-shell';
const routeKey = (id) => 'page:' + id;
const shellKey = (name, path) => name + ':' + path;
const rootURL = urlOf('./');
const localMedia = '/_kozo_local_media';
const neverCache = /^\/(api|auth|s|mcp|healthz|_kozo_local_media)(\/|$)/;
const D = KozoDisk;
const { asked, transact } = D;

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

const legacyCurrent = async () => {
  // These caches are kept readable while installations upgrade to IndexedDB.
  const cache = await caches.open(CURRENT);
  const name = await (await cache.match('set'))?.text();
  return name?.startsWith(LEGACY_SETS) ? name : undefined;
};
const route = async (id) => {
  if (!id) return;
  return transact(['shell'], 'readonly', async (shell) => (await asked(shell.get(routeKey(id))))?.name).catch(() => undefined);
};
const isAppPage = (path) => path === '/' || path.startsWith('/w/');
const shellResponse = (data) => new Response(data.bytes, { headers: data.type ? { 'Content-Type': data.type } : {} });
const fromSet = async (name, url) => {
  if (name?.startsWith(SETS)) {
    const { pathname, search } = new URL(url);
    if (search) return;
    const data = await transact(['shell'], 'readonly', (shell) => asked(shell.get(shellKey(name, pathname))));
    if (data) return shellResponse(data);
  } else if (name?.startsWith(LEGACY_SETS)) {
    return (await caches.open(name)).match(url);
  }
};
const fromKept = async (event) => {
  const id = event.resultingClientId || event.clientId;
  const { name, root } = await transact(['meta', 'shell'], id ? 'readwrite' : 'readonly', async (meta, shell) => {
    const name = (await asked(meta.get(pointer)))?.value;
    if (!name?.startsWith(SETS)) return {};
    const root = await asked(shell.get(shellKey(name, '/')));
    if (root && id) shell.put({ key: routeKey(id), name, bound: Date.now() });
    return { name, root };
  }, 'relaxed').catch(() => ({}));
  if (name) return root && shellResponse(root);
  const legacy = await legacyCurrent();
  const response = await fromSet(legacy, rootURL);
  if (response && id) await transact(['shell'], 'readwrite', (shell) => asked(shell.put({
    key: routeKey(id), name: legacy, bound: Date.now(),
  })), 'relaxed');
  return response;
};
const opened = async (event) => {
  const stop = new AbortController();
  const timeout = setTimeout(() => stop.abort(), WARMUP);
  try {
    const response = await fetch(event.request, { signal: stop.signal });
    if ([502, 503, 504].includes(response.status)) return (await fromKept(event)) || response;
    const id = event.resultingClientId || event.clientId;
    if (id) {
      await transact(['shell'], 'readwrite', (shell) => asked(shell.delete(routeKey(id))), 'relaxed').catch(() => {});
    }
    return response;
  } catch (error) {
    const response = await fromKept(event);
    if (response) return response;
    throw error;
  } finally {
    clearTimeout(timeout);
  }
};
const file = async (event) => {
  const pinned = await route(event.clientId);
  if (pinned) {
    const response = await fromSet(pinned, event.request.url);
    if (response) return response;
    if (/^kozo-app-\d{13}$/.test(pinned) && new URL(event.request.url).pathname.startsWith('/fonts/')) {
      const oldFont = await (await caches.open('kozo-fonts')).match(event.request.url);
      if (oldFont) return oldFont;
    }
    return new Response(null, { status: 404 });
  }
  // An online entry point may have loaded a different build already, so do not
  // mix JS/Wasm/CSS across builds; immutable font binaries can still fall back offline.
  const isImmutableFont = (pathname) => pathname.startsWith('/fonts/') && /\.(woff2|ttf|otf)$/i.test(pathname);
  const fontFallback = async () => {
    const current = await transact(['meta'], 'readonly', async (meta) => (await asked(meta.get(pointer)))?.value).catch(() => undefined);
    return fromSet(current, event.request.url);
  };
  const { pathname } = new URL(event.request.url);
  try {
    const response = await fetch(event.request);
    if ([502, 503, 504].includes(response.status) && isImmutableFont(pathname)) {
      return (await fontFallback().catch(() => undefined)) || response;
    }
    return response;
  } catch (error) {
    if (isImmutableFont(pathname)) {
      const fallback = await fontFallback().catch(() => undefined);
      if (fallback) return fallback;
    }
    throw error;
  }
};

const digest = async (body) => [...new Uint8Array(await crypto.subtle.digest('SHA-256', body))]
  .map((byte) => byte.toString(16).padStart(2, '0')).join('');
const staticURL = (p) => typeof p === 'string' && /^\/[\w./-]*$/.test(p) && !p.startsWith('//') &&
  !p.split('/').some((part) => part === '.' || part === '..') && !neverCache.test(p) && p !== '/offline-shell.json';
const readManifest = async (response, build) => {
  if (response.status !== 200) throw new Error('shell_unavailable');
  const manifest = await response.json();
  const { files } = manifest;
  if (manifest.build !== build || !Array.isArray(files) ||
      !files.every(({ path, sha256 }) => staticURL(path) && /^[a-f0-9]{64}$/.test(sha256))) throw new Error('shell_manifest');
  const paths = new Set(files.map(({ path }) => path));
  if (paths.size !== files.length || !paths.has('/') || !paths.has('/kozo.js') || !paths.has('/host.js') ||
      !paths.has('/fonts/kozo-fonts.css') || ![...paths].some((p) => p.endsWith('.wasm')) ||
      ![...paths].some((p) => p.startsWith('/fonts/') && p.endsWith('.woff2'))) throw new Error('shell_manifest');
  return files;
};
const completeSet = async (shell, name, paths) => {
  if (!Array.isArray(paths) || !paths.includes('/')) return false;
  const [keys, root] = await Promise.all([
    asked(shell.getAllKeys(D.below(name + ':'))),
    asked(shell.get(shellKey(name, '/'))),
  ]);
  const kept = new Set(keys);
  return keys.length === paths.length && paths.every((path) => kept.has(shellKey(name, path))) &&
    root?.bytes?.byteLength > 0 && /^text\/html(?:;|$)/i.test(root.type || '');
};
const removeSet = (name) => transact(['meta', 'shell'], 'readwrite', async (meta, shell) => {
  if ((await asked(meta.get(pointer)))?.value === name) return;
  const routes = await asked(shell.getAll(D.below('page:')));
  if (!routes.some((row) => row.name === name)) shell.delete(D.below(name + ':'));
});
const readBodyWithIdleTimeout = async (response, reset, signal) => {
  if (!response.body || typeof response.body.getReader !== 'function') {
    const bytes = await response.arrayBuffer();
    reset();
    return bytes;
  }
  const reader = response.body.getReader();
  const onAbort = () => { reader.cancel().catch(() => {}); };
  signal?.addEventListener('abort', onAbort, { once: true });
  const chunks = [];
  let total = 0;
  try {
    for (;;) {
      reset();
      const { value, done } = await reader.read();
      signal?.throwIfAborted?.();
      if (done) break;
      if (value && value.byteLength) {
        chunks.push(value);
        total += value.byteLength;
      }
    }
  } finally {
    signal?.removeEventListener('abort', onAbort);
    try { reader.releaseLock(); } catch (_) {}
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out.buffer;
};
const fetchTimed = async (url, init, read, ms = 30000) => {
  if (typeof AbortController !== 'function') {
    const response = await fetch(url, init);
    return read ? read(response, () => {}, undefined) : response;
  }
  const stop = new AbortController();
  let timer;
  const reset = () => {
    clearTimeout(timer);
    timer = setTimeout(() => stop.abort(), ms);
  };
  reset();
  try {
    const response = await fetch(url, { ...init, signal: stop.signal });
    reset();
    return read ? await read(response, reset, stop.signal) : response;
  } finally {
    clearTimeout(timer);
  }
};
const prepare = async (build) => {
  if (!/^[a-f0-9]{64}$/.test(build || '')) return false;
  const name = SETS + build;
  const ready = await transact(['meta', 'shell'], 'readonly', async (meta, shell) => {
    const published = await asked(meta.get(pointer));
    return published?.value === name && completeSet(shell, name, published.paths);
  });
  if (ready) return true;
  const init = { cache: 'reload', credentials: 'same-origin', redirect: 'error' };
  const files = await fetchTimed(manifestURL, init, (response) => readManifest(response, build));
  try {
    // Verify and durably write one file at a time. The pointer is the only
    // publication and is written after every static file has committed.
    for (const { path, sha256 } of files) {
      const { bytes, type } = await fetchTimed(urlOf(path), init, async (response, reset, signal) => {
        if (response.status !== 200) throw new Error('shell_unavailable');
        return { bytes: await readBodyWithIdleTimeout(response, reset, signal), type: response.headers.get('Content-Type') };
      });
      if (await digest(bytes) !== sha256) throw new Error('shell_integrity');
      await transact(['shell'], 'readwrite', (shell) => asked(shell.put({ key: shellKey(name, path), bytes, type })));
    }
    const paths = files.map(({ path }) => path);
    const windows = new Set((await self.clients.matchAll({ type: 'window', includeUncontrolled: true })).map((c) => routeKey(c.id)));
    await transact(['meta', 'shell'], 'readwrite', async (meta, shell) => {
      if (!await completeSet(shell, name, paths)) throw new Error('shell_incomplete');
      const routes = await asked(shell.getAll(D.below('page:')));
      const keep = new Set([name]);
      for (const row of routes) {
        // A navigation may have pinned its shell before its new window can be listed.
        if (windows.has(row.key) || Date.now() - row.bound <= WARMUP) keep.add(row.name);
        else shell.delete(row.key);
      }
      const staged = await asked(shell.getAllKeys(D.below(SETS)));
      for (const key of staged) if (!keep.has(key.slice(0, key.indexOf(':')))) shell.delete(key);
      meta.put({ key: pointer, value: name, paths });
    });
  } catch (error) {
    await removeSet(name).catch(() => {});
    throw error;
  }
  return true;
};
let preparation = Promise.resolve();
let leaseCleanup;
const removeClosedLeases = () => {
  if (!leaseCleanup) leaseCleanup = self.clients.matchAll({ type: 'window' }).then((open) => {
    const clients = new Set(open.map((client) => client.id));
    return transact(['access'], 'readwrite', (access) => D.revokeMedia(access, (lease) => !clients.has(lease.client)));
  }).catch(() => {}).finally(() => { leaseCleanup = undefined; });
  return leaseCleanup;
};

const leaseKey = (token) => 'lease:' + token;
const active = new Set();
const revoke = ({ owner, ws }) => {
  for (const stream of active) {
    if (stream.owner !== owner || ws && stream.ws !== ws) continue;
    stream.end(new Error('locked'));
  }
};
const assetLease = async (source, request) => {
  if (!source || source.type !== 'window' || new URL(source.url).origin !== origin) throw new Error('locked');
  const token = crypto.randomUUID().replaceAll('-', '');
  const lease = {
    owner: request.owner, ws: request.ws, page: request.page, generation: request.generation,
    client: source.id, key: leaseKey(token),
    asset: request.asset,
  };
  const granted = await transact(['access', 'objects'], 'readwrite', async (access, objects) => {
    await D.authorize(access, lease);
    const row = await asked(objects.get(lease.asset));
    if (!row || D.objectKey(lease.owner, lease.ws, row.hash, row.ext) !== lease.asset) throw new Error('missing_asset');
    const once = D.mediaKey(lease);
    const old = await asked(access.get(once));
    if (old) return old.token;
    access.put(lease);
    access.put({ key: once, token });
    return token;
  });
  return { url: localMedia + '/' + granted };
};
const getLease = async (token, client) => {
  const data = await transact(['access', 'objects'], 'readonly', async (access, objects) => {
    const lease = await asked(access.get(leaseKey(token)));
    if (!lease || lease.client !== client) throw new Error('locked');
    await D.authorize(access, lease);
    const row = await asked(objects.get(lease.asset));
    if (!row) throw new Error('missing_asset');
    return { lease, row };
  });
  if (!await self.clients.get(data.lease.client)) throw new Error('locked');
  return data;
};

const bounds = (range, size) => {
  if (!range) return [0, size];
  const match = /^bytes=(\d*)-(\d*)$/i.exec(range);
  if (!match || !size || (!match[1] && !match[2])) return null;
  // Suffix and upper bounds may exceed MAX_SAFE_INTEGER. Clamp before
  // converting them into actual offsets in the stored file.
  const start = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]));
  const end = match[1] && match[2] ? Math.min(size, Number(match[2]) + 1) : size;
  return start < end ? [start, end] : null;
};
const streamOf = (lease, row, start, end) => {
  let at = start;
  let closed = false;
  let stream;
  return new ReadableStream({
    start(controller) {
      stream = { owner: lease.owner, ws: lease.ws, end(error) {
        if (closed) return;
        closed = true;
        active.delete(stream);
        if (error) controller.error(error);
        else controller.close();
      } };
      active.add(stream);
    },
    async pull(controller) {
      try {
        if (at === end) return stream.end();
        if (!await self.clients.get(lease.client)) return stream.end(new Error('locked'));
        const index = Math.floor(at / D.blockSize);
        const bytes = await transact(['chunks', 'access'], 'readonly', async (chunks, access) => {
          await D.authorize(access, lease);
          return (await asked(chunks.get(D.blockKey(row.blob, index))))?.bytes;
        });
        const offset = at % D.blockSize;
        const limit = Math.min(bytes?.size || 0, offset + end - at);
        if (limit <= offset) return stream.end(new Error('missing_chunk'));
        const data = new Uint8Array(await bytes.slice(offset, limit).arrayBuffer());
        if (closed) return;
        at += data.length;
        controller.enqueue(data);
        if (at === end) stream.end();
      } catch (error) {
        stream.end(error);
      }
    },
    cancel() { closed = true; active.delete(stream); },
  }, { highWaterMark: 0 });
};
const privateHeaders = {
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
};
const localResponse = async (event, token) => {
  const request = event.request;
  if (!['GET', 'HEAD'].includes(request.method)) return new Response(null, { status: 405, headers: privateHeaders });
  if (!/^[a-f0-9]{32}$/.test(token) || !['', 'image', 'audio', 'video'].includes(request.destination)) {
    return new Response(null, { status: 404, headers: privateHeaders });
  }
  let data;
  try { data = await getLease(token, event.clientId); } catch (_) {
    return new Response(null, { status: 404, headers: privateHeaders });
  }
  const { lease, row } = data;
  const range = request.headers.get('Range');
  const cut = bounds(range, row.size);
  const headers = { ...privateHeaders, 'Accept-Ranges': 'bytes', 'Content-Type': row.mime || 'application/octet-stream',
    'Content-Security-Policy': "sandbox; default-src 'none'" };
  if (!cut) {
    headers['Content-Range'] = 'bytes */' + row.size;
    return new Response(null, { status: 416, headers });
  }
  const [start, end] = cut;
  headers['Content-Length'] = String(end - start);
  if (range) headers['Content-Range'] = 'bytes ' + start + '-' + (end - 1) + '/' + row.size;
  const body = request.method === 'HEAD' || !row.size ? null : streamOf(lease, row, start, end);
  return new Response(body, { status: range ? 206 : 200, headers });
};

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);
  if (url.origin !== origin) return;
  if (url.pathname === localMedia || url.pathname.startsWith(localMedia + '/')) {
    event.respondWith(localResponse(event, url.pathname.slice(localMedia.length + 1)));
    return;
  }
  if (event.request.method !== 'GET' || neverCache.test(url.pathname)) return;
  if (event.request.mode === 'navigate') {
    if (isAppPage(url.pathname)) event.respondWith(opened(event));
  } else {
    event.respondWith(file(event));
  }
});

self.addEventListener('message', (event) => {
  const { data, source, ports } = event;
  if (!data) return;
  if (data.revoke) { revoke(data.revoke); return; }
  const port = ports?.[0];
  if (!port) return;
  let work;
  if (data.build) {
    work = preparation.then(() => {
      const locks = globalThis.navigator?.locks;
      return locks ? locks.request('kozo:prepare-shell', () => prepare(data.build)) : prepare(data.build);
    }).then((ready) => {
      if (ready) source?.postMessage({ shell_ready: data.build });
      return { ready };
    });
    preparation = work.catch(() => {});
  } else if (data.open) {
    work = removeClosedLeases().then(() => assetLease(source, data.open));
  } else {
    return;
  }
  event.waitUntil(work.then((r) => port.postMessage(r), (error) => port.postMessage({ error: error.message })));
});
