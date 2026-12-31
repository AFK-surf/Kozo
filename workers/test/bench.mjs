// Kozo under load: the Workers build in local workerd against the native `kozo` binary on
// the same machine (scripts/bench-workers.sh runs it and says how). Reports per target,
// workload and concurrency: throughput, p50/p95/p99/max latency, errors (502 and 503 apart),
// the reactor's linear memory and the processes' RSS. Then: event streams held open under
// load, throughput over time under a constant load (each workerd build), and large uploads
// with an 8 MiB Range read back.
//
//   node test/bench.mjs --native PATH_TO_KOZO [--seconds 10] [--levels 1,16,64,256,1024] [--quick]
//     [--workerd NAME=WORKERS_DIR,...] (another build beside this one) [--native NAME=PATH,...]
//     [--control read:64,...] (the cells those other builds run) [--decay-seconds 60]
//     [--uploads 24,48,90] [--sse 300] [--in-flight N] [--doc-kib N] [--out bench.json]
//   --quick: about five minutes (the values in QUICK below).
import { Worker, isMainThread, parentPort, workerData } from 'node:worker_threads';
import { spawn, execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir, cpus, totalmem } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  Client, createWorkspace, freePort, mp4, newDocument, snapshot, startWorker, syncGuard, uploadAsset,
} from './harness.mjs';

const MiB = 1024 * 1024;

// ---------------------------------------------------------------- load generator thread
if (!isMainThread) {
  const { base, cookie, ws, kind, conc, ms, tag, filler } = workerData;
  const { Agent, setGlobalDispatcher } = await import('undici').catch(() => ({}));
  if (Agent) setGlobalDispatcher(new Agent({ connections: conc, pipelining: 1, keepAliveTimeout: 30_000 }));
  const lat = [];
  const status = {};
  const samples = {};
  let n = 0;
  const end = performance.now() + ms;
  const headers = { authorization: cookie, 'content-type': 'application/json' };
  const one = async (i, j) => {
    const write = kind === 'write' || (kind === 'mixed' && (i * 7 + j) % 5 === 0);
    const t = performance.now();
    let code;
    try {
      let r;
      if (write) {
        const current = await fetch(`${base}${ws}/sync/snapshot`, {
          method: 'POST', headers, body: JSON.stringify({ limit: 1 }),
        });
        if (current.ok) {
          const view = await current.json();
          const body = newDocument(view, `${tag}-${i}-${j}.md`, `# Bench ${i} ${j}\n\nSome words to store.\n${filler}`);
          r = await fetch(`${base}${ws}/doc`, { method: 'PUT', headers, body: JSON.stringify(body) });
        } else {
          r = current;
        }
      } else {
        r = await fetch(`${base}${ws}/doc?path=bench%2Fread.md`, { headers });
      }
      const body = await r.text();
      code = r.status;
      if (code >= 500 && !samples[code]) samples[code] = body.slice(0, 160);
    } catch {
      code = 'net';
    }
    lat.push(performance.now() - t);
    status[code] = (status[code] ?? 0) + 1;
  };
  await Promise.all(Array.from({ length: conc }, async (_, i) => {
    for (let j = 0; performance.now() < end; j++) await one(i, j);
  }));
  parentPort.postMessage({ lat, status, samples });
}

// ---------------------------------------------------------------- main
// --quick: the five-minute version every beamc upgrade runs (each default below, unless given).
const QUICK = { seconds: '1.5', rounds: '2', 'warmup-ms': '0', sse: '100', 'decay-seconds': '60', uploads: '24,48,90',
  control: 'read:64,mixed:64' };

function arg(name, fallback) {
  const i = process.argv.indexOf(`--${name}`);
  if (i < 0 && process.argv.includes('--quick') && name in QUICK) return QUICK[name];
  return i >= 0 ? process.argv[i + 1] : fallback;
}

function pct(sorted, p) {
  if (!sorted.length) return NaN;
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))];
}

function rssKiB(pids) {
  if (!pids.length) return 0;
  try {
    return execFileSync('ps', ['-o', 'rss=', '-p', pids.join(',')]).toString().trim().split(/\s+/).reduce((a, b) => a + Number(b), 0);
  } catch {
    return 0;
  }
}

