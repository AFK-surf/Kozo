// Kozo's page side: what only a page can do for the program (ui/packages/kozo_web/src/main.pion has the protocol).
// Loaded right after host.js, before the program starts. No third-party origin is ever contacted: requests go to this
// page's own server, fonts are served beside this file (scripts/fetch-fonts.sh).
(() => {
  const H = window.__mbhost;
  if (!H) return;
  const answers = [];
  const ready = () => { if (H.requestFrame) H.requestFrame(); };
  const answer = (a) => { answers.push(a); ready(); };

  // --- the session: a 15-minute access cookie, renewed with the refresh cookie (Path=/auth) ---------------
  // Every request that comes back 401 is tried once more after one POST /auth/refresh. Requests (and tabs' worth of
  // requests) that fail together share that one refresh: a second rotation of the same refresh token would be its
  // reuse. 409 from it means another tab rotated it a moment ago and the cookies are already new. A refresh that is
  // refused (401, 403) is the end of the session: the program is told (`{ unauthenticated }`) and shows the sign-in
  // page. One that is not answered says nothing of the session: the request it was for is offline, as any other.
  let refreshing = null;
  const refresh = () => {
    if (!refreshing) {
      refreshing = fetch('/auth/refresh', { method: 'POST', credentials: 'same-origin' })
        .then((r) => (r.ok || r.status === 409 ? 'renewed' : r.status === 401 || r.status === 403 ? 'ended' : 'offline'), () => 'offline')
        .then((how) => {
          if (how === 'ended') answer({ unauthenticated: true });
          return how;
        })
        .finally(() => { setTimeout(() => { refreshing = null; }, 0); });
    }
    return refreshing;
  };
  // How long an answer is waited for (a network that is there and answers nothing is none): `auth.me`, which the app
  // starts with, a little; a question; a write (its answer lost, the program finds out whether it landed).
  const patience = (method, path) => (path === '/api/v1/auth/me' ? 8000 : method === 'GET' ? 30000 : 60000);
  const timed = (path, init) => {
    if (typeof AbortController !== 'function') return fetch(path, { credentials: 'same-origin', ...init });
    const stop = new AbortController();
    const late = setTimeout(() => stop.abort(), patience(init.method || 'GET', path));
    return fetch(path, { credentials: 'same-origin', ...init, signal: stop.signal }).finally(() => clearTimeout(late));
  };
  // fetch, renewing the session once on a 401 (never for /auth/* itself).
  const authed = async (path, init, send = timed) => {
    const r = await send(path, init);
    if (r.status !== 401 || path.startsWith('/auth/')) return r;
    const how = await refresh();
    if (how === 'offline') throw new Error('the session could not be renewed');
    return how === 'renewed' ? send(path, init) : r;
  };

  // --- requests -----------------------------------------------------------------------------------------
  // keepalive only while the page is going (a save sent on `pagehide`/hidden must outlive it), and only under the
  // browser's 64 KiB cap counted in UTF-8 bytes (a Chinese character is 3): an ordinary write never carries it, so a
  // long document is never refused by that cap.
  let leaving = false;
  const keepalive = (method, body) =>
    leaving && method !== 'GET' && new TextEncoder().encode(body || '').length < 60000;
  H.kozoKeepalive = (method, body, going) => { const was = leaving; leaving = going; const k = keepalive(method, body); leaving = was; return k; };
  const offline = (e) => JSON.stringify({ code: 'offline', message: `Offline: ${e && e.message || e}` });
  const request = ({ id, method, path, body, save }) => {
    authed(path, {
      method,
      headers: body ? { 'content-type': 'application/json' } : {},
      body: body || undefined,
      keepalive: keepalive(method, body),
    }).then(async (r) => {
      const text = await r.text();
      // An export (`export.doc`, `export.workspace`) answers { name, content_type, data_base64 }: saved here, and only
      // its name goes on to the program.
      if (save && r.ok) {
        try {
          const file = JSON.parse(text);
          saveFile(file.name, file.content_type, file.data_base64);
          return answer({ id, status: r.status, body: JSON.stringify({ name: file.name }) });
        } catch (e) {
          return answer({ id, status: 0, body: JSON.stringify({ code: 'bad_export', message: `The export could not be saved: ${e && e.message || e}` }) });
        }
      }
      answer({ id, status: r.status, body: text });
    }, (e) => answer({ id, status: 0, body: offline(e) }));
  };

  // --- signing in: to the provider's login_url, back to this page (with its invite, if any) ------------------
  const PENDING_ROUTE_KEY = 'kozo_pending_route';
  const readPendingRoute = () => {
    try { return (typeof sessionStorage !== 'undefined' && sessionStorage.getItem(PENDING_ROUTE_KEY)) || ''; } catch (_) { return ''; }
  };
  const writePendingRoute = (p) => {
    try {
      if (typeof sessionStorage === 'undefined') return;
      if (p) sessionStorage.setItem(PENDING_ROUTE_KEY, p);
      else sessionStorage.removeItem(PENDING_ROUTE_KEY);
    } catch (_) {}
  };
  const signIn = (url) => {
    if (!url || !url.startsWith('/')) return; // same-site paths only (auth.providers gives them)
    if (location.pathname && location.pathname.startsWith('/w/')) writePendingRoute(location.pathname);
    const back = location.pathname + location.search;
    location.assign(`${url}${url.includes('?') ? '&' : '?'}return_to=${encodeURIComponent(back)}`);
  };
  // An invite link (`/?invite=<secret>`): handed to the program once and taken out of the address bar.
  // It stays in the address until it is used (a sign-in on the way brings it back by return_to).
  const params = new URLSearchParams(location.search);
  const invite = params.get('invite') || '';
  const inviteTaken = () => {
    if (!params.has('invite')) return;
    params.delete('invite');
    const rest = params.toString();
    history.replaceState(null, '', location.pathname + (rest ? `?${rest}` : '') + location.hash);
  };
  // Clean path-based URL for the open workspace and focused document: `/w/<workspace>/<doc-path>`.
  const safeDecode = (s) => { try { return decodeURIComponent(s); } catch (_) { return s; } };
  const parseRouteObj = (p) => {
    const segs = (p || '/').split('/').filter(Boolean);
    if (segs[0] !== 'w' || segs.length < 2) return { ws: '', doc: '' };
    return { ws: safeDecode(segs[1]), doc: segs.slice(2).map(safeDecode).join('/') };
  };
  const parseRoute = (p) => {
    const r = parseRouteObj(p);
    return r.ws ? `${r.ws}\n${r.doc}` : '';
  };
  let currentRoute = parseRouteObj(location.pathname);
  const initialRoute = (() => {
    const fromPath = parseRoute(location.pathname);
    if (fromPath) {
      writePendingRoute('');
      return fromPath;
    }
    const saved = readPendingRoute();
    const fromSaved = parseRoute(saved);
    if (fromSaved) {
      writePendingRoute('');
      currentRoute = parseRouteObj(saved);
      history.replaceState(null, '', saved + (location.search || '') + (location.hash || ''));
      return fromSaved;
    }
    return '';
  })();
  const setRoute = (path) => {
    if (!path || !path.startsWith('/')) return;
    currentRoute = parseRouteObj(path);
    if (path === '/') writePendingRoute('');
    if (location.pathname === path) return;
    history.replaceState(null, '', path + (location.search || '') + (location.hash || ''));
  };

  // --- the workspace's events ------------------------------------------------------------------------------
  let events = null;
  let following = '';
  const subscribe = (ws) => {
    following = ws;
    if (events) events.close();
    events = null;
    if (!ws || typeof EventSource !== 'function') return;
    const evWs = ws;
    const source = new EventSource(`/api/v1/workspaces/${encodeURIComponent(evWs)}/events`, { withCredentials: true });
    events = source;
    // Each event by its `event:` name (server/src/kozo/events/event.gleam); its data is one JSON object.
    for (const name of ['doc.changed', 'doc.moved', 'doc.deleted', 'folder.moved', 'folder.deleted', 'workspace.changed']) {
      source.addEventListener(name, (m) => answer({ sse: String(m.data), event: name, ws: evWs }));
    }
    // Followed again after a gap: what happened in it went unheard.
    let opened = false;
    source.onopen = () => {
      if (opened) answer({ host: 'resumed', value: '' });
      opened = true;
    };
    // The browser retries a dropped stream itself, but not one refused (an expired access cookie: 401): renew the
    // session and follow again, a moment later.
    source.onerror = () => {
      if (source.readyState !== EventSource.CLOSED || events !== source) return;
      const again = (ms) => setTimeout(() => {
        if (events !== source || following !== ws) return;
        refresh().then((how) => {
          if (events !== source) return;
          if (how === 'renewed') { subscribe(ws); answer({ host: 'resumed', value: '' }); }
          if (how === 'offline') again(Math.min(ms * 2, 30000));
        });
      }, ms);
      again(1000);
    };
  };

  // --- files: picked or dropped go straight to the server (their bytes never enter the program) -------------
  // Media: `PUT …/assets` of the raw bytes (streamed by the server, answered 201 with the asset). Markdown and ZIP:
  // `import.markdown` { name, content } and `import.zip` { data_base64 }, as ops.gleam declares them.
  let workspace = '';
  const isMedia = (f) => /^(image|video)\//.test(f.type) || /\.(png|jpe?g|gif|webp|avif|svg|mp4|m4v|mov|webm)$/i.test(f.name);
  const isZip = (f) => /\.zip$/i.test(f.name);
  const isMarkdown = (f) => /\.(md|markdown)$/i.test(f.name);
  const base64Of = async (f) => {
    const bytes = new Uint8Array(await f.arrayBuffer());
    let bin = '';
    for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    return btoa(bin);
  };
  const send = async (f, targetWs, uid = 0, targetPath = '') => {
    const ws = targetWs || workspace;
    if (!ws) return;
    const base = `/api/v1/workspaces/${encodeURIComponent(ws)}`;
    const kind = isMedia(f) ? 'upload' : (isZip(f) || isMarkdown(f)) ? 'import' : '';
    if (!kind) return;
    try {
      let path, init;
      if (kind === 'upload') {
        path = `${base}/assets?name=${encodeURIComponent(f.name)}`;
        init = { method: 'PUT', body: f, headers: { 'content-type': f.type || 'application/octet-stream' } };
      } else if (isZip(f)) {
        path = `${base}/import/zip`;
        init = { method: 'POST', body: JSON.stringify({ data_base64: await base64Of(f) }), headers: { 'content-type': 'application/json' } };
      } else {
        path = `${base}/import/markdown`;
        init = { method: 'POST', body: JSON.stringify({ name: f.name, content: await f.text() }), headers: { 'content-type': 'application/json' } };
      }
      // (a large file takes as long as it takes)
      const r = await authed(path, init, (p, i) => fetch(p, { credentials: 'same-origin', ...i }));
      answer({ [kind]: f.name, ws, uid, target_path: targetPath, status: r.status, body: await r.text() });
    } catch (e) {
      answer({ [kind]: f.name, ws, uid, target_path: targetPath, status: 0, body: offline(e) });
    }
  };
  const pick = (arg) => {
    const parts = String(arg || '').split('\n');
    const pickWs = parts[0] || workspace;
    const pickUid = parts.length > 1 ? (parseInt(parts[1], 10) || 0) : 0;
    if (pickWs) workspace = pickWs;
    const input = document.createElement('input');
    input.type = 'file';
    input.multiple = true;
    input.accept = 'image/*,video/*,.md,.markdown,.zip';
    input.onchange = () => { for (const f of input.files || []) send(f, pickWs, pickUid, ''); };
    input.click();
  };
  const pickImport = (arg) => {
    const pickWs = String(arg || '').trim() || workspace;
    if (pickWs) workspace = pickWs;
    const input = document.createElement('input');
    input.type = 'file';
    input.multiple = true;
    input.accept = '.md,.markdown,.zip';
    input.onchange = () => { for (const f of input.files || []) send(f, pickWs, 0, ''); };
    input.click();
  };
  window.addEventListener('dragover', (e) => { e.preventDefault(); });
  window.addEventListener('drop', (e) => {
    e.preventDefault();
    const dropWs = currentRoute.ws || workspace;
    const dropDoc = currentRoute.doc || '';
    for (const f of (e.dataTransfer && e.dataTransfer.files) || []) send(f, dropWs, 0, dropDoc);
  });

  const saveFile = (name, type, data) => {
    const bin = atob(data || '');
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const url = URL.createObjectURL(new Blob([bytes], { type: type || 'application/octet-stream' }));
    const a = document.createElement('a');
    a.href = url;
    a.download = name || 'export';
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };

  // --- the device's store (kozo_core's local.pion has the protocol and what is in the records) ----------------
  // IndexedDB `kozo_offline_v1`: `docs` (documents as they are here, unsent words among them), `folders` (listings),
  // `session` (who was last signed in), `meta` (the count every write takes its `seq` from). Best effort: where it is
  // not there, full or broken, everything is answered `ok: false`, nothing throws, and the program goes on from memory.
  //
  // Two pages of one browser never write over each other's unsent words: a commit reads what is there in the same
  // transaction, and is refused whole (`clash`, with the records) when another page has written unsent words since.
  // What is written is told to the other pages (BroadcastChannel).
  const page = Math.random().toString(36).slice(2) + Date.now().toString(36);
  const DOCS_MOST = 500;
  const asked = (r) => new Promise((done, failed) => { r.onsuccess = () => done(r.result); r.onerror = () => failed(r.error); });
  let opening = null;
  const database = () => {
    if (!opening) {
      opening = new Promise((done, failed) => {
        const r = indexedDB.open('kozo_offline_v1', 1);
        const late = setTimeout(() => failed(new Error('the store did not open')), 3000);
        r.onupgradeneeded = () => {
          for (const name of ['docs', 'folders', 'session', 'meta']) r.result.createObjectStore(name, { keyPath: 'key' });
        };
        r.onerror = () => { clearTimeout(late); failed(r.error || new Error('the store did not open')); };
        r.onsuccess = () => {
          clearTimeout(late);
          const db = r.result;
          // Gone under us (cleared by the person, another version): opened anew by the next that needs it.
          db.onclose = () => { opening = null; };
          db.onversionchange = () => { db.close(); opening = null; };
          done(db);
        };
      });
      opening.catch(() => { opening = null; });
    }
    return opening;
  };
  // `work(store of each name)` in one transaction: all of it or nothing; done once it is on the device.
  const transact = async (names, mode, work, durability) => {
    const run = (db) => new Promise((done, failed) => {
      const tx = db.transaction(names, mode, durability ? { durability } : undefined);
      let out;
      let why = null;
      tx.oncomplete = () => done(out);
      tx.onabort = () => failed(why || tx.error || new Error('the store gave up'));
      work(...names.map((n) => tx.objectStore(n))).then((v) => { out = v; }, (e) => {
        why = e;
        try { tx.abort(); } catch (_) { failed(e); }
      });
    });
    const db = await database();
    try {
      return await run(db);
    } catch (e) {
      // A connection the browser closed: once more on a new one.
      if (!e || e.name !== 'InvalidStateError') throw e;
      opening = null;
      return run(await database());
    }
  };
  const below = (owner) => IDBKeyRange.bound(`${owner}/`, `${owner}0`, false, true); // ('0' is what follows '/')
  const record = (d) => ({ key: d.key, seq: d.seq, dirty: d.dirty, updated: d.updated, head: d.head, body: d.body });
  let channel = null;
  try {
    channel = new BroadcastChannel('kozo_offline_v1');
    channel.onmessage = (m) => { if (m && m.data) answer(m.data); };
  } catch (_) { /* one page at a time, then */ }
  const tellPages = (said) => { try { if (channel) channel.postMessage(said); } catch (_) { /* as above */ } };

  const commit = ({ put = [], del = [] }) => transact(['docs', 'meta'], 'readwrite', async (docs, meta) => {
    const there = await Promise.all(put.map((p) => asked(docs.get(p.key))));
    const clash = there.filter((r, i) => r && r.dirty && r.by !== page && r.seq !== put[i].seq);
    if (clash.length) return { clash: clash.map(record) };
    const gone = await Promise.all(del.map((d) => asked(docs.get(d.key))));
    const count = await asked(meta.get('seq'));
    let seq = (count && count.value) || 0;
    const said = [];
    const seqs = [];
    for (const p of put) {
      const r = { key: p.key, seq: ++seq, dirty: !!p.dirty, updated: p.updated, head: p.head, body: p.body };
      docs.put({ ...r, by: page });
      seqs.push(seq);
      said.push({ stored: r });
    }
    del.forEach((d, i) => {
      const r = gone[i];
      // (unsent words another page wrote there since stay)
      if (!r || (r.dirty && r.by !== page && r.seq !== d.seq)) return;
      docs.delete(d.key);
      said.push({ unstored: d.key, to: d.to || '', seq: ++seq });
    });
    meta.put({ key: 'seq', value: seq });
    return { seqs, said };
  }, put.some((p) => p.dirty) ? 'strict' : undefined);
  // Documents the server has anyway go, the oldest first, until `most` are left.
  const evict = (most) => transact(['docs'], 'readwrite', async (docs) => {
    const clean = (await asked(docs.getAll())).filter((d) => !d.dirty).sort((a, b) => b.updated - a.updated);
    for (const d of clean.slice(most)) docs.delete(d.key);
    return clean.length;
  });

  const storeOps = {
    session: async ({ key }) => ({ value: ((await transact(['session'], 'readonly', (s) => asked(s.get(key)))) || {}).value || '' }),
    keep_session: async ({ key, value }) => {
      await transact(['session'], 'readwrite', async (s) => { if (value) s.put({ key, value }); else s.delete(key); });
      // Signed out here: every page of the browser is.
      const leaving = !!value && JSON.parse(value).leaving === true;
      if (!value || leaving) tellPages({ host: 'signed_out', value: leaving ? 'leaving' : '' });
    },
    keep_folder: ({ key, value }) => transact(['folders'], 'readwrite', async (s) => { s.put({ key, value }); }),
    open: async ({ owner }) => {
      const found = await transact(['docs', 'folders'], 'readonly', async (docs, folders) => {
        const [d, f] = await Promise.all([asked(docs.getAll(below(owner))), asked(folders.getAll(below(owner)))]);
        return { docs: d.map((x) => (x.dirty ? record(x) : { ...record(x), body: '' })), folders: f };
      });
      if (found.docs.length > DOCS_MOST) evict(DOCS_MOST).catch(() => {});
      return found;
    },
    get: async ({ key }) => {
      const d = await transact(['docs'], 'readonly', (s) => asked(s.get(key)));
      return { doc: d ? record(d) : null };
    },
    commit: async (c) => {
      let r;
      try {
        r = await commit(c);
      } catch (e) {
        if (!e || e.name !== 'QuotaExceededError') throw e;
        // No room: what the server has anyway makes some.
        const had = await evict(0);
        if (!had) throw e;
        r = await commit(c);
      }
      if (r.clash) return { ok: false, clash: r.clash };
      for (const s of r.said) tellPages(s);
      return { seqs: r.seqs };
    },
    forget: ({ owner }) => transact(['docs', 'folders'], 'readwrite', async (docs, folders) => {
      for (const d of await asked(docs.getAll(below(owner)))) if (!d.dirty) docs.delete(d.key);
      folders.delete(below(owner));
    }),
  };
  const store = async (arg) => {
    let id = 0;
    try {
      const c = JSON.parse(arg);
      id = c.id;
      answer({ store: id, ok: true, ...(await storeOps[c.op](c)) });
    } catch (e) {
      answer({ store: id, ok: false, error: String((e && (e.name || e.message)) || e) });
    }
  };

  // --- the network there or gone, as the browser says it (the program finds out for itself besides) --------------
  window.addEventListener('online', () => answer({ host: 'online', value: '' }));
  window.addEventListener('offline', () => answer({ host: 'offline', value: '' }));

  // --- the page itself with no server in reach: sw.js, which keeps the app's own files (never an answer of the API) -
  if (typeof navigator !== 'undefined' && navigator.serviceWorker) {
    const keepApp = () => navigator.serviceWorker.register('/sw.js').then(() => navigator.serviceWorker.ready).then((reg) => {
      const files = performance.getEntriesByType('resource').map((e) => e.name.split('#')[0]);
      const iconLink = typeof document !== 'undefined' && document.querySelector ? document.querySelector('link[rel="icon"]') : null;
      if (iconLink && iconLink.href) files.push(iconLink.href.split('#')[0]);
      else if (typeof location !== 'undefined' && location.origin) files.push(`${location.origin}/favicon.svg`);
      if (reg.active) reg.active.postMessage({ keep: [...new Set(files)] });
    }).catch(() => {});
    // (once the app runs: its files have all been asked for)
    window.addEventListener('load', () => setTimeout(keepApp, 4000));
  }

  // --- words only in memory: written as the page is hidden or goes; leaving it while there are any is asked --------
  let unsaved = false;
  const flushNow = () => { leaving = true; if (unsaved) answer({ host: 'flush', value: '' }); };
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden') flushNow();
    else leaving = false;
  });
  window.addEventListener('pagehide', flushNow);
  window.addEventListener('pageshow', () => { leaving = false; });
  window.addEventListener('beforeunload', (e) => {
    if (!unsaved) return;
    flushNow();
    e.preventDefault();
    e.returnValue = '';
  });

  const prior = H.appCalls || {};
  H.appCalls = {
    said(name) {
      if (name === 'kozo.answers') return answers.length ? JSON.stringify(answers.splice(0)) : '';
      if (name === 'kozo.origin') return location.origin;
      if (name === 'kozo.invite') return invite;
      if (name === 'kozo.route') return initialRoute;
      return prior.said ? prior.said(name) : '';
    },
    tell(name, arg) {
      if (name === 'kozo.request') return request(JSON.parse(arg));
      if (name === 'kozo.store') { store(arg); return; }
      if (name === 'kozo.subscribe') { workspace = arg; return subscribe(arg); }
      if (name === 'kozo.pick') return pick(arg);
      if (name === 'kozo.pick_import') return pickImport(arg);
      if (name === 'kozo.sign_in') return signIn(arg);
      if (name === 'kozo.invite_taken') return inviteTaken();
      if (name === 'kozo.route') return setRoute(arg);
      if (name === 'kozo.unsaved') { unsaved = arg === '1'; return; }
      if (name === 'kozo.font') { fontFaces = new Set(String(arg).split(',').map(Number)); return; }
      if (prior.tell) prior.tell(name, arg);
    },
  };

  // --- fonts: three self-hosted presets (fonts/kozo-fonts.css, made by scripts/fetch-fonts.sh) --------------
  // Face 1 (sans, the app's words): Inter, CJK from the system's PingFang SC first, then sliced Noto Sans SC.
  // Face 8 (serif): Source Serif 4 with sliced Noto Serif SC (Source Han Serif). Face 3 (code): JetBrains Mono, CJK as
  // sans. Each CJK slice is in kozo-fonts.css under the face's own family (mbface<N>), loaded only when its characters
  // are drawn; a narrow twin (mbface<N>n, OpenType pwid) serves CJK punctuation among Latin.
  const css = document.createElement('link');
  css.rel = 'stylesheet';
  css.href = '/fonts/kozo-fonts.css';
  document.head.appendChild(css);
  // The faces the page in sight draws with (the program's `kozo.font`, App::faces_in_use): 1 sans, 8 serif, 3 mono.
  // All of them until the program first says (a slice arriving before then is measured).
  let fontFaces = new Set([1, 3, 8]);
  const latin = { 1: 'inter-latin-wght-normal.woff2', 8: 'source-serif-4-latin-wght-normal.woff2', 3: 'jetbrains-mono-latin-wght-normal.woff2' };
  for (const [face, file] of Object.entries(latin)) H.faceAdd && H.faceAdd(+face, `/fonts/${file}`, 0);
  // CJK beside a Latin 400 reads light: the system's companion is drawn one weight step heavier.
  const cjk = () => {
    if (!H.setCjkFace) return;
    H.setCjkFace(1, 100, ['PingFang SC']);
    H.setCjkFace(3, 100, ['PingFang SC']);
  };
  cjk();
  // A slice that arrives later is drawn as soon as it is there: the words are measured again (cjk(): the host takes
  // its faces again), but only for a slice of a face in use (`kozo.font`: the app's sans, the code face, the preset's, and the serif
  // word mark while the sign-in page shows).
  // A slice of a face not in use (the serif's after the preset changed back, one warmed ahead below) changes no word
  // shown, and measuring the page again for it would cost a frame for nothing.
  let again = 0;
  const inUse = (family) => {
    const m = /^"?mbface(\d+)/.exec(family || '');
    if (!m) return true;
    const face = +m[1];
    return fontFaces.has(face);
  };
  if (document.fonts && document.fonts.addEventListener) {
    document.fonts.addEventListener('loadingdone', (e) => {
      const loaded = (e && e.fontfaces) || [];
      if (loaded.length && !loaded.some((ff) => inUse(ff.family))) return;
      clearTimeout(again);
      again = setTimeout(() => { cjk(); ready(); }, 30);
    });
  }
  // The other presets' Latin files fetched and decoded while the page is idle after it is first drawn, so the first
  // change to one draws at once (no file to wait for, no second measuring as it arrives).
  const idle = window.requestIdleCallback ? (f) => window.requestIdleCallback(f, { timeout: 4000 }) : (f) => setTimeout(f, 1500);
  const warm = () => {
    if (!document.fonts || !document.fonts.load) return;
    const sample = 'The quick brown fox 0123456789 — “Kozo”';
    for (const face of [8, 3]) {
      for (const style of ['', 'italic ']) {
        for (const weight of [400, 700]) document.fonts.load(`${style}${weight} 18px mbface${face}`, sample).catch(() => {});
      }
    }
  };
  setTimeout(() => idle(warm), 2000);
})();
