// What stands around Kozo in a run: its replicas, the object store, GitHub, and an HTTP client.
import { createHash } from 'node:crypto';
import { Node, Service } from './sim_net.mjs';

export const EPOCH = 1796804400000;
export const PASSWORD = 'paper and ink';
export const sha = (text) => createHash('sha256').update(text).digest('hex');
export const machine = (ip) => ({ ips: [Buffer.from(ip.split('.').map(Number)).toString('hex')] });

/** A replica of Kozo at `ip`. */
export const replica = (network, module, { ip, clock = 0, env = {} }) => new Node(network, module, {
  ip, clock, seed: network.random(), env: {
    KOZO_BIND: '0.0.0.0', KOZO_PORT: '8080', KOZO_PUBLIC_URL: 'http://10.0.0.1:8080', KOZO_PASSWORD: PASSWORD, KOZO_STORAGE: 's3://store/kozo',
    KOZO_S3_ENDPOINT: 'http://10.0.0.200:9000', KOZO_S3_ACCESS_KEY_ID: 'id', KOZO_S3_SECRET_ACCESS_KEY: 'secret', KOZO_S3_PART_SIZE: '5242880',
    KOZO_GITHUB_CLIENT_ID: 'client', KOZO_GITHUB_CLIENT_SECRET: 'secret', KOZO_GITHUB_AUTHORIZE_URL: 'http://10.0.0.202/login/oauth/authorize',
    KOZO_GITHUB_TOKEN_URL: 'http://10.0.0.202/login/oauth/access_token', KOZO_GITHUB_API_URL: 'http://10.0.0.202/api', ...env } });

/** The body of a request that starts at `at`, and where the next one starts; undefined while it is not all there. */
function requestBody(head, input, at) {
  if (!/^transfer-encoding: *chunked/im.test(head)) {
    const end = at + Number(/^content-length: *(\d+)/im.exec(head)?.[1] ?? 0);
    return input.length < end ? undefined : { body: Buffer.from(input.subarray(at, end)), end };
  }
  for (const parts = []; ;) {
    const line = input.indexOf('\r\n', at);
    if (line < 0) return undefined;
    const size = parseInt(input.toString('latin1', at, line), 16);
    if (input.length < line + 4 + size) return undefined;
    parts.push(input.subarray(line + 2, line + 2 + size));
    at = line + 4 + size;
    if (!size) return { body: Buffer.concat(parts), end: at };
  }
}

/**
 * An HTTP server. `answer({ method, url, head, body, by })`, `by` the client's address, gives `[status, body, headers]`. `trouble()` breaks some requests:
 * '503' before it does anything, 'lost' and 'cut' after it did, and 'slow' answers late. What a request does happens when
 * it arrives, so a client that is gone changes nothing any more.
 */
export function httpServer(world, { ip, port, trouble, answer }) {
  return new Service(world.network, { ip, port, accept: (write, close, by) => {
    let input = Buffer.alloc(0), busy = false, gone = false;
    const next = () => {
      if (busy || gone) return;
      const at = input.indexOf('\r\n\r\n');
      if (at < 0) return;
      const head = input.toString('latin1', 0, at);
      const got = requestBody(head, input, at + 4);
      if (!got) return;
      input = input.subarray(got.end);
      const [, method, url] = /^(\S+) (\S+)/.exec(head);
      const request = { method, url, head, body: got.body, by };
      const how = trouble(request);
      busy = true;
      const [status, data = Buffer.alloc(0), headers = {}] = how === '503' ? [503] : answer(request);
      world.network.after(1 + world.network.below(how === 'slow' ? 40_000 : 30), () => {
        busy = false;
        if (gone) return;
        if (how === 'lost') return close();
        const lines = Object.entries(headers).map(([k, v]) => `${k}: ${v}\r\n`).join('');
        const bytes = Buffer.concat([Buffer.from(`HTTP/1.1 ${status} X\r\nContent-Length: ${data.length}\r\n${lines}\r\n`), method === 'HEAD' ? Buffer.alloc(0) : data]);
        if (how === 'cut' && data.length > 1) { write(bytes.subarray(0, -Math.ceil(data.length / 2))); return close(); }
        write(bytes);
        next();
      });
    };
    return { closed() { gone = true; }, data(chunk) { input = Buffer.concat([input, chunk]); next(); } };
  } });
}