/** Every process in a process group (the target's server processes). */
function groupPids(pgid) {
  try {
    return execFileSync('ps', ['-A', '-o', 'pid=,pgid=,comm=']).toString().trim().split('\n')
      .map(l => l.trim().split(/\s+/)).filter(([, g, c]) => Number(g) === pgid && /workerd|kozo/.test(c ?? '')).map(([p]) => Number(p));
  } catch {
    return [];
  }
}

async function run(target, kind, conc, ms) {
  const threads = Math.max(1, Math.min(8, Math.ceil(conc / 32)));
  const per = Array.from({ length: threads }, (_, i) => Math.floor(conc / threads) + (i < conc % threads ? 1 : 0)).filter(c => c > 0);
  const t = performance.now();
  const results = await Promise.all(per.map((c, i) => new Promise((resolve, reject) => {
    const w = new Worker(fileURLToPath(import.meta.url), { workerData: { base: target.base, cookie: target.cookie, ws: target.ws, kind, conc: c, ms, tag: `${kind}-${conc}-${i}-${Date.now()}`, filler: filler() } });
    w.once('message', resolve);
    w.once('error', reject);
  })));
  const secs = (performance.now() - t) / 1000;
  const lat = results.flatMap(r => r.lat).sort((a, b) => a - b);
  const status = {};
  for (const r of results) for (const [k, v] of Object.entries(r.status)) status[k] = (status[k] ?? 0) + v;
  const total = lat.length;
  const samples = Object.assign({}, ...results.map(r => r.samples));
  const ok = Object.entries(status).filter(([k]) => /^2/.test(k)).reduce((a, [, v]) => a + v, 0);
  return {
    target: target.name, kind, conc, requests: total, qps: +(total / secs).toFixed(1),
    ok_qps: +(ok / secs).toFixed(1),
    p50: +pct(lat, 50).toFixed(2), p95: +pct(lat, 95).toFixed(2), p99: +pct(lat, 99).toFixed(2), max: +(lat.at(-1) ?? NaN).toFixed(2),
    error_bodies: samples, errors: total - ok, e502: status['502'] ?? 0, e503: status['503'] ?? 0, other: Object.fromEntries(Object.entries(status).filter(([k]) => !/^2|^502$|^503$/.test(k))),
    memory_mib: target.memory ? +((await target.memory()) / MiB).toFixed(1) : null,
    rss_mib: +(rssKiB(target.pids()) / 1024).toFixed(1),
  };
}

/** --doc-kib N: the documents read and written are about N KiB of paragraphs (default ~2). */
function filler() {
  const kib = Number(arg('doc-kib', '0'));
  return kib ? 'Some words of a paragraph, written for the benchmark. '.repeat(8).concat('\n\n').repeat(Math.ceil(kib * 1024 / 450)) : '';
}

async function signIn(base) {
  const c = new Client(base);
  await c.json('POST', '/auth/password', { password: 'bench password' });
  const ws = await createWorkspace(c, 'Bench');
  const folder = randomUUID();
  await c.json('POST', `${ws}/folders`, {
    path: 'bench', sync: syncGuard(await snapshot(c, ws), { object_id: folder, parent_id: null }),
  });
  await c.json('PUT', `${ws}/doc`, newDocument(await snapshot(c, ws), 'bench/read.md',
    '# Read me\n\n' + 'A paragraph of text. '.repeat(100) + '\n' + filler(), folder));
  // A personal access token, not the web session: its access cookie lasts 15 minutes, the
  // benchmark longer. (`cookie` carries the Authorization header's value.)
  const secret = (await c.json('POST', '/api/v1/sync/tokens', { name: 'bench', scopes: ['read', 'write'], operation_id: randomUUID() })).secret;
  return { client: c, ws, cookie: `Bearer ${secret}` };
}

