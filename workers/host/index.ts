// Kozo on Cloudflare Workers. A thin stateless Worker routes every server request to one
// Durable Object per continent; each object runs one beamc reactor (the Gleam server built
// by scripts/build-workers.sh) and serves it through the host's ingress. The web app is
// Workers Static Assets and never reaches the Worker. Nothing is kept in an object: the
// instance storage is the R2 bucket (`kozo:r2/1`), so any object, and a fresh VM after an
// eviction or a crash, serves the same data.

import module from '../build/kozo.wasm';
import { canonicalHost, tcpDriver } from '@beamc/wasm/net';
import { BeamDurableObject, workersTcp, type BeamWorkerOptions } from '@beamc/wasm/workers';
import { CONTINENTS, continentOf } from './continent';
import { r2Driver } from './r2-driver';

export interface Env {
  KOZO: DurableObjectNamespace;
  KOZO_BUCKET: R2Bucket;
  /** Only to point sign-in at a mock (tests): the origins outbound HTTP may reach. */
  KOZO_GITHUB_TOKEN_URL?: string;
  KOZO_GITHUB_API_URL?: string;
  [name: string]: unknown;
}

/** Outbound HTTP is GitHub's sign-in, nothing else (and a mock's origin when configured). */
function outbound(env: Env) {
  const allowed = new Set(['github.com', 'api.github.com']);
  const origins = new Set<string>();
  for (const url of [env.KOZO_GITHUB_TOKEN_URL, env.KOZO_GITHUB_API_URL]) {
    if (typeof url === 'string' && url) origins.add(new URL(url).origin);
  }
  return (req: { kind: string; url?: string }) => {
    if (req.kind !== 'http' || !req.url) return 'eacces' as const;
    const u = new URL(req.url);
    if (u.protocol === 'https:' && allowed.has(u.hostname)) return true as const;
    if (origins.has(u.origin)) return true as const;
    return 'eacces' as const;
  };
}

/**
 * Outbound TCP is the Redis of `KOZO_REDIS_URL` (its host and port), nothing else. The TCP
 * driver asks with `{kind: 'tcp', host, port}` in canonical form (`canonicalHost`): for the
 * host the guest connects to, for a TLS server name (Kozo sends none: it is the host), and
 * for every address the platform reports (workerd reports the name it connected to). The
 * guest passes the host in lower case (`redis.parse_url`); a URL this cannot read allows
 * nothing, and the VM reports it (`KOZO_REDIS_URL: ...`).
 */
export function redisOnly(env: Env) {
  let host: string | undefined;
  let port = 0;
  try {
    if (typeof env.KOZO_REDIS_URL === 'string' && env.KOZO_REDIS_URL) {
      const u = new URL(env.KOZO_REDIS_URL);
      host = canonicalHost(u.hostname.replace(/^\[|\]$/g, ''));
      port = Number(u.port || 6379);
    }
  } catch {
    host = undefined;
  }
  return (req: { kind: string; host?: string; port?: number }) =>
    req.kind === 'tcp' && host !== undefined && req.host === host && req.port === port
      ? (true as const)
      : ('eacces' as const);
}

/** Requests one object runs at once, unless `KOZO_MAX_IN_FLIGHT` says otherwise (measured:
 *  docs/workers-deploy.md "Limits"). */
const DEFAULT_MAX_IN_FLIGHT = 128;

function busy(): Response {
  return Response.json(
    { code: 'busy', message: 'too many requests at once; retry' },
    { status: 503, headers: { 'retry-after': '1' } },
  );
}

function trackBody(response: Response, finished: () => void): Response {
  const reader = response.body!.getReader();
  let released = false;
  const release = () => {
    if (released) return;
    released = true;
    reader.releaseLock();
    finished();
  };
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      try {
        const chunk = await reader.read();
        if (chunk.done) {
          controller.close();
          release();
        } else {
          controller.enqueue(chunk.value);
        }
      } catch (error) {
        controller.error(error);
        release();
      }
    },
    async cancel(reason) {
      try {
        await reader.cancel(reason);
      } finally {
        release();
      }
    },
  }, { highWaterMark: 0 });
  return new Response(body, response);
}

export class KozoReactor extends BeamDurableObject<Env> {
  protected readonly wasm = module;
  #inFlight = 0;
  #events = 0;

  /** Hold a slot until the response body closes or its consumer cancels. */
  override async fetch(request: Request): Promise<Response> {
    const limit = Number(this.env.KOZO_MAX_IN_FLIGHT) || DEFAULT_MAX_IN_FLIGHT;
    if (this.#inFlight >= limit) return busy();
    this.#inFlight++;
    let streaming = false;
    try {
      const response = await super.fetch(request);
      if (!response.body) return response;
      const events = response.headers.get('content-type') === 'text/event-stream';
      // Event streams can live for minutes. Leave at least one slot for RPCs.
      if (events && this.#events >= Math.min(limit - 1, Math.floor(limit / 2))) {
        await response.body.cancel();
        return busy();
      }
      const finished = () => {
        this.#inFlight--;
        if (events) this.#events--;
      };
      const tracked = trackBody(response, finished);
      streaming = true;
      if (events) this.#events++;
      return tracked;
    } finally {
      if (!streaming) this.#inFlight--;
    }
  }

  protected override beamOptions(): BeamWorkerOptions<Env> {
    return {
      drivers: [r2Driver(), tcpDriver(workersTcp(), { policy: redisOnly(this.env) })],
      http: { policy: outbound(this.env) },
    };
  }
}

/**
 * The object's answer, or, when the object fails before it answers (its VM aborts it with a
 * reason, and the next request gets a fresh object and VM): 500 for a runtime defect
 * (`beamc: internal:`, which a retry would only repeat), else 503 `restarted` (`beamc: enomem:`,
 * `beamc: trap:`, anything else). Never retried here: the body may be half read and the
 * operation not idempotent.
 */
export async function forward(stub: DurableObjectStub, request: Request): Promise<Response> {
  try {
    return await stub.fetch(request);
  } catch (error) {
    const reason = String((error as Error)?.message);
    console.warn(`kozo: the object failed before it answered ${request.method} ${new URL(request.url).pathname}: ${reason}`);
    if (reason.startsWith('beamc: internal:')) {
      return Response.json({ code: 'internal', message: 'the server failed while answering' }, { status: 500 });
    }
    return Response.json(
      { code: 'restarted', message: 'the server restarted while answering; retry' },
      { status: 503, headers: { 'retry-after': '1' } },
    );
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const continent = continentOf(request);
    const id = env.KOZO.idFromName(continent);
    return forward(env.KOZO.get(id, { locationHint: CONTINENTS[continent] }), request);
  },
} satisfies ExportedHandler<Env>;