const xml = (text) => String(text).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const http = (ms) => new Date(ms).toUTCString();
const byBytes = (a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b));

/**
 * S3 as Kozo uses it: whole and conditional writes, ranges, `ListObjectsV2`, copies and multipart uploads. Times have whole seconds, as
 * in S3. `world.trouble` breaks some requests.
 */
export function objectStore(world) {
  const { network } = world;
  const objects = new Map(), uploads = new Map(), probes = new Map();
  const put = (key, body, by) => {
    const etag = '"' + sha(body).slice(0, 32) + '"';
    objects.set(key, { body, etag, at: Math.floor((EPOCH + network.now) / 1000) * 1000 });
    world.stored?.(key, by);
    return { ETag: etag };
  };
  const wrong = (status, code) => [status, Buffer.from(`<Error><Code>${code}</Code><Message>${code}</Message></Error>`)];
  const list = (query) => {
    const prefix = query.get('prefix') ?? '', delimiter = query.get('delimiter'), max = Number(query.get('max-keys') ?? 1000);
    const after = query.get('continuation-token') ?? '';
    const contents = [], prefixes = [];
    let next;
    for (const key of [...objects.keys()].filter((k) => k.startsWith(prefix)).sort(byBytes)) {
      const at = delimiter ? key.indexOf(delimiter, prefix.length) : -1;
      const name = at < 0 ? key : key.slice(0, at + 1);
      if (after && byBytes(name, after) <= 0) continue;
      if (at >= 0 && prefixes.at(-1) === name) continue;
      if (contents.length + prefixes.length === max) { next = true; break; }
      (at < 0 ? contents : prefixes).push(name);
    }
    const last = [contents.at(-1) ?? '', prefixes.at(-1) ?? ''].sort(byBytes)[1];
    return [200, Buffer.from(`<?xml version="1.0" encoding="UTF-8"?>\n<ListBucketResult><Name>store</Name><Prefix>${xml(prefix)}</Prefix><KeyCount>${contents.length + prefixes.length}</KeyCount>` +
      `<MaxKeys>${max}</MaxKeys><IsTruncated>${Boolean(next)}</IsTruncated>${next ? `<NextContinuationToken>${xml(last)}</NextContinuationToken>` : ''}` +
      contents.map((k) => `<Contents><Key>${xml(k)}</Key><LastModified>${new Date(objects.get(k).at).toISOString()}</LastModified><ETag>${xml(objects.get(k).etag)}</ETag><Size>${objects.get(k).body.length}</Size></Contents>`).join('') +
      prefixes.map((p) => `<CommonPrefixes><Prefix>${xml(p)}</Prefix></CommonPrefixes>`).join('') + '</ListBucketResult>')];
  };
  const answer = ({ method, url, head, body, by }) => {
    const { pathname, searchParams: query } = new URL(url, 'http://store');
    const key = decodeURIComponent(pathname).replace(/^\/store\/?/, '');
    const have = objects.get(key), upload = query.get('uploadId') && uploads.get(query.get('uploadId'));
    if (!key && method === 'GET' && query.get('list-type') === '2') return list(query);
    if (query.has('uploads') && method === 'POST') {
      const id = `upload-${sha(`${key} ${network.sequence}`).slice(0, 16)}`;
      uploads.set(id, { key, parts: new Map(), at: network.now });
      return [200, Buffer.from(`<InitiateMultipartUploadResult><UploadId>${id}</UploadId></InitiateMultipartUploadResult>`)];
    }
    if (query.has('uploadId')) {
      if (method === 'DELETE') return uploads.delete(query.get('uploadId')) ? [204] : wrong(404, 'NoSuchUpload');
      if (!upload || upload.key !== key) return wrong(404, 'NoSuchUpload');
      if (method === 'PUT') {
        const etag = `"${sha(body).slice(0, 32)}"`;
        upload.parts.set(Number(query.get('partNumber')), { body, etag });
        return [200, undefined, { ETag: etag }];
      }
      const named = [...body.toString().matchAll(/<PartNumber>(\d+)<\/PartNumber><ETag>(.*?)<\/ETag>/g)].map((m) => ({ n: Number(m[1]), etag: m[2].replaceAll('&quot;', '"') }));
      if (!named.length || named.some(({ n, etag }) => upload.parts.get(n)?.etag !== etag)) return wrong(400, 'InvalidPart');
      if (named.slice(0, -1).some(({ n }) => upload.parts.get(n).body.length < 5_242_880)) return wrong(400, 'EntityTooSmall');
      put(key, Buffer.concat(named.map(({ n }) => upload.parts.get(n).body)), by);
      uploads.delete(query.get('uploadId'));
      return [200, Buffer.from('<CompleteMultipartUploadResult></CompleteMultipartUploadResult>')];
    }
    if (method === 'PUT') {
      const ifNoneMatch = /^if-none-match:[ \t]*([^\r\n]+)/im.exec(head)?.[1].trim();
      const ifMatch = /^if-match:[ \t]*([^\r\n]+)/im.exec(head)?.[1].trim();
      if (ifNoneMatch !== undefined && ifNoneMatch !== '*') return wrong(400, 'InvalidRequest');
      if ((ifNoneMatch === '*' && have) || (ifMatch !== undefined && ifMatch !== have?.etag)) return wrong(412, 'PreconditionFailed');
      const from = /^x-amz-copy-source: *\/store\/(\S+)/im.exec(head);
      if (!from) return [200, undefined, put(key, body, by)];
      const source = objects.get(decodeURIComponent(from[1]));
      if (!source) return wrong(404, 'NoSuchKey');
      put(key, source.body, by);
      return [200, Buffer.from('<CopyObjectResult></CopyObjectResult>')];
    }
    if (method === 'DELETE') { objects.delete(key); world.stored?.(key, by); return [204]; }
    if (method !== 'GET' && method !== 'HEAD') { world.problems.push(`the object store does not know ${method} ${url}`); return wrong(501, 'NotImplemented'); }
    if (!have) return wrong(404, 'NoSuchKey');
    if (method === 'GET') world.read?.(key, by);
    const range = /^range: *bytes=(\d+)-(\d+)/im.exec(head), meta = { 'Last-Modified': http(have.at), ETag: have.etag };
    if (!range) return [200, have.body, meta];
    const part = have.body.subarray(Number(range[1]), Number(range[2]) + 1);
    return part.length ? [206, part, { ...meta, 'Content-Range': `bytes ${range[1]}-${Number(range[1]) + part.length - 1}/${have.body.length}` }] : wrong(416, 'InvalidRange');
  };
  const service = httpServer(world, { ip: '10.0.0.200', port: 9000, trouble: (request) => world.trouble?.(request), answer: (request) => {
    const answered = answer(request);
    const pathname = new URL(request.url, 'http://store').pathname;
    if (/^\/store\/kozo\/\.kozo\/\.publication-probes\/[^/]+\/record$/.test(pathname)) {
      const probe = probes.get(pathname) ?? { by: request.by, steps: new Set() };
      if (request.method === 'PUT') {
        const condition = /^if-none-match:/im.test(request.head) ? 'absent' : /^if-match:/im.test(request.head) ? 'matching' : 'unconditional';
        probe.steps.add(`${condition}:${answered[0]}`);
      } else if (request.method === 'GET' && answered[0] === 200) probe.steps.add('read');
      probes.set(pathname, probe);
    }
    const range = /^range: *([^\r\n]+)/im.exec(request.head)?.[1];
    world.trace?.(`s3 ${request.by} ${request.method} ${request.url}: ${answered[0]} ${answered[1]?.length ?? 0} bytes${range ? ` (${range})` : ''}`);
    return answered;
  } });
  return { service, objects, uploads, probes };
}