async function startNative(kozo) {
  const port = await freePort();
  const dir = mkdtempSync(join(tmpdir(), 'kozo-native-'));
  const child = spawn(resolve(kozo), ['serve'], { cwd: dir, detached: true, stdio: 'ignore',
    env: { ...process.env, KOZO_PORT: String(port), KOZO_STORAGE: `local://${dir}/storage`, KOZO_PASSWORD: 'bench password', KOZO_PUBLIC_URL: `http://localhost:${port}` } });
  const base = `http://127.0.0.1:${port}`;
  for (let i = 0; i < 200; i++) {
    try { if ((await fetch(`${base}/healthz`)).ok) break; } catch {}
    await new Promise(r => setTimeout(r, 50));
  }
  return {
    base,
    pids: () => [child.pid],
    async stop() {
      const closed = new Promise(resolve => child.once('close', resolve));
      if (child.exitCode === null && child.signalCode === null && child.kill('SIGTERM')) await closed;
      rmSync(dir, { recursive: true, force: true });
    },
  };
}

/** Event streams held open while a mixed load writes: how many events reach them. */
async function sseUnderLoad(target, streams, ms) {
  const controllers = [];
  let events = 0, opened = 0, failed = 0;
  await Promise.all(Array.from({ length: streams }, async () => {
    const ac = new AbortController();
    controllers.push(ac);
    try {
      const r = await fetch(`${target.base}${target.ws}/events`, { headers: { authorization: target.cookie }, signal: ac.signal });
      if (r.status !== 200) { failed++; return; }
      opened++;
      (async () => {
        const reader = r.body.getReader();
        const dec = new TextDecoder();
        try {
          for (;;) {
            const { value, done } = await reader.read();
            if (done) break;
            events += (dec.decode(value).match(/event: doc\.changed/g) ?? []).length;
          }
        } catch {}
      })();
    } catch { failed++; }
  }));
  const load = await run(target, 'mixed', 64, ms);
  await new Promise(r => setTimeout(r, 1000));
  const writes = Math.round(load.requests / 5);
  for (const ac of controllers) ac.abort();
  return { target: target.name, streams, opened, failed, load, events_delivered: events, writes_approx: writes,
    delivered_per_stream_per_write: +(events / Math.max(1, opened) / Math.max(1, writes)).toFixed(3) };
}

