// Kozo's page side: what only a page can do for the program (ui/packages/kozo_web/src/main.pion has the protocol).
// Loaded right after host.js, before the program starts. No third-party origin is ever contacted: requests go to this
// page's own server, fonts are served beside this file (scripts/fetch-fonts.sh).
(() => {
  const H = window.__mbhost;
  if (!H) return;
  const answers = [];
  const ready = () => { if (H.requestFrame) H.requestFrame(); };
  const answer = (a) => { answers.push(a); ready(); };

  // --- requests -----------------------------------------------------------------------------------------
  const request = ({ id, method, path, body }) => {
    fetch(path, {
      method,
      credentials: 'same-origin',
      headers: body ? { 'content-type': 'application/json' } : {},
      body: body || undefined,
    }).then(async (r) => answer({ id, status: r.status, body: await r.text() }),
      (e) => answer({ id, status: 0, body: JSON.stringify({ error: { message: `Offline: ${e && e.message || e}` } }) }));
  };

  // --- the workspace's events ------------------------------------------------------------------------------
  let events = null;
  const subscribe = (ws) => {
    if (events) events.close();
    events = null;
    if (!ws || typeof EventSource !== 'function') return;
    events = new EventSource(`/api/v1/workspaces/${encodeURIComponent(ws)}/events`, { withCredentials: true });
    events.onmessage = (m) => answer({ sse: String(m.data) });
    events.addEventListener('doc.changed', (m) => answer({ sse: String(m.data) }));
  };

  // --- files: picked or dropped go straight to the server (their bytes never enter the program) -------------
  let workspace = '';
  const isMedia = (f) => /^(image|video)\//.test(f.type) || /\.(png|jpe?g|gif|webp|avif|mp4|m4v|mov|webm)$/i.test(f.name);
  const isImport = (f) => /\.(md|markdown|zip)$/i.test(f.name);
  const send = (f) => {
    if (!workspace) return;
    const base = `/api/v1/workspaces/${encodeURIComponent(workspace)}`;
    const kind = isMedia(f) ? 'upload' : isImport(f) ? 'import' : '';
    if (!kind) return;
    const path = kind === 'upload' ? `${base}/assets?name=${encodeURIComponent(f.name)}` : `${base}/import?name=${encodeURIComponent(f.name)}`;
    fetch(path, { method: kind === 'upload' ? 'PUT' : 'POST', credentials: 'same-origin', body: f,
      headers: { 'content-type': f.type || 'application/octet-stream' } })
      .then(async (r) => answer({ [kind]: f.name, status: r.status, body: await r.text() }),
        (e) => answer({ [kind]: f.name, status: 0, body: JSON.stringify({ error: { message: String(e && e.message || e) } }) }));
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

  const download = (path) => {
    const a = document.createElement('a');
    a.href = path;
    a.download = '';
    document.body.appendChild(a);
    a.click();
    a.remove();
  };

  const prior = H.appCalls || {};
  H.appCalls = {
    said(name) {
      if (name === 'kozo.answers') return answers.length ? JSON.stringify(answers.splice(0)) : '';
      if (name === 'kozo.origin') return location.origin;
      return prior.said ? prior.said(name) : '';
    },
    tell(name, arg) {
      if (name === 'kozo.request') return request(JSON.parse(arg));
      if (name === 'kozo.subscribe') { workspace = arg; return subscribe(arg); }
      if (name === 'kozo.pick') return pick(arg);
      if (name === 'kozo.download') return download(arg);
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