/** GitHub's sign-in. The code that a browser brings back names the account, and works once. */
export function gitHub(world, { trouble }) {
  const used = new Set();
  const json = (status, value) => [status, Buffer.from(JSON.stringify(value))];
  return httpServer(world, { ip: '10.0.0.202', port: 80, trouble, answer: ({ url, head, body }) => {
    if (url === '/login/oauth/access_token') {
      const code = new URLSearchParams(body.toString()).get('code');
      if (used.has(code)) return json(200, { error: 'bad_verification_code' });
      used.add(code);
      return json(200, { access_token: `gho_${code.split('-')[0]}` });
    }
    const id = Number(/^authorization: *Bearer gho_(\d+)/im.exec(head)?.[1]);
    if (!id) return json(401, {});
    if (url === '/api/user') return json(200, { id, login: `user${id}`, name: `User ${id}`, email: null, avatar_url: '' });
    if (url === '/api/user/emails') return json(200, [{ email: `user${id}@example.com`, primary: true, verified: true }]);
    return json(404, {});
  } });
}

/** Headers and body as they come in: `onHead(status, headers)`, `onBody(bytes)`, `onEnd(complete)`. */
function response({ onHead, onBody, onEnd }) {
  let input = Buffer.alloc(0), left, chunked, ended = false;
  const end = (complete) => { if (!ended) { ended = true; onEnd(complete); } };
  const parse = () => {
    if (left === undefined && !chunked) {
      const at = input.indexOf('\r\n\r\n');
      if (at < 0) return;
      const head = input.toString('latin1', 0, at);
      chunked = /^transfer-encoding: *chunked/im.test(head);
      left = chunked ? undefined : Number(/^content-length: *(\d+)/im.exec(head)?.[1] ?? 0);
      input = input.subarray(at + 4);
      const headers = {};
      for (const [, name, value] of head.matchAll(/^([^:\r\n]+): *(.*?)\r?$/gm)) headers[name.toLowerCase()] = headers[name.toLowerCase()] ? `${headers[name.toLowerCase()]}\n${value}` : value;
      onHead(Number(head.slice(9, 12)), headers);
    }
    while (chunked && !ended) {
      const at = input.indexOf('\r\n');
      if (at < 0) return;
      const size = parseInt(input.toString('latin1', 0, at), 16);
      if (input.length < at + 4 + size) return;
      if (size) onBody(input.subarray(at + 2, at + 2 + size));
      else end(true);
      input = input.subarray(at + 4 + size);
    }
    if (chunked || ended) return;
    const part = input.subarray(0, left);
    input = input.subarray(part.length);
    left -= part.length;
    if (part.length) onBody(part);
    if (!left) end(true);
  };
  return { data(chunk) { input = Buffer.concat([input, chunk]); parse(); }, closed: () => end(false) };
}