async function main() {
  const native = arg('native');
  const ms = Number(arg('seconds', '10')) * 1000;
  const levels = arg('levels', '1,16,64,256,1024').split(',').map(Number);
  const kinds = arg('kinds', 'read,write,mixed').split(',');
  const out = arg('out', 'bench.json');
  const report = { started: new Date().toISOString(), machine: { cpus: cpus().length, model: cpus()[0]?.model, mem_gib: +(totalmem() / 2 ** 30).toFixed(1), load: execFileSync('uptime').toString().trim() },
    seconds_per_run: ms / 1000, runs: [], sse: [] };

  const targets = [];
  process.on('uncaughtException', async e => { console.error(e); for (const t of targets) await t.stop(); process.exit(1); });
  // --workerd NAME=DIR,... other builds' workers/ directories beside this one (`workerd`);
  // --native PATH or NAME=PATH,...
  const named = (list, plain) => (list ?? '').split(',').filter(Boolean).map(x => x.includes('=') ? x.split('=') : [plain, x]);
  for (const [name, dir] of [['workerd', undefined], ...named(arg('workerd'), 'workerd')]) {
    const w = await startWorker({ dir, vars: { KOZO_PASSWORD: 'bench password', KOZO_PUBLIC_URL: 'http://localhost',
      ...(arg('in-flight') ? { KOZO_MAX_IN_FLIGHT: arg('in-flight') } : {}) } });
    const wpg = w.pgid;
    const ws1 = await signIn(w.base);
    targets.push({ name, workerd: true, control: dir !== undefined, base: w.base, ws: ws1.ws, cookie: ws1.cookie, pids: () => groupPids(wpg),
      memory: async () => (await (await fetch(`${w.base}/__test/memory`)).json()).bytes, stop: () => w.stop(),
      // A fresh object and VM (as after an eviction): the next phase's memory starts from scratch.
      reset: async () => { await fetch(`${w.base}/__test/reset`, { method: 'POST' }).catch(() => undefined); await fetch(`${w.base}/healthz`); } });
  }
  for (const [name, path] of named(native, 'native')) {
    const n = await startNative(path);
    const ws2 = await signIn(n.base);
    targets.push({ name, base: n.base, ws: ws2.ws, cookie: ws2.cookie, pids: n.pids, stop: n.stop });
  }
  try {
    // The machine is shared: the targets take turns, round after round, and each cell
    // reports the median of its rounds and their range.
    const rounds = Number(arg('rounds', '3'));
    const warmup = Number(arg('warmup-ms', '1000'));
    // --control KIND:CONC,...: the only cells the other workerd builds (--workerd) run.
    const control = new Set((arg('control') ?? '').split(',').filter(Boolean));
    const runs = (kind, conc) => targets.filter(t => !t.control || !control.size || control.has(`${kind}:${conc}`));
    for (const kind of kinds) for (const conc of levels) {
      const these = runs(kind, conc);
      const per = Object.fromEntries(these.map(t => [t.name, []]));
      for (let round = 0; round < rounds; round++) {
        for (const t of round % 2 ? [...these].reverse() : these) {
          if (warmup) await run(t, kind, Math.min(conc, 16), warmup); // warm-up
          const r = await run(t, kind, conc, ms);
          per[t.name].push(r);
          console.log(JSON.stringify({ round: round + 1, ...r }));
        }
      }
      for (const [name, rs] of Object.entries(per)) {
        const cell = { target: name, kind, conc, rounds: rs.length, load: execFileSync('uptime').toString().trim().replace(/.*load averages?: /, '') };
        for (const k of ['qps', 'ok_qps', 'p50', 'p95', 'p99', 'max']) {
          const v = rs.map(r => r[k]).sort((a, b) => a - b);
          cell[k] = v[Math.floor(v.length / 2)];
          cell[`${k}_range`] = [v[0], v.at(-1)];
        }
        for (const k of ['requests', 'errors', 'e502', 'e503']) cell[k] = rs.reduce((a, r) => a + r[k], 0);
        cell.memory_mib = Math.max(...rs.map(r => r.memory_mib ?? 0)) || null;
        cell.rss_mib = Math.max(...rs.map(r => r.rss_mib));
        report.runs.push(cell);
      }
    }
    const sse = Number(arg('sse', '300'));
    for (const t of targets.filter(t => !t.control)) { const r = await sseUnderLoad(t, sse, ms); report.sse.push(r); console.log(JSON.stringify(r)); }
    // Throughput over time under a constant load (64 readers), per 2 s, on each workerd build.
    const decaySeconds = Number(arg('decay-seconds', '0'));
    report.decay = [];
    for (const t of decaySeconds ? targets.filter(t => t.workerd) : []) {
      await t.reset();
      const buckets = [];
      for (let s = 0; s < decaySeconds; s += 2) {
        const r = await run(t, 'read', 64, 2000);
        buckets.push([s, r.ok_qps, r.p50, r.errors]);
      }
      report.decay.push({ target: t.name, buckets });
      console.log(JSON.stringify({ decay: t.name, buckets }));
    }
    // One upload of each size, and an 8 MiB Range read of it, on a fresh VM.
    report.uploads = [];
    for (const t of arg('uploads') ? targets.filter(t => t.workerd) : []) {
      await t.reset();
      for (const size of arg('uploads').split(',').map(Number)) {
        const bytes = mp4(size * MiB, size);
        let started = performance.now();
        const asset = await uploadAsset(new Client(t.base), t.ws, bytes, { bearer: t.cookie.slice('Bearer '.length) });
        const upMs = Math.round(performance.now() - started);
        started = performance.now();
        const r = await fetch(`${t.base}${t.ws}/assets/${asset.hash}`, { headers: { authorization: t.cookie, range: `bytes=0-${8 * MiB - 1}` } });
        const got = (await r.arrayBuffer()).byteLength;
        const row = { target: t.name, mib: size, status: 'committed', up_ms: upMs, range_status: r.status, range_ms: Math.round(performance.now() - started),
          range_ok: got === 8 * MiB, memory_mib: +((await t.memory()) / MiB).toFixed(1) };
        report.uploads.push(row);
        console.log(JSON.stringify(row));
      }
    }
  } finally {
    for (const t of targets) await t.stop();
  }
  writeFileSync(out, JSON.stringify(report, null, 2));
  console.log(`wrote ${out}`);
}

if (isMainThread) await main();
