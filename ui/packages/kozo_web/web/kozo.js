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
  // reuse. 409 from it means another tab rotated it a moment ago and the cookies are already new. A refresh that
  // fails is the end of the session: the program is told (`{ unauthenticated }`) and shows the sign-in page.
  let refreshing = null;
  const refresh = () => {
    if (!refreshing) {
      refreshing = fetch('/auth/refresh', { method: 'POST', credentials: 'same-origin' })
        .then((r) => r.ok || r.status === 409, () => false)
        .then((ok) => {
          if (!ok) answer({ unauthenticated: true });
          return ok;
        })
        .finally(() => { setTimeout(() => { refreshing = null; }, 0); });
    }
    return refreshing;
  };
  // fetch, renewing the session once on a 401 (never for /auth/* itself).
  const authed = async (path, init) => {
    const r = await fetch(path, { credentials: 'same-origin', ...init });
    if (r.status !== 401 || path.startsWith('/auth/')) return r;
    return (await refresh()) ? fetch(path, { credentials: 'same-origin', ...init }) : r;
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
  const signIn = (url) => {
    if (!url || !url.startsWith('/')) return; // same-site paths only (auth.providers gives them)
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

  // --- the workspace's events ------------------------------------------------------------------------------
  let events = null;
  let following = '';
  const subscribe = (ws) => {
    following = ws;
    if (events) events.close();
    events = null;
    if (!ws || typeof EventSource !== 'function') return;
    const source = new EventSource(`/api/v1/workspaces/${encodeURIComponent(ws)}/events`, { withCredentials: true });
    events = source;
    // Each event by its `event:` name (server/src/kozo/events/event.gleam); its data is one JSON object.
    for (const name of ['doc.changed', 'doc.moved', 'doc.deleted', 'workspace.changed']) {
      source.addEventListener(name, (m) => answer({ sse: String(m.data), event: name }));
    }
    // The browser retries a dropped stream itself, but not one refused (an expired access cookie: 401): renew the
    // session and follow again, a moment later.
    source.onerror = () => {
      if (source.readyState !== EventSource.CLOSED || events !== source) return;
      setTimeout(() => {
        if (events !== source || following !== ws) return;
        refresh().then((ok) => { if (ok && events === source) subscribe(ws); });
      }, 1000);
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
  const send = async (f) => {
    if (!workspace) return;
    const base = `/api/v1/workspaces/${encodeURIComponent(workspace)}`;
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
      const r = await authed(path, init);
      answer({ [kind]: f.name, status: r.status, body: await r.text() });
    } catch (e) {
      answer({ [kind]: f.name, status: 0, body: offline(e) });
    }
  };
  const pick = (ws) => {
    workspace = ws || workspace;
    const input = document.createElement('input');
    input.type = 'file';
    input.multiple = true;
    input.accept = 'image/*,video/*,.md,.markdown,.zip';
    input.onchange = () => { for (const f of input.files || []) send(f); };
    input.click();
  };
  window.addEventListener('dragover', (e) => { e.preventDefault(); });
  window.addEventListener('drop', (e) => {
    e.preventDefault();
    for (const f of (e.dataTransfer && e.dataTransfer.files) || []) send(f);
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

  // --- unsaved words: written as the page is hidden or goes; leaving it while any are not yet saved is asked ---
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
      return prior.said ? prior.said(name) : '';
    },
    tell(name, arg) {
      if (name === 'kozo.request') return request(JSON.parse(arg));
      if (name === 'kozo.subscribe') { workspace = arg; return subscribe(arg); }
      if (name === 'kozo.pick') return pick(arg);
      if (name === 'kozo.sign_in') return signIn(arg);
      if (name === 'kozo.invite_taken') return inviteTaken();
      if (name === 'kozo.unsaved') { unsaved = arg === '1'; return; }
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
  css.href = './fonts/kozo-fonts.css';
  document.head.appendChild(css);
  const latin = { 1: 'inter-latin-wght-normal.woff2', 8: 'source-serif-4-latin-wght-normal.woff2', 3: 'jetbrains-mono-latin-wght-normal.woff2' };
  for (const [face, file] of Object.entries(latin)) H.faceAdd && H.faceAdd(+face, `./fonts/${file}`, 0);
  // CJK beside a Latin 400 reads light: the system's companion is drawn one weight step heavier.
  const cjk = () => {
    if (!H.setCjkFace) return;
    H.setCjkFace(1, 100, ['PingFang SC']);
    H.setCjkFace(3, 100, ['PingFang SC']);
  };
  cjk();
  // A slice that arrives later is drawn as soon as it is there.
  let again = 0;
  if (document.fonts && document.fonts.addEventListener) {
    document.fonts.addEventListener('loadingdone', () => {
      clearTimeout(again);
      again = setTimeout(() => { cjk(); ready(); }, 30);
    });
  }
})();
