// What the Workers smoke test and the benchmark share: a stand-in GitHub, `wrangler dev`
// (real workerd, local R2 and Durable Objects) on the test environment of wrangler.toml, and
// an HTTP client that keeps cookies the way a browser does.
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createServer as netServer } from 'node:net';

export const WORKERS = join(dirname(fileURLToPath(import.meta.url)), '..');

export function freePort() {
  return new Promise((resolve, reject) => {
    const s = netServer();
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
    s.on('error', reject);
  });
}

/** The token endpoint and user API of a GitHub OAuth app: code `good` signs in as lin. */
export async function fakeGitHub() {
  const server = createServer((req, res) => {
    let body = '';
    req.on('data', d => (body += d));
    req.on('end', () => {
      const reply = (status, value) => {
        const data = JSON.stringify(value);
        res.writeHead(status, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(data) });
        res.end(data);
      };
      if (req.method === 'POST' && req.url === '/login/oauth/access_token') {
        return reply(200, body.includes('code=good') ? { access_token: 'gho_e2e', token_type: 'bearer' } : { error: 'bad_verification_code' });
      }
      if (req.headers.authorization !== 'Bearer gho_e2e') return reply(401, { message: 'Bad credentials' });
      if (req.url === '/api/user') return reply(200, { id: 4242, login: 'lin', name: 'Lin', email: 'lin@example.com' });
      if (req.url === '/api/user/emails') return reply(200, [{ email: 'lin@example.com', primary: true, verified: true }]);
      reply(404, {});
    });
  });
  const port = await freePort();
  await new Promise(r => server.listen(port, '127.0.0.1', r));
  // `localhost`, not an IP: no IP-literal URL is ever parsed on Workers.
  return { url: `http://localhost:${port}`, close: () => new Promise(r => server.close(r)) };
}

/** `wrangler dev --env test` on a fresh local state. `lines` collects its output. */
/** `dir`: another build's workers/ directory (scripts/bench-workers.sh compares two). */
export async function startWorker({ vars = {}, quiet = true, dir = WORKERS } = {}) {
  const port = await freePort();
  const state = mkdtempSync(join(tmpdir(), 'kozo-workers-'));
  const args = ['wrangler', 'dev', '--env', 'test', '--local', '--port', String(port), '--ip', '127.0.0.1',
    '--persist-to', join(state, 'state'), '--show-interactive-dev-session=false', '--log-level', 'log'];
  for (const [k, v] of Object.entries(vars)) args.push('--var', `${k}:${v}`);
  const child = spawn('npx', args, { cwd: dir, stdio: ['ignore', 'pipe', 'pipe'], detached: true,
    env: { ...process.env, WRANGLER_SEND_METRICS: 'false', CI: '1' } });
  const lines = [];
  const waiters = [];
  const feed = chunk => {
    for (const line of chunk.toString().split('\n')) {
      if (!line.trim()) continue;
      lines.push(line);
      if (!quiet) console.log('  [worker]', line);
      for (const w of [...waiters]) if (w.re.test(line)) { waiters.splice(waiters.indexOf(w), 1); w.resolve(line); }
    }
  };
  // Never leave wrangler and workerd behind, whatever ends this process.
  process.on('exit', () => { try { process.kill(-child.pid, 'SIGKILL'); } catch {} });
  child.stdout.on('data', feed);
  child.stderr.on('data', feed);
  const base = `http://127.0.0.1:${port}`;
  const deadline = Date.now() + 60_000;
  for (;;) {
    try {
      const r = await fetch(`${base}/healthz`);
      if (r.status === 200) break;
    } catch {}
    if (Date.now() > deadline || child.exitCode !== null) {
      throw new Error(`wrangler dev did not come up:\n${lines.slice(-40).join('\n')}`);
    }
    await new Promise(r => setTimeout(r, 250));
  }
  return {
    base,
    lines,
    /** The process group of wrangler and its workerd. */
    pgid: child.pid,
    /** Resolves with the next output line matching `re` (or one already seen, with `seen`). */
    waitFor(re, ms = 10_000, seen = false) {
      if (seen) { const hit = lines.find(l => re.test(l)); if (hit) return Promise.resolve(hit); }
      return new Promise((resolve, reject) => {
        // Cleared once it matched: a pending timer would keep the process alive until it fires.
        const timer = setTimeout(() => { const i = waiters.indexOf(w); if (i >= 0) { waiters.splice(i, 1); reject(new Error(`no line matching ${re} in ${ms} ms`)); } }, ms);
        const w = { re, resolve: line => { clearTimeout(timer); resolve(line); } };
        waiters.push(w);
      });
    },
    async stop() {
      // The whole process group we started (npx, wrangler, workerd), and nothing else.
      try { process.kill(-child.pid, 'SIGTERM'); } catch {}
      await new Promise(r => setTimeout(r, 300));
      try { process.kill(-child.pid, 'SIGKILL'); } catch {}
      rmSync(state, { recursive: true, force: true });
    },
  };
}

