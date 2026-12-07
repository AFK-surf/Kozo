// Kozo's own files, kept so the page opens with no server in reach (what it shows then is the device's store,
// kozo.js). Only the app: never an answer of the API, a sign-in, a share, or anything of another origin.
//
// With a server in reach the server's files are used, always: a new build is the next load's. They are kept as one set,
// taken together once a page that loaded them says which they are (`{ keep: [url] }`), and swapped in whole, so a page
// opened offline never runs half of one build and half of another.
const SETS = 'kozo-app-';
const CURRENT = 'kozo-current';
const FONTS = 'kozo-fonts-v1';
const PATIENCE_MS = 5000;

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

const scope = new URL('./', self.location.href).pathname;
const ours = (url) => url.origin === self.location.origin && url.pathname.startsWith(scope);
const of = (url) => url.pathname.slice(scope.length);
// What the server answers with words of its own rather than the app's files.
const theirs = (path) => /^(api|auth|s|mcp|healthz)(\/|$)/.test(path);

const current = async () => {
  const r = await (await caches.open(CURRENT)).match('set');
  return r ? caches.open(await r.text()) : null;
};
const kept = async (url) => {
  const set = await current();
  return set ? set.match(url) : undefined;
};
const page = () => kept(new URL('./', self.location.href).href);

// Pages opened from what is kept: the rest of their files come from there too.
const offline = new Set();

const late = (ms) => new Promise((_, failed) => setTimeout(() => failed(new Error('late')), ms));
const opened = async (e) => {
  try {
    const r = await Promise.race([fetch(e.request), late(PATIENCE_MS)]);
    // (a proxy with no server behind it)
    if (![502, 503, 504].includes(r.status)) return r;
    return (await fromKept(e)) || r;
  } catch (err) {
    const r = await fromKept(e);
    if (r) return r;
    throw err;
  }
};
const fromKept = async (e) => {
  const r = await page();
  if (r) offline.add(e.resultingClientId || e.clientId);
  return r;
};
const file = async (e, url) => {
  if (offline.has(e.clientId)) {
    const r = await kept(url.href);
    if (r) return r;
  }
  try {
    return await fetch(e.request);
  } catch (err) {
    const r = await kept(url.href);
    if (r) return r;
    throw err;
  }
};
// A font file never changes under its name.
const font = async (e) => {
  const fonts = await caches.open(FONTS);
  const had = await fonts.match(e.request.url);
  if (had) return had;
  const r = await fetch(e.request);
  if (r.ok && r.status === 200) fonts.put(e.request.url, r.clone()).catch(() => {});
  return r;
};

self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || !ours(url) || theirs(of(url))) return;
  if (e.request.mode === 'navigate') e.respondWith(opened(e));
  else if (/^fonts\/.*\.woff2$/.test(of(url))) e.respondWith(font(e));
  else e.respondWith(file(e, url));
});

const keep = async (files) => {
  const urls = [new URL('./', self.location.href).href];
  for (const f of files) {
    const url = new URL(f, self.location.href);
    if (ours(url) && !theirs(of(url)) && of(url) !== '' && !/\.woff2$/.test(of(url).replace(/^inter\.woff2$/, '')) && !urls.includes(url.href)) urls.push(url.href);
  }
  const got = await Promise.all(urls.map((u) => fetch(u, { cache: 'no-cache', credentials: 'same-origin' })));
  if (!got.every((r) => r.status === 200)) return;
  const name = SETS + Date.now();
  const set = await caches.open(name);
  await Promise.all(got.map((r, i) => set.put(urls[i], r)));
  await (await caches.open(CURRENT)).put('set', new Response(name));
  for (const old of await caches.keys()) if (old.startsWith(SETS) && old !== name) await caches.delete(old);
};
self.addEventListener('message', (e) => {
  if (e.data && Array.isArray(e.data.keep)) e.waitUntil(keep(e.data.keep).catch(() => {}));
});
