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
      refreshing = accountEpoch().then(async (epoch) => {
        const r = await fetch('/auth/refresh', { method: 'POST', credentials: 'same-origin' });
        if (r.ok || r.status === 409) return 'renewed';
        if (r.status !== 401 && r.status !== 403) return 'offline';
        const ended = await setAccount('', true, undefined, epoch).catch((error) => error.message !== 'account_changed');
        if (!ended) return 'offline';
        return 'ended';
      }).catch(() => 'offline')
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
    const signal = init.signal ? AbortSignal.any([init.signal, stop.signal]) : stop.signal;
    signal.throwIfAborted();
    const late = setTimeout(() => stop.abort(), patience(init.method || 'GET', path));
    return fetch(path, { credentials: 'same-origin', ...init, signal }).finally(() => clearTimeout(late));
  };
  // fetch, renewing the session once on a 401 (never for /auth/* itself).
  const authed = async (path, init, send = timed, scope) => {
    const r = await send(path, init);
    if (r.status !== 401 || path.startsWith('/auth/')) return r;
    const expired = scope ? await r.text() : '';
    const how = await refresh();
    if (how === 'offline') throw new Error('the session could not be renewed');
    if (how === 'renewed') return send(path, init);
    if (scope) throw Object.assign(new Error('reauthentication_required'), { status: 401, body: expired });
    answer({ unauthenticated: true });
    return r;
  };

  // --- requests -----------------------------------------------------------------------------------------
  // keepalive only while the page is going (a save sent on `pagehide`/hidden must outlive it), and only under the
  // browser's 64 KiB cap counted in UTF-8 bytes (a Chinese character is 3): an ordinary write never carries it, so a
  // long document is never refused by that cap.
  let leaving = false;
  const keepalive = (method, body) =>
    leaving && method !== 'GET' && new TextEncoder().encode(body || '').length < 60000;
  const offline = (e) => JSON.stringify({ code: 'offline', message: `Offline: ${e && e.message || e}` });
  const request = async (input) => {
    const { id, method, path, body, save, owner, ws, generation, server_ws } = input;
    const scope = owner ? { owner, ws, generation, server_ws } : {};
    try {
      const auth = path === '/api/v1/auth/me' || path === '/auth/password' || path === '/auth/logout';
      const epoch = auth ? await accountEpoch() : undefined;
      if (path === '/auth/logout') {
        const result = await updateLogout(epoch);
        if (result === 'account_changed') return answer({ id, status: 409, body: JSON.stringify({ code: result }) });
      }
      const sync = ['/api/v1/sync/workspaces', '/api/v1/sync/tokens'].includes(path) ||
        /^\/api\/v1\/workspaces\/[^/]+\/(sync|stages)(\/|$)/.test(path);
      if (sync && !owner) throw new Error('locked');
      const send = async (c, signal) => {
        const init = {
          method, signal,
          headers: body ? { 'content-type': 'application/json' } : {},
          body: body || undefined,
          keepalive: !owner && keepalive(method, body),
        };
        const r = c ? await guardedFetch(c, path, init, timed) : await authed(path, init);
        const text = await r.text();
        if (!c && r.ok && (path === '/api/v1/auth/me' || path === '/auth/password')) {
          const user = JSON.parse(text).user?.id;
          if (user) await setAccount(user, false, undefined, epoch).catch((error) => {
            if (error.message === 'account_changed') throw error;
          });
        }
        if (save && r.ok) {
          try {
            const file = JSON.parse(text);
            saveFile(file.name, file.content_type, file.data_base64);
            return { status: r.status, body: JSON.stringify({ name: file.name }) };
          } catch (error) {
            return { status: 0, body: JSON.stringify({ code: 'bad_export', message: error.message }) };
          }
        }
        return { status: r.status, body: text };
      };
      const result = owner ? await withScope(input, send) : await send();
      answer({ id, ...scope, ...result });
    } catch (error) {
      const changed = error.message === 'account_changed';
      const status = error.status || (changed ? 409 : 0);
      const body = error.body || (changed ? JSON.stringify({ code: 'account_changed' }) : offline(error));
      answer({ id, ...scope, status, body });
    }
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
  const inviteTaken = (expected) => {
    const current = new URL(location.href);
    const pending = current.searchParams.get('invite');
    if (pending === null || (expected && pending !== expected)) return;
    current.searchParams.delete('invite');
    history.replaceState(history.state, '', current);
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
    if (ws.startsWith('{')) return subscribeScoped(JSON.parse(ws));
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
          if (how === 'ended') answer({ unauthenticated: true });
        });
      }, ms);
      again(1000);
    };
  };

  // EventSource cannot attach the expected-account header. A scoped stream
  // uses fetch and stays under the same abort and authorization as other RPCs.
  const subscribeScoped = (scope) => {
    events?.close();
    following = '';
    const { owner, ws, generation, server_ws } = scope;
    if (!server_ws) { events = null; return; }
    const stop = new AbortController();
    let reopen, opened = false, delay = 1000;
    const source = { close() { stop.abort(); clearTimeout(reopen); } };
    events = source;
    const run = async () => {
      let retry = true;
      try {
        await withScope(scope, async (c, signal) => {
          const request = '/api/v1/workspaces/' + D.encode(server_ws) + '/events';
          const r = await guardedFetch(c, request, { method: 'GET', signal: AbortSignal.any([signal, stop.signal]) });
          if (!r.ok || !r.body || !r.headers.get('content-type')?.startsWith('text/event-stream')) {
            retry = r.status >= 500;
            return;
          }
          delay = 1000;
          if (opened) answer({ host: 'resumed', value: '', ...scope });
          opened = true;
          const reader = r.body.pipeThrough(new TextDecoderStream()).getReader();
          let text = '', event = '', data = [];
          try {
            for (;;) {
              const part = await reader.read();
              if (part.done) break;
              text += part.value;
              for (let end; (end = text.indexOf('\n')) !== -1;) {
                const line = text.slice(0, end).replace(/\r$/, '');
                text = text.slice(end + 1);
                if (!line) {
                  if (event && data.length) {
                    await verify(c);
                    signal.throwIfAborted();
                    stop.signal.throwIfAborted();
                    answer({ sse: data.join('\n'), event, owner, ws, generation, server_ws });
                  }
                  event = '';
                  data = [];
                } else if (line.startsWith('event:')) {
                  event = line.slice(6).replace(/^ /, '');
                } else if (line.startsWith('data:')) {
                  data.push(line.slice(5).replace(/^ /, ''));
                }
              }
            }
          } finally {
            await reader.cancel().catch(() => {});
          }
        });
      } catch (error) {
        if (error.message === 'locked' || error.name === 'AbortError' || error.status === 401) retry = false;
      }
      if (retry && events === source && !stop.signal.aborted) {
        reopen = setTimeout(run, delay);
        delay = Math.min(delay * 2, 30000);
      }
    };
    run();
  };

  // --- files: picked or dropped go straight to the server (their bytes never enter the program) -------------
  // Media: `PUT …/assets` of the raw bytes (streamed by the server, answered 201 with the asset). Markdown and ZIP:
  // `import.markdown` { name, content } and `import.zip` { data_base64 }, as ops.gleam declares them.
  let workspace = '';
  let pickContext = null;
  const isMedia = (f) => /^(image|video)\//.test(f.type) || /\.(png|jpe?g|gif|webp|avif|svg|mp4|m4v|mov|webm|mp3|m4a)$/i.test(f.name);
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
  const picked = async (file, context) => {
    const kind = isMedia(file) ? 'asset' : isZip(file) ? 'zip' : isMarkdown(file) ? 'markdown' : '';
    if (!kind) return;
    try {
      answer({ host: 'picked', value: JSON.stringify(await files.pick(file, context, kind)) });
    } catch (error) {
      answer({ host: 'picked', value: JSON.stringify({ ...context, name: file.name, kind, error: error.message }) });
    }
  };
  const pickLocal = (arg, onlyImport = false) => {
    const context = JSON.parse(arg);
    if (!context.local) return;
    const input = document.createElement('input');
    input.type = 'file';
    input.multiple = !context.restore;
    input.accept = context.restore ? '.zip' : onlyImport ? '.md,.markdown,.zip' : 'image/*,video/*,.mp3,.m4a,.md,.markdown,.zip';
    input.onchange = () => { for (const file of input.files || []) picked(file, context); };
    input.click();
  };
  const pick = (arg) => {
    if (arg.startsWith('{')) return pickLocal(arg);
    const parts = String(arg || '').split('\n');
    const pickWs = parts[0] || workspace;
    const pickUid = parts.length > 1 ? (parseInt(parts[1], 10) || 0) : 0;
    if (pickWs) workspace = pickWs;
    const input = document.createElement('input');
    input.type = 'file';
    input.multiple = true;
    input.accept = 'image/*,video/*,.mp3,.m4a,.md,.markdown,.zip';
    input.onchange = () => { for (const f of input.files || []) send(f, pickWs, pickUid, ''); };
    input.click();
  };
  const pickImport = (arg) => {
    if (arg.startsWith('{')) return pickLocal(arg, true);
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
    for (const f of (e.dataTransfer && e.dataTransfer.files) || []) {
      if (pickContext?.local) picked(f, pickContext);
      else send(f, dropWs, 0, dropDoc);
    }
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

  // --- the device's store (kozo_core/local.pion owns the record encoding) ---
  const D = KozoDisk;
  const { asked, transact } = D;
  const page = typeof crypto !== 'undefined' ? crypto.randomUUID() : Math.random().toString(36).slice(2);
  const originKey = D.encode(location.origin);
  const ownerOf = (user) => originKey + '/' + D.encode(user);
  const guestOwner = ownerOf('local');
  const guestVersion = (ws) => D.workspaceVersion(guestOwner, ws);
  const scopeOf = (key) => {
    const [origin, user, ws] = key.split('/');
    return { owner: origin + '/' + user, ws: decodeURIComponent(ws || '') };
  };
  const record = (d) => ({ key: d.key, seq: d.seq, dirty: d.dirty, updated: d.updated, head: d.head, body: d.body || '' });
  const DOCS_MOST = 500;
  let unlocked;
  const running = new Set();
  const abortIn = (owner, ws) => {
    for (const stop of running) if (stop.owner === owner && (!ws || stop.ws === ws)) stop.abort();
  };
  const grant = (c) => {
    if (!unlocked || c.owner !== unlocked.owner || (c.generation && c.generation !== unlocked.generation)) throw new Error('locked');
    return { ...c, page, generation: unlocked.generation };
  };
  const scopeGuard = (access, c) => D.authorize(access, grant(c));
  const checkBookOwner = async (access, owner) => {
    if (D.isLocal(owner)) {
      if (unlocked?.owner !== owner) throw new Error('locked');
      return;
    }
    const account = await asked(access.get(D.accountKey));
    if (account && account.owner !== owner) throw new Error('locked');
  };
  const verify = (c) => transact(['access'], 'readonly', (access) => scopeGuard(access, c));
  const notifyWorker = (data) => globalThis.navigator?.serviceWorker?.controller?.postMessage(data);
  const localLock = (owner, ws) => {
    abortIn(owner, ws);
    if (!ws && unlocked?.owner === owner) unlocked = undefined;
    files.revoke(owner, ws);
    notifyWorker({ revoke: { owner, ws } });
  };

  let channel = null;
  const tellPages = (said) => { try { channel?.postMessage(said); } catch (_) { /* notifications are hints */ } };
  try {
    channel = new BroadcastChannel('kozo_offline_v1');
    channel.onmessage = ({ data }) => {
      if (!data) return;
      if (data.lock) {
        localLock(data.lock.owner, data.lock.ws);
        if (data.lock.account && pageOwner === data.lock.owner) answer({ host: 'signed_out', value: '' });
        return;
      }
      if (!data.sync_changed) { answer(data); return; }
      const { owner, ws, seq } = data.sync_changed;
      const current = unlocked;
      if (!current || owner !== current.owner) return;
      verify({ owner, ws, generation: current.generation }).then(() => {
        if (unlocked === current) answer({ sync_changed: { owner, ws, seq } });
      }).catch(() => { /* a later lock can invalidate an earlier wake-up */ });
    };
  } catch (_) { /* storage CAS also works without notifications */ }

  const accountEpoch = () => transact(['access'], 'readonly', async (access) =>
    (await asked(access.get(D.accountKey)))?.epoch || '').catch(() => undefined);
  let pageOwner = '';
  const setAccount = async (user, ended, save, epoch, expectedOwner) => {
    const owner = user ? ownerOf(user) : '';
    const old = await transact(['access', 'session', 'archives'], 'readwrite', async (access, session, archives) => {
      const current = await asked(access.get(D.accountKey));
      if ((epoch !== undefined && (current?.epoch || '') !== epoch) ||
          (expectedOwner && current?.owner && current.owner !== expectedOwner)) throw new Error('account_changed');
      const next = ended ? '' : owner;
      if (!current || current.owner !== next) {
        if (current?.owner) await D.cleanRecordStages(archives, current.owner, '', () => true);
        access.put({ key: D.accountKey, owner: next, epoch: crypto.randomUUID() });
        // The cached account is useful only for the identity just confirmed.
        if (save === undefined) session.delete(originKey);
      }
      if (save !== undefined) {
        if (save) session.put({ key: originKey, value: save });
        else session.delete(originKey);
      }
      return current?.owner;
    });
    if (!ended) pageOwner = owner;
    if (old && (ended || old !== owner)) {
      localLock(old);
      tellPages({ lock: { owner: old, account: !ended } });
    }
    return true;
  };
  const updateLogout = async (epoch) => {
    try {
      await setAccount('', true, undefined, epoch, pageOwner);
    } catch (error) {
      if (error.message === 'account_changed') return 'account_changed';
      if (unlocked && !D.isLocal(unlocked.owner)) localLock(unlocked.owner);
    }
  };
  const unlock = async ({ owner, ws, generation: expected }) => {
    if (ws) {
      const c = grant({ owner, generation: expected });
      await transact(['access'], 'readwrite', async (access) => {
        await D.authorize(access, c);
        const key = D.workspaceKey(owner, ws);
        if ((await asked(access.get(key)))?.claimed) throw new Error('guest_already_claimed');
        access.delete(key);
      });
      return { generation: c.generation };
    }
    if (!owner.startsWith(originKey + '/') || owner.split('/').length !== 2) throw new Error('locked');
    const generation = crypto.randomUUID();
    await transact(['access', 'session'], 'readwrite', async (access, session) => {
      let account = await asked(access.get(D.accountKey));
      if (!D.isLocal(owner) && !account) {
        const saved = JSON.parse((await asked(session.get(originKey)))?.value || '{}');
        if (saved.user?.id && !saved.ended && !saved.leaving) {
          account = { key: D.accountKey, owner: ownerOf(saved.user.id), epoch: crypto.randomUUID() };
          access.put(account);
        }
      }
      if (!D.isLocal(owner) && account?.owner !== owner) throw new Error('locked');
      access.put({ key: D.windowKey(page), owner, generation, epoch: account?.epoch });
    });
    if (unlocked) localLock(unlocked.owner);
    unlocked = { owner, generation };
    if (!D.isLocal(owner)) pageOwner = owner;
    return { generation };
  };
  const lock = async ({ owner, ws, generation }) => {
    const c = grant({ owner, generation });
    localLock(owner, ws);
    await transact(['access', 'archives'], 'readwrite', async (access, archives) => {
      if (ws) {
        await D.authorize(access, c);
        const key = D.workspaceKey(owner, ws);
        if (!await asked(access.get(key))) access.put({ key });
        await D.revokeMedia(access, (lease) => lease.owner === owner && lease.ws === ws);
        await D.cleanRecordStages(archives, owner, ws, () => true);
      } else if ((await asked(access.get(D.windowKey(page))))?.generation === c.generation) {
        access.delete(D.windowKey(page));
        await D.revokeMedia(access, (lease) => lease.page === page);
        await D.cleanRecordStages(archives, owner, '', (stage) => stage.page === page);
      }
    });
    if (ws) tellPages({ lock: { owner, ws } });
    notifyWorker({ revoke: { owner, ws } });
  };

  const commit = ({ put = [], del = [], owner, ws, generation, import: staged }) => transact(
    ['docs', 'heads', 'meta', 'access', 'archives'], 'readwrite', async (docs, heads, meta, access, archives) => {
      const check = new Set();
      const keys = new Set();
      if (generation !== undefined || staged) {
        if (!owner || !generation) throw new Error('locked');
        await scopeGuard(access, { owner, ws, generation });
      }
      let archive, commitDigest;
      if (staged) {
        if (!ws || !staged.manifest?.startsWith('zip:') || !Number.isSafeInteger(staged.parts) ||
            staged.parts < 0 || !Number.isSafeInteger(staged.workspace_version)) throw new Error('invalid_archive_commit');
        const key = D.importKey({ owner, ws, manifest: staged.manifest });
        archive = await asked(archives.get(key));
        if (archive?.type !== 'import' || archive.workspace_version !== staged.workspace_version ||
            (archive.parts || 0) !== staged.parts) throw new Error('invalid_archive_commit');
        if (archive.page && (archive.page !== page || archive.generation !== generation)) throw new Error('locked');
        commitDigest = window.sha256(JSON.stringify([put, del]));
        if (archive.completed) {
          if (archive.commitDigest !== commitDigest) throw new Error('archive_commit_conflict');
          return { seqs: archive.seqs, said: [], imported: archive.completed };
        }
        const current = (await asked(meta.get(D.workspaceVersion(owner, ws))))?.value || 0;
        if (current !== staged.workspace_version || archive.restore && current !== 0) throw new Error('view_changed');
      }
      for (const { key } of [...put, ...del]) {
        if (generation === undefined && !D.syncKey(key)) continue;
        if (keys.has(key)) throw new Error('duplicate_record');
        keys.add(key);
        const scope = scopeOf(key);
        if (owner && owner !== scope.owner) throw new Error('locked');
        if (ws && ws !== scope.ws) throw new Error('locked');
        if (check.has(scope.ws)) continue;
        await scopeGuard(access, { ...scope, generation });
        check.add(scope.ws);
      }
      const there = await Promise.all(put.map((p) => asked(heads.get(p.key))));
      const gone = await Promise.all(del.map((d) => asked(heads.get(d.key))));
      const stale = (p, r) => D.syncKey(p.key) ? (r?.seq || 0) !== p.seq : r?.dirty && r.by !== page && r.seq !== p.seq;
      const mismatches = put.filter((p, i) => stale(p, there[i]))
        .concat(del.filter((d, i) => D.syncKey(d.key) && stale(d, gone[i])));
      if (mismatches.length) {
        const clash = await Promise.all(mismatches.map(async (p) => {
          const row = await asked(docs.get(p.key));
          return record(row || { key: p.key, seq: 0, head: '', body: '', dirty: false, updated: 0 });
        }));
        return { clash };
      }
      const count = await asked(meta.get('seq'));
      let seq = count?.value || 0;
      const said = [];
      const changed = new Map();
      const changedKey = (key, seq) => {
        const scope = scopeOf(key);
        changed.set(D.partKey(scope.owner, scope.ws), { sync_changed: { ...scope, seq } });
      };
      const seqs = [];
      const write = (p) => {
        const r = { key: p.key, seq: ++seq, dirty: !!p.dirty, updated: p.updated, head: p.head, body: p.body, by: page };
        docs.put(r);
        heads.put(D.head(r));
        if (D.syncKey(r.key)) changedKey(r.key, r.seq);
        else said.push({ stored: record(r) });
        return seq;
      };
      for (let i = 0; i < put.length; i++) {
        const p = put[i];
        // Preserve the v1 draft and its merge base when this space first
        // acquires a strong-sync record.
        if (D.spaceKey(p.key) && !there[i]) {
          const prefix = p.key.slice(0, p.key.lastIndexOf('/') + 1);
          const oldHeads = await asked(heads.getAll(D.below(prefix)));
          for (const h of oldHeads) {
            if (!D.syncKey(h.key) && h.dirty) {
              const original = await asked(docs.get(h.key));
              archives.put({ key: 'legacy:' + original.key, original });
            }
          }
        }
        seqs.push(write(p));
      }
      let imported, records = 0;
      if (archive) {
        for (let part = 0; part < staged.parts; part++) {
          const row = await asked(archives.get(D.importPart(archive.key, part)));
          if (!row) throw new Error('missing_archive_part');
          for (const p of row.records) {
            if (keys.has(p.key)) throw new Error('duplicate_record');
            keys.add(p.key);
            const scope = scopeOf(p.key);
            if (!D.syncKey(p.key) || scope.owner !== owner || scope.ws !== ws) throw new Error('locked');
            const past = await asked(heads.get(p.key));
            if ((past?.seq || 0) !== p.seq) {
              const now = await asked(docs.get(p.key));
              throw Object.assign(new Error('view_changed'), { clash: now ? [record(now)] : [] });
            }
            write(p);
            records++;
          }
          archives.put({ key: row.key, digest: row.digest });
        }
      }
      del.forEach((d, i) => {
        const r = gone[i];
        if (D.syncKey(d.key)) {
          const tombstone = { key: d.key, seq: ++seq, head: '', body: '', dirty: false, updated: 0, tombstone: true };
          docs.put(tombstone);
          heads.put(D.head(tombstone));
          changedKey(d.key, tombstone.seq);
        } else if (r && !stale(d, r)) {
          docs.delete(d.key);
          heads.delete(d.key);
          said.push({ unstored: d.key, to: d.to || '', seq: ++seq });
        }
      });
      if (archive) {
        const workspace_version = changed.get(D.partKey(owner, ws))?.sync_changed.seq || archive.workspace_version;
        if (!workspace_version) throw new Error('invalid_archive_commit');
        imported = { manifest: staged.manifest, records, workspace_version };
        archives.put({ ...archive, commitDigest, seqs, completed: imported });
        if (archive.page) archives.delete(D.recordStage(archive.key));
      }
      for (const { sync_changed: scope } of changed.values()) {
        meta.put({ key: D.workspaceVersion(scope.owner, scope.ws), value: scope.seq });
      }
      meta.put({ key: 'seq', value: seq });
      return { seqs, said: said.concat([...changed.values()]), imported };
    });
  const evict = (most) => transact(['docs', 'heads'], 'readwrite', async (docs, heads) => {
    const clean = (await asked(heads.getAll())).filter((d) => !D.syncKey(d.key) && !d.dirty).sort((a, b) => b.updated - a.updated);
    for (const d of clean.slice(most)) { docs.delete(d.key); heads.delete(d.key); }
    return clean.length;
  });
  const guestSpace = (row) => {
    if (!row?.body || !D.spaceKey(row.key)) return null;
    const state = JSON.parse(row.body);
    if (state.server_id !== '' || !state.replica || state.cursor || state.batch_id || state.consumed) return null;
    return { ws: scopeOf(row.key).ws, name: state.name, seq: row.seq };
  };
  const guestScope = (c) => {
    if (!c.generation || D.isLocal(c.owner)) throw new Error('locked');
    return grant({ owner: c.owner, generation: c.generation });
  };
  const guestList = (input) => {
    const c = guestScope(input);
    return transact(['heads', 'meta', 'access'], 'readonly', async (heads, meta, access) => {
      await D.authorize(access, c);
      const guests = [];
      for (const row of await asked(heads.index('owner_spaces').getAll(guestOwner))) {
        const space = guestSpace(row);
        if (!space || await asked(access.get(D.workspaceKey(guestOwner, space.ws)))) continue;
        guests.push({ ...space, seq: (await asked(meta.get(guestVersion(space.ws))))?.value || space.seq });
      }
      return { guests };
    });
  };
  const guestClaim = async (input) => {
    const c = guestScope(input);
    const { ws, seq } = input;
    if (typeof ws !== 'string' || !ws || !Number.isSafeInteger(seq) || seq < 1) throw new Error('invalid_guest');
    const copy = () => transact(['docs', 'heads', 'meta', 'objects', 'archives', 'access'], 'readwrite',
      async (docs, heads, meta, objects, archives, access) => {
        await D.authorize(access, c);
        const flag = D.workspaceKey(guestOwner, ws);
        const claimed = await asked(access.get(flag));
        if (claimed?.claimed === c.owner && claimed.seq === seq) return;
        if (claimed) throw new Error('guest_already_claimed');
        const segment = '/' + D.encode(ws) + '/';
        const from = guestOwner + segment;
        const to = c.owner + segment;
        const source = guestSpace(await asked(heads.get(from + '%00sync%2Fspace')));
        const current = (await asked(meta.get(guestVersion(ws))))?.value || source?.seq;
        if (!source || current !== seq) throw new Error('guest_changed');
        const sourceArchives = D.partKey(guestOwner, ws) + '/zip:';
        const targetArchives = D.partKey(c.owner, ws) + '/zip:';
        if (await asked(heads.getKey(D.below(to))) || await asked(objects.getKey(D.objectRange(c.owner, ws))) ||
            await asked(archives.getKey(D.below(targetArchives)))) throw new Error('guest_target_exists');
        await D.applyCursor(docs.openCursor(D.below(from)), (r) => {
          const copied = { ...r, key: to + r.key.slice(from.length) };
          docs.put(copied);
          heads.put(D.head(copied));
        });
        // Both private metadata rows can refer to the same immutable bytes.
        // Existing originals were fully checked and published before linking.
        await D.applyCursor(objects.openCursor(D.objectRange(guestOwner, ws)), (r) => {
          objects.put({ ...r, key: D.objectKey(c.owner, ws, r.hash, r.ext) });
        });
        await D.applyCursor(archives.openCursor(D.below(sourceArchives)), (r) => {
          archives.put({ ...r, key: targetArchives + r.key.slice(sourceArchives.length) });
        });
        meta.put({ key: D.workspaceVersion(c.owner, ws), value: seq });
        access.put({ key: flag, claimed: c.owner, seq });
      });
    const locks = globalThis.navigator?.locks;
    if (locks) {
      // The local writer holds this lock in shared mode while copying a
      // selected original or import. A crash releases it automatically.
      await locks.request(D.guestLock(guestOwner, ws), copy);
    } else {
      await copy();
    }
    localLock(guestOwner, ws);
    tellPages({ lock: { owner: guestOwner, ws } });
    return { ws };
  };
  const sha256 = async (c) => {
    const encoder = new TextEncoder();
    const digest = async (bytes) => [...new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))]
      .map((byte) => byte.toString(16).padStart(2, '0')).join('');
    if (!Object.hasOwn(c, 'items')) return { sha256: await digest(encoder.encode(c.text)) };
    if (!Array.isArray(c.items)) throw new Error('invalid_body_page');
    if (!c.ws) throw new Error('locked');
    return withScope(c, async (_, signal) => {
      for (const item of c.items) {
        signal.throwIfAborted();
        if (typeof item?.text !== 'string' || /[\uD800-\uDFFF]/u.test(item.text) ||
            !Number.isSafeInteger(item.size) || item.size < 0 || !/^[a-f0-9]{64}$/.test(item.sha256 || '')) {
          throw new Error('invalid_body_page');
        }
        const bytes = encoder.encode(item.text);
        if (bytes.length !== item.size) throw new Error('length_mismatch');
        if (await digest(bytes) !== item.sha256) throw new Error('checksum_mismatch');
      }
      return {};
    });
  };
  const storeOps = {
    session: async ({ key }) => ({ value: (await transact(['session'], 'readonly', (s) => asked(s.get(key))))?.value || '' }),
    keep_session: async ({ key, value }) => {
      const snap = JSON.parse(value || '{}');
      const ending = !!snap.leaving || !!snap.ended;
      if (key === originKey && (!value || ending)) {
        await setAccount(snap.user?.id, true, value, undefined, pageOwner);
      } else {
        await transact(['session', 'access'], 'readwrite', async (s, access) => {
          if (key === originKey && snap.user?.id) {
            const current = await asked(access.get(D.accountKey));
            if (current && current.owner !== ownerOf(snap.user.id)) throw new Error('account_changed');
          }
          if (value) s.put({ key, value });
          else s.delete(key);
        });
      }
      if (!value || ending) tellPages({ host: 'signed_out', value: snap.leaving ? 'leaving' : '' });
    },
    unlock,
    lock,
    guest_list: guestList,
    guest_claim: guestClaim,
    uuid: ({ count }) => {
      if (!Number.isSafeInteger(count) || count < 1 || count > 1024) throw new Error('invalid_count');
      return { ids: Array.from({ length: count }, () => crypto.randomUUID()) };
    },
    keep_folder: ({ key, value }) => transact(['folders'], 'readwrite', async (s) => { s.put({ key, value }); }),
    open: async ({ owner, ws, generation }) => {
      const found = await transact(['docs', 'heads', 'folders', 'access', 'meta'], 'readonly', async (docs, heads, folders, access, meta) => {
        await checkBookOwner(access, owner);
        if (generation !== undefined) await scopeGuard(access, { owner, ws, generation });
        const range = D.below(owner + '/' + (ws ? D.encode(ws) + '/' : ''));
        const [d, f] = await Promise.all([asked(heads.getAll(range)), asked(folders.getAll(range))]);
        const allowed = new Map();
        const visible = [];
        for (const row of d) {
          if (row.tombstone) continue;
          if (D.syncKey(row.key)) {
            const scope = scopeOf(row.key);
            if (!allowed.has(scope.ws)) {
              const ok = await Promise.resolve().then(() => scopeGuard(access, { ...scope, generation })).then(() => true, () => false);
              allowed.set(scope.ws, ok);
            }
            if (!allowed.get(scope.ws)) continue;
          }
          visible.push(record(row.dirty && !D.syncKey(row.key) ? await asked(docs.get(row.key)) : row));
        }
        const version = ws ? (await asked(meta.get(D.workspaceVersion(owner, ws))))?.value || 0 : undefined;
        return { docs: visible, folders: f, workspace_version: version };
      });
      if (found.docs.filter((d) => !D.syncKey(d.key)).length > DOCS_MOST) evict(DOCS_MOST).catch(() => {});
      return found;
    },
    get: ({ key, owner, ws, generation, seq }) => transact(['docs', 'access'], 'readonly', async (docs, access) => {
      if (generation !== undefined || D.syncKey(key)) {
        const scope = scopeOf(key);
        if ((owner && owner !== scope.owner) || (ws && ws !== scope.ws)) throw new Error('locked');
        await scopeGuard(access, { ...scope, generation });
      }
      await checkBookOwner(access, scopeOf(key).owner);
      const d = await asked(docs.get(key));
      if (seq !== undefined && (!d || d.seq !== seq || d.tombstone)) throw new Error('view_changed');
      return { doc: d ? record(d) : null };
    }),
    commit: async (c) => {
      let r;
      try { r = await commit(c); } catch (e) {
        if (c.import && ['duplicate_record', 'view_changed'].includes(e.message)) {
          const key = D.importKey({ ...c, manifest: c.import.manifest });
          await transact(['access', 'archives'], 'readwrite', async (access, archives) => {
            await scopeGuard(access, c);
            await D.cleanRecordStages(archives, c.owner, c.ws, (stage) => stage.archive === key && stage.page === page);
          }).catch(() => {});
        }
        if (e.clash?.length) return { ok: false, clash: e.clash };
        if (c.import || e.name !== 'QuotaExceededError' || [...(c.put || []), ...(c.del || [])].some((d) => D.syncKey(d.key))) throw e;
        if (!await evict(0)) throw e;
        r = await commit(c);
      }
      if (r.clash) return { ok: false, clash: r.clash };
      for (const s of r.said) tellPages(s);
      return { seqs: r.seqs, import: r.imported };
    },
    forget: ({ owner }) => transact(['docs', 'heads', 'folders'], 'readwrite', async (docs, heads, folders) => {
      const range = D.below(owner + '/');
      for (const d of await asked(heads.getAll(range))) {
        if (!d.dirty && !D.syncKey(d.key)) { docs.delete(d.key); heads.delete(d.key); }
      }
      folders.delete(range);
    }),
    sha256,
    storage: async ({ persist }) => {
      const storage = globalThis.navigator?.storage;
      const persisted = persist ? await storage?.persist() : await storage?.persisted();
      const { usage = 0, quota = 0 } = await storage?.estimate() || {};
      return { usage, quota, persisted: Boolean(persisted), shell_ready: shellReady };
    },
  };
  const withScope = async (input, work) => {
    if (!input.generation) throw new Error('locked');
    const c = grant(input);
    const stop = Object.assign(new AbortController(), { owner: c.owner, ws: c.ws });
    running.add(stop);
    try {
      await verify(c);
      stop.signal.throwIfAborted();
      const result = await work(c, stop.signal);
      stop.signal.throwIfAborted();
      await verify(c);
      return result;
    } finally {
      running.delete(stop);
    }
  };
  const guardedFetch = (c, path, init, send = (p, i) => fetch(p, { credentials: 'same-origin', ...i })) => {
    const target = new URL(path, location.origin);
    const { pathname } = target;
    const method = init.method || 'GET';
    const base = '/api/v1/workspaces/' + D.encode(c.server_ws || '');
    const accountAction = !c.ws && !c.server_ws && (
      method === 'GET' && ['/api/v1/auth/me', '/api/v1/auth/providers', '/api/v1/system/health', '/api/v1/workspaces', '/api/v1/tokens', '/api/v1/tokens/status'].includes(pathname) ||
      method === 'POST' && ['/api/v1/sync/tokens', '/api/v1/invites/accept'].includes(pathname) ||
      method === 'DELETE' && /^\/api\/v1\/tokens\/[a-zA-Z0-9_-]+$/.test(pathname) && pathname !== '/api/v1/tokens/status'
    );
    const createsWorkspace = c.ws && !c.server_ws && method === 'POST' && pathname === '/api/v1/sync/workspaces';
    const workspaceAction = c.ws && c.server_ws && (pathname === base || pathname.startsWith(base + '/'));
    if (D.isLocal(c.owner) || !path.startsWith('/api/v1/') || target.origin !== location.origin ||
        (!accountAction && !createsWorkspace && !workspaceAction)) throw new Error('invalid_source');
    const headers = { ...init.headers, 'X-Kozo-Expected-User': decodeURIComponent(c.owner.split('/')[1]) };
    return authed(path, { ...init, headers, cache: 'no-store', redirect: 'error' }, async (p, i) => {
      await verify(c);
      i.signal?.throwIfAborted();
      return send(p, i);
    }, c);
  };
  const worker = (data) => new Promise((resolve, reject) => {
    const controller = globalThis.navigator?.serviceWorker?.controller;
    if (!controller) return reject(new Error('worker_unavailable'));
    const ports = new MessageChannel();
    const done = (result) => {
      clearTimeout(timeout);
      ports.port1.close();
      if (result?.error) reject(new Error(result.error));
      else resolve(result);
    };
    const timeout = setTimeout(() => done({ error: 'worker_unavailable' }), 5000);
    ports.port1.onmessage = ({ data }) => done(data);
    controller.postMessage(data, [ports.port2]);
  });
  const files = kozoFiles({ grant, verify, withScope, guardedFetch, worker });
  if (globalThis.navigator?.locks) files.cleanInterruptedStages().catch(() => {});

  const store = async (arg) => {
    let id = 0;
    let scope = {};
    try {
      const c = JSON.parse(arg);
      id = c.id;
      const { owner, ws, generation } = c;
      if (owner) scope = { owner, ws, generation };
      const op = storeOps[c.op] || files.ops[c.op];
      if (!op || !Object.hasOwn(storeOps, c.op) && !Object.hasOwn(files.ops, c.op)) throw new Error('unknown_operation');
      answer({ store: id, ...scope, ok: true, ...await op(c) });
    } catch (error) {
      const code = error.name === 'QuotaExceededError' ? 'quota' : error.name === 'Error' ? error.message : error.name;
      answer({ store: id, ...scope, ok: false, error: code, ...(error.status ? { status: error.status } : {}),
        ...(error.missing ? { missing: error.missing } : {}) });
    }
  };

  // --- the network there or gone, as the browser says it (the program finds out for itself besides) --------------
  window.addEventListener('online', () => answer({ host: 'online', value: '' }));
  window.addEventListener('offline', () => answer({ host: 'offline', value: '' }));

  // --- prepare the complete app build, including every self-hosted font ---
  let shellReady = false;
  const build = document.querySelector?.('meta[name="kozo-build"]')?.content;
  if (build && globalThis.navigator?.serviceWorker) {
    const service = navigator.serviceWorker;
    const complete = () => {
      if (shellReady) return;
      shellReady = true;
      answer({ host: 'shell_ready', value: '1' });
    };
    const prepare = () => worker({ build }).then(({ ready }) => { if (ready) complete(); }).catch(() => {});
    service.addEventListener('message', ({ data }) => { if (data?.shell_ready === build) complete(); });
    service.addEventListener('controllerchange', prepare);
    window.addEventListener('online', prepare);
    service.register('/sw.js').then(() => service.ready).then(prepare).catch(() => {});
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
      if (name === 'kozo.subscribe') {
        workspace = arg.startsWith('{') ? JSON.parse(arg).ws : arg;
        return subscribe(arg);
      }
      if (name === 'kozo.pick') return pick(arg);
      if (name === 'kozo.pick_import') return pickImport(arg);
      if (name === 'kozo.pick_context') { pickContext = arg.startsWith('{') ? JSON.parse(arg) : null; return; }
      if (name === 'kozo.sign_in') return signIn(arg);
      if (name === 'kozo.invite_taken') return inviteTaken(arg);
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
