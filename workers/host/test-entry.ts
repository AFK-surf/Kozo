// The Worker of the tests (wrangler.toml [env.test]; scripts/smoke-workers.sh and
// scripts/bench-workers.sh): Kozo's own Worker and Durable Object, plus what a test needs to
// see from outside. Never deployed.
//
//   x-kozo-test-continent: EU      route as if request.cf.continent were EU
//   GET  /__test/memory            the reactor's linear memory now (bytes; it never shrinks,
//                                  so it is the peak), and the object's name
//   POST /__test/reset             ctx.abort(): the object and its VM are gone, as after an
//                                  eviction or a crash; the next request starts both afresh
//   POST /__test/dispose           end the VM only (the object stays): the next request
//                                  starts a new VM in it
//   PUT  /__test/r2put?key=K       put the body into the bucket as object K

import { CONTINENTS, continentOf } from './continent';
import { forward, KozoReactor, type Env } from './index';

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

export class KozoTestReactor extends KozoReactor {
  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    switch (url.pathname) {
      case '/__test/r2put':
        // An object put straight into the bucket, as another tool would (a file too large
        // for Kozo to open, say).
        await this.env.KOZO_BUCKET.put(url.searchParams.get('key') ?? '', await request.arrayBuffer());
        return new Response(null, { status: 204 });
      case '/__test/memory':
        await this.reactor();
        return Response.json({ bytes: memory?.buffer.byteLength ?? 0, object: url.searchParams.get('object') });
      case '/__test/reset':
        this.ctx.abort('test reset');
        return new Response(null, { status: 204 });
      case '/__test/dispose':
        (await this.reactor()).dispose('test dispose');
        return new Response(null, { status: 204 });
      default:
        return super.fetch(request);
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
