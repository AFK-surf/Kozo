// The Worker of the tests (wrangler.toml [env.test]; scripts/smoke-workers.sh and
// scripts/bench-workers.sh): Kozo's own Worker and Durable Object, plus what a test needs to
// see from outside. Never deployed.
//
//   x-kozo-test-continent: EU      route as if request.cf.continent were EU
//   GET  /__test/memory            the reactor's linear memory now (bytes; it never shrinks,
//                                  so it is the peak), the object's name, and `constructed`:
//                                  the objects this isolate has made (one more: the last was
//                                  evicted or reset)
//   POST /__test/reset             ctx.abort(): the object and its VM are gone, as after an
//                                  eviction or a crash; the next request starts both afresh
//   POST /__test/dispose           end the VM only (the object stays): the next request
//                                  starts a new VM in it
//   PUT  /__test/r2put?key=K       put the body into the bucket as object K
//   GET  /__test/r2get?key=K       read the precise stored bytes of object K
//   POST /__test/upgrade?prefix=K  pause this object's third migration slot write
//   GET  /__test/upgrade           check that its second migration slot reached R2
//   GET  /__test/pending-writes    document PUTs still awaiting response headers
//   POST /__test/r2slow?ms=N        hold every multipart part back N ms before it goes up (0
//                                  ends it), and answer how far uploads' bytes ran ahead of
//                                  the parts that went up, at most, since the last call

import { CONTINENTS, continentOf } from './continent';
import { forward, KozoReactor, type Env } from './index';
import { FrameReader } from '@beamc/wasm/protocol';

export { KozoReactor };

let memory: WebAssembly.Memory | undefined;
const instantiate = WebAssembly.instantiate.bind(WebAssembly);
// The reactor instantiates its module with WebAssembly.instantiate: keep its memory.
(WebAssembly as { instantiate: unknown }).instantiate = async (...args: unknown[]) => {
  const result = await (instantiate as (...a: unknown[]) => Promise<unknown>)(...args);
  const instance = result instanceof WebAssembly.Instance ? result : (result as { instance: WebAssembly.Instance }).instance;
  const exported = instance.exports.memory;
  if (exported instanceof WebAssembly.Memory) memory = exported;
  return result;
};

let partDelayMs = 0;
let failPart = 0;
const ahead = { now: 0, max: 0, started: 0 };

const bound = (target: any, name: PropertyKey) => {
  const value = target[name];
  return typeof value === 'function' ? value.bind(target) : value;
};

interface UpgradeBarrier {
  prefix?: string;
  checkpoint?: string;
  paused?: boolean;
}

/** Real R2 with two test controls for interrupting and measuring writes. */
function testBucket(bucket: R2Bucket, upgrade: UpgradeBarrier): R2Bucket {
  const upload = (u: R2MultipartUpload) => new Proxy(u, {
    get: (target, name) => name !== 'uploadPart' ? bound(target, name) : async (n: number, value: Uint8Array) => {
      ahead.started++;
      if (n === failPart) {
        failPart = 0;
        throw new Error('test R2 multipart write failure');
      }
      if (partDelayMs > 0) await new Promise(r => setTimeout(r, partDelayMs));
      const part = await target.uploadPart(n, value);
      ahead.now -= value.byteLength;
      return part;
    },
  });
  return new Proxy(bucket, {
    get(target, name) {
      if (name === 'createMultipartUpload') {
        return async (...args: Parameters<R2Bucket['createMultipartUpload']>) => upload(await target.createMultipartUpload(...args));
      }
      if (name === 'put') {
        return async (...args: Parameters<R2Bucket['put']>) => {
          const key = args[0];
          const migrating = upgrade.prefix && key.startsWith(upgrade.prefix);
          if (migrating && key.endsWith('/migration/slots/3')) {
            upgrade.paused = true;
            // The test aborts this Durable Object before the slot reaches R2.
            await new Promise<never>(() => {});
          }
          const written = await target.put(...args);
          if (migrating && written && key.endsWith('/migration/slots/2')) {
            upgrade.checkpoint = key;
          }
          return written;
        };
      }
      return bound(target, name);
    },
  });
}