/** A browser-like client: cookies by name (Path ignored: the tests send what they hold). */
export class Client {
  constructor(base) {
    this.base = base;
    this.cookies = new Map();
    this.lastSetCookies = [];
  }

  async request(method, path, { body, headers = {}, bearer, signal, duplex } = {}) {
    const h = { ...headers };
    let payload = body;
    if (body && typeof body === 'object' && !(body instanceof Uint8Array) && !(body instanceof ReadableStream)) {
      payload = JSON.stringify(body);
      h['content-type'] ??= 'application/json';
    }
    if (bearer) h.authorization = `Bearer ${bearer}`;
    else if (this.cookies.size) h.cookie = [...this.cookies].map(([k, v]) => `${k}=${v}`).join('; ');
    const resp = await fetch(this.base + path, { method, headers: h, body: payload, redirect: 'manual', signal,
      ...(payload instanceof ReadableStream ? { duplex: 'half' } : {}) });
    this.lastSetCookies = resp.headers.getSetCookie();
    for (const c of this.lastSetCookies) {
      const [pair] = c.split(';');
      const at = pair.indexOf('=');
      const name = pair.slice(0, at), value = pair.slice(at + 1);
      if (value) this.cookies.set(name, value); else this.cookies.delete(name);
    }
    return resp;
  }

  async json(method, path, body, want = 200, opts = {}) {
    const resp = await this.request(method, path, { body, ...opts });
    const text = await resp.text();
    if (resp.status !== want) throw new Error(`${method} ${path}: HTTP ${resp.status}, want ${want}: ${text.slice(0, 400)}`);
    return text ? JSON.parse(text) : null;
  }
}

/** An MP4 (as the server sniffs it) of `size` bytes, its payload pseudo-random from `seed`. */
export function mp4(size, seed = 1) {
  const out = new Uint8Array(size);
  let x = seed >>> 0 || 1;
  for (let i = 0; i < size; i++) {
    x ^= x << 13; x ^= x >>> 17; x ^= x << 5;
    out[i] = x & 0xff;
  }
  out.set([0, 0, 0, 24, ...Buffer.from('ftypisom'), 0, 0, 2, 0, ...Buffer.from('isomiso2')], 0);
  return out;
}

export async function sha256(bytes) {
  const d = await crypto.subtle.digest('SHA-256', bytes);
  return Buffer.from(d).toString('hex');
}

/** Signs in through the stand-in GitHub and returns the client. */
export async function signInWithGitHub(base) {
  const c = new Client(base);
  const start = await c.request('GET', '/auth/github?return_to=/');
  const location = start.headers.get('location') ?? '';
  const state = new URL(location).searchParams.get('state');
  if (start.status !== 303 || !state) throw new Error(`/auth/github: ${start.status} ${location}`);
  const cb = await c.request('GET', `/auth/github/callback?code=good&state=${encodeURIComponent(state)}`);
  if (cb.status !== 303 || !c.cookies.has('kozo_access')) throw new Error(`callback: ${cb.status} ${await cb.text()}`);
  return { client: c, callbackCookies: c.lastSetCookies };
}