export class Client {
  constructor(world, ip) {
    this.world = world;
    this.service = new Service(world.network, { ip });
  }

  open(ip, method, path, headers, body, handlers) {
    let close = () => {};
    this.service.connect(ip, 8080, (write, end) => {
      close = end;
      write(Buffer.concat([Buffer.from(`${method} ${path} HTTP/1.1\r\nHost: ${ip}:8080\r\nContent-Length: ${body.length}\r\n` +
        `${Object.entries(headers).map(([k, v]) => `${k}: ${v}\r\n`).join('')}\r\n`), body]));
      return response(handlers);
    });
    return () => close();
  }

  /** `{ status, headers, body, json }`, or `{ error }` when the connection was refused, broken or too slow: the outcome is not known. */
  fetch(ip, method, path, { headers = {}, body, token, timeout = 60_000 } = {}) {
    const { network } = this.world;
    if (body !== undefined && !Buffer.isBuffer(body)) { body = Buffer.from(JSON.stringify(body)); headers = { 'Content-Type': 'application/json', ...headers }; }
    return new Promise((done) => {
      const parts = [];
      let status, answer, over = false;
      const finish = (result) => { if (!over) { over = true; forget(); close(); done(result); } };
      const close = this.open(ip, method, path, { ...(token && { Authorization: `Bearer ${token}` }), ...headers }, body ?? Buffer.alloc(0), {
        onHead: (code, given) => { status = code; answer = given; },
        onBody: (bytes) => parts.push(Buffer.from(bytes)),
        onEnd: (complete) => {
          if (!complete) return finish({ error: status ? `closed after ${status}` : 'closed' });
          const all = Buffer.concat(parts);
          let json;
          try { json = JSON.parse(all); } catch {}
          return finish({ status, headers: answer, body: all, json });
        } });
      const forget = network.after(timeout, () => finish({ error: 'timeout' }));
    });
  }
}