let constructed = 0;
export class KozoTestReactor extends KozoReactor {
  private readonly upgrade: UpgradeBarrier;
  private pendingWrites = 0;
  constructor(ctx: DurableObjectState, env: Env) {
    const upgrade: UpgradeBarrier = {};
    super(ctx, { ...env, KOZO_BUCKET: testBucket(env.KOZO_BUCKET, upgrade) });
    this.upgrade = upgrade;
    constructed++;
  }

  /** The R2 driver, its upload bytes counted into `ahead` as they arrive. */
  protected override beamOptions() {
    const options = super.beamOptions();
    const uploads = new WeakSet<object>();
    return {
      ...options,
      drivers: options.drivers?.map(driver => !driver.names.includes('kozo:r2/1') ? driver : ({
        ...driver,
        command(port: any, payload: Uint8Array) {
          if (payload[0] === 0x01) {
            const frame = new FrameReader(payload);
            frame.u8();
            frame.u32();
            if (frame.str() === 'upload') uploads.add(port);
          } else if (payload[0] === 0x02 && uploads.has(port)) {
            ahead.now += payload.length - 1;
            ahead.max = Math.max(ahead.max, ahead.now);
          }
          return driver.command(port, payload);
        },
      })),
    };
  }

  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    switch (url.pathname) {
      case '/__test/r2put':
        // An object put straight into the bucket, as another tool would (a file too large
        // for Kozo to open, say).
        await this.env.KOZO_BUCKET.put(url.searchParams.get('key') ?? '', await request.arrayBuffer());
        return new Response(null, { status: 204 });
      case '/__test/r2get': {
        const stored = await this.env.KOZO_BUCKET.get(url.searchParams.get('key') ?? '');
        return stored ? new Response(stored.body) : new Response(null, { status: 404 });
      }
      case '/__test/upgrade': {
        if (request.method === 'POST') {
          this.upgrade.prefix = url.searchParams.get('prefix') ?? undefined;
          return new Response(null, { status: 204 });
        }
        const checkpoint = this.upgrade.checkpoint;
        return Response.json({
          checkpoint,
          durable: checkpoint ? (await this.env.KOZO_BUCKET.head(checkpoint)) !== null : false,
          paused: this.upgrade.paused ?? false,
        });
      }
      case '/__test/pending-writes':
        if (request.method === 'GET') return Response.json({ pending: this.pendingWrites });
        return super.fetch(request);
      case '/__test/r2slow': {
        if (request.method === 'GET') return Response.json({ started: ahead.started });
        const max = ahead.max;
        partDelayMs = Number(url.searchParams.get('ms') ?? '0');
        failPart = Number(url.searchParams.get('fail') ?? '0');
        ahead.now = 0;
        ahead.max = 0;
        ahead.started = 0;
        return Response.json({ ahead: max });
      }
      case '/__test/memory':
        await this.reactor();
        return Response.json({ bytes: memory?.buffer.byteLength ?? 0, object: url.searchParams.get('object'), constructed });
      case '/__test/reset':
        this.ctx.abort('test reset');
        return new Response(null, { status: 204 });
      case '/__test/dispose':
        (await this.reactor()).dispose('test dispose');
        return new Response(null, { status: 204 });
      default: {
        if (request.method !== 'PUT' || !/^\/api\/v1\/workspaces\/[^/]+\/doc$/.test(url.pathname)) {
          return super.fetch(request);
        }
        this.pendingWrites++;
        try {
          return await super.fetch(request);
        } finally {
          this.pendingWrites--;
        }
      }
    }
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const forced = request.headers.get('x-kozo-test-continent');
    const continent = forced && forced in CONTINENTS ? forced : continentOf(request);
    const url = new URL(request.url);
    if (url.pathname.startsWith('/__test/')) url.searchParams.set('object', continent);
    const stub = env.KOZO.get(env.KOZO.idFromName(continent), { locationHint: CONTINENTS[continent] });
    return forward(stub, new Request(url, request));
  },
} satisfies ExportedHandler<Env>;
