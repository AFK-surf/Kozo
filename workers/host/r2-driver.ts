// `kozo:r2/1`: Kozo's instance storage in an R2 bucket, as a beamc host driver written only
// against @beamc/wasm's public HostDriver interface and frame protocol. The guest side, and
// the frames, are in workers/src/kozo_r2_ffi.erl. One port per exchange.
//
// Bodies stream both ways within credit, at most 64 KiB per frame, so no object ever sits
// whole in the guest's linear memory: a get is pumped from the R2 body as the guest reads,
// a put is a FixedLengthStream fed as the guest writes, and an upload is buffered here, in
// the JavaScript heap, one 8 MiB part at a time.
//
// An upload's key is known only when it is committed (media are stored under the hash of
// their bytes), and R2 has no copy: up to one part it is one put of the target at commit;
// past that it is a multipart upload to `<tmp>/<random>`, completed at commit, then
// streamed into the target and deleted. A guest close before commit aborts it.
//
// No `PortHandle.hold()`: an R2 binding call holds no socket or descriptor, and what may
// still run after a port closes (an abort, the end of a put) is short.

import {
  FrameReader, FrameWriter, HostCredit, OP_CREDIT_TO_HOST,
  dataFrame, failPort, finishPort, frameCost, pumpToGuest, streamFromGuest,
} from '@beamc/wasm/protocol';
import type { HostDriver, PortHandle } from '@beamc/wasm';

const CALL = 0x01;
const DATA = 0x02;
const END = 0x03;
const COMMIT = 0x04;
const REPLY = 0x81;
const HOST_DATA = 0x82;
const HOST_END = 0x83;

/** R2 parts must be equal except the last and at least 5 MiB. */
export const PART_BYTES = 8 * 1024 * 1024;
/** What the guest may send of an upload ahead of what this side took. */
const WINDOW = 256 * 1024;

export interface R2Env {
  KOZO_BUCKET: R2Bucket;
}

interface Put {
  kind: 'put';
  push(chunk: Uint8Array): void;
  end(): void;
}

interface Upload {
  kind: 'upload';
  tmp: string;
  parts: Uint8Array[];
  buffered: number;
  multipart: R2MultipartUpload | undefined;
  uploaded: R2UploadedPart[];
  /** Uploads run one after another; commit waits for the last. */
  chain: Promise<void>;
  committing: boolean;
  failed: boolean;
}

interface Call {
  kind: 'call';
  credit: HostCredit;
}

type State = Put | Upload | Call | { kind: 'new' };

class NotFound extends Error {}
class PreconditionFailed extends Error {}

function reasonOf(error: unknown): [string, string] {
  if (error instanceof NotFound) return ['not_found', error.message];
  if (error instanceof PreconditionFailed) return ['precondition_failed', error.message];
  return ['io', error instanceof Error ? error.message : String(error)];
}

function kvOf(frame: FrameReader): Map<string, string> {
  return new Map(frame.kv());
}

function reply(port: PortHandle<any>, meta: [string, string][] = []): void {
  finishPort(port, new FrameWriter().u8(REPLY).kv(meta).finish());
}

function fail(port: PortHandle<any>, error: unknown): void {
  if (!port.isOpen) return;
  const [reason, message] = reasonOf(error);
  failPort(port, reason, message);
}

function concat(parts: Uint8Array[], size: number): Uint8Array {
  const out = new Uint8Array(size);
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

function randomName(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
}

const singleChunk = (bytes: Uint8Array) =>
  new ReadableStream<Uint8Array>({
    start(controller) {
      if (bytes.length > 0) controller.enqueue(bytes);
      controller.close();
    },
  });

/** Stream an R2 body into a put of exactly `size` bytes. */
function fixed(body: ReadableStream<Uint8Array>, size: number): ReadableStream<Uint8Array> {
  const { readable, writable } = new FixedLengthStream(size);
  body.pipeTo(writable).catch(() => undefined);
  return readable;
}

export function r2Driver(): HostDriver<any> {
  const bucketOf = (env: any) => (env as R2Env).KOZO_BUCKET;
  const states = new WeakMap<PortHandle<any>, State>();

  async function pump(port: PortHandle<any>, state: Call, source: ReadableStream<Uint8Array>) {
    const p = pumpToGuest(port, source, chunk => dataFrame(HOST_DATA, chunk), () => Uint8Array.of(HOST_END), state.credit);
    try {
      if ((await p.done) === 'ended') port.exit('normal');
    } catch (error) {
      fail(port, error);
    }
  }

  async function get(port: PortHandle<any>, state: Call, bucket: R2Bucket, args: Map<string, string>) {
    const key = args.get('key') ?? '';
    const offset = Number(args.get('offset') ?? '0');
    const length = Number(args.get('length') ?? '-1');
    const object = length < 0 && offset === 0
      ? await bucket.get(key)
      : await bucket.get(key, { range: length < 0 ? { offset } : { offset, length } });
    if (!object) throw new NotFound(key);
    const body = 'body' in object && object.body
      ? object.body
      : singleChunk(new Uint8Array());
    if (args.has('versioned')) {
      // Metadata and body come from the same GET even as other replicas write.
      const meta = new FrameWriter().u8(REPLY).kv([['etag', object.httpEtag]]).finish();
      if (!port.deliver(meta)) {
        await body.cancel();
        return;
      }
    }
    return pump(port, state, body);
  }

  async function list(port: PortHandle<any>, state: Call, bucket: R2Bucket, args: Map<string, string>) {
    const page = await bucket.list({
      prefix: args.get('prefix') ?? '',
      delimiter: args.get('delimiter'),
      cursor: args.get('cursor') || undefined,
      limit: Number(args.get('limit') ?? '1000'),
    });
    // Entries as frame fields, so a key may hold any character: <<1, Key:str, Size:str,
    // Mtime:str>> an object, <<2, Prefix:str>> a folder, <<3, Cursor:str>> the next page.
    const w = new FrameWriter();
    for (const o of page.objects) w.u8(1).str(o.key).str(String(o.size)).str(String(o.uploaded.getTime()));
    for (const p of page.delimitedPrefixes) w.u8(2).str(p);
    if (page.truncated && page.cursor) w.u8(3).str(page.cursor);
    return pump(port, state, singleChunk(w.finish()));
  }

  async function call(port: PortHandle<any>, state: Call, op: string, args: Map<string, string>) {
    const bucket = bucketOf(port.env);
    switch (op) {
      case 'head': {
        const key = args.get('key') ?? '';
        const head = await bucket.head(key);
        if (!head) throw new NotFound(key);
        return reply(port, [['size', String(head.size)], ['mtime', String(head.uploaded.getTime())]]);
      }
      case 'delete':
        await bucket.delete(args.get('key') ?? '');
        return reply(port);
      case 'get':
        return get(port, state, bucket, args);
      case 'list':
        return list(port, state, bucket, args);
      default:
        throw new Error(`kozo:r2: no op ${op}`);
    }
  }

  function startPut(port: PortHandle<any>, args: Map<string, string>): Put {
    const bucket = bucketOf(port.env);
    const key = args.get('key') ?? '';
    const size = Number(args.get('size') ?? '0');
    const stream = streamFromGuest(port);
    const body = size === 0 ? new Uint8Array() : fixed(stream.readable, size);
    if (size === 0) stream.readable.cancel().catch(() => undefined);
    const condition = args.get('condition');
    const options = condition === undefined
      ? undefined
      : { onlyIf: new Headers([[condition, args.get('version') ?? '']]) };
    bucket.put(key, body, options).then(object => {
      if (object === null) throw new PreconditionFailed(key);
      reply(port);
    }).catch(error => fail(port, error));
    return { kind: 'put', push: stream.push, end: stream.end };
  }

  function startUpload(port: PortHandle<any>, args: Map<string, string>): Upload {
    const tmp = args.get('tmp');
    if (tmp === undefined) throw new TypeError('missing temporary upload prefix');
    const state: Upload = {
      kind: 'upload',
      tmp,
      parts: [],
      buffered: 0,
      multipart: undefined,
      uploaded: [],
      chain: Promise.resolve(),
      committing: false,
      failed: false,
    };
    port.credit.grant(WINDOW);
    return state;
  }

  /** Send the buffer as the next part (starting the multipart upload first). */
  function flushPart(port: PortHandle<any>, state: Upload): void {
    const bucket = bucketOf(port.env);
    const bytes = concat(state.parts, state.buffered);
    state.parts = [];
    state.buffered = 0;
    state.chain = state.chain.then(async () => {
      state.multipart ??= await bucket.createMultipartUpload(`${state.tmp}/${randomName()}`);
      state.uploaded.push(await state.multipart.uploadPart(state.uploaded.length + 1, bytes));
    });
  }

  function uploadData(port: PortHandle<any>, state: Upload, chunk: Uint8Array): void {
    // The frame is the reactor's buffer for this call only: keep a copy.
    const cost = frameCost(chunk.length);
    state.parts.push(chunk.slice());
    state.buffered += chunk.length;
    if (state.buffered >= PART_BYTES) {
      // Exactly one part goes up; what is left over starts the next one.
      const all = concat(state.parts, state.buffered);
      state.parts = [all.subarray(0, PART_BYTES)];
      state.buffered = PART_BYTES;
      const rest = all.subarray(PART_BYTES);
      flushPart(port, state);
      if (rest.length > 0) {
        state.parts = [rest];
        state.buffered = rest.length;
      }
    }
    // Credit returns once every part sent so far is up (at once when none is going up): what
    // sits here is the part going up and at most one window of the next.
    state.chain.then(
      () => port.credit.grant(cost),
      error => failUpload(port, state, error),
    );
  }

  async function commit(port: PortHandle<any>, state: Upload, key: string) {
    const bucket = bucketOf(port.env);
    state.committing = true;
    if (!state.multipart && state.uploaded.length === 0) {
      await state.chain;
      if (!state.multipart) {
        await bucket.put(key, concat(state.parts, state.buffered));
        return reply(port);
      }
    }
    if (state.buffered > 0) flushPart(port, state);
    await state.chain;
    const multipart = state.multipart!;
    const done = await multipart.complete(state.uploaded);
    state.multipart = undefined;
    try {
      const source = await bucket.get(done.key);
      if (!source) throw new Error(`the completed upload ${done.key} is gone`);
      // Stream to stream: the object never sits whole here either.
      await bucket.put(key, fixed(source.body, done.size));
    } catch (error) {
      // The temporary object is a whole object now, no longer an upload to abort.
      await bucket.delete(done.key).catch(() => undefined);
      throw error;
    }
    // The target is in place; a temporary object that cannot be deleted is only an orphan
    // under the upload prefix (as with the S3 storage).
    await bucket.delete(done.key).catch(() => undefined);
    reply(port);
  }

  async function abortMultipart(state: Upload): Promise<void> {
    const multipart = state.multipart;
    if (!multipart) return;
    state.multipart = undefined;
    await multipart.abort();
    console.log(`kozo:r2 aborted upload ${multipart.key}`);
  }

  async function failUpload(port: PortHandle<any>, state: Upload, error: unknown): Promise<void> {
    if (state.failed) return;
    state.failed = true;
    await abortMultipart(state).catch(abortError => {
      console.warn(`kozo:r2 could not abort failed upload: ${String(abortError)}`);
    });
    fail(port, error);
  }

  return {
    names: ['kozo:r2/1'],
    // Put and upload bodies: the reactor charges them to the credit granted here.
    dataOps: [DATA],
    open(port) {
      states.set(port, { kind: 'new' });
    },
    command(port, payload) {
      const state = states.get(port)!;
      const frame = new FrameReader(payload);
      const op = frame.u8();
      if (op === OP_CREDIT_TO_HOST) {
        if (state.kind === 'call') state.credit.add(frame.u32());
        return;
      }
      if (state.kind === 'new') {
        if (op !== CALL) throw new Error(`kozo:r2: expected CALL, got ${op}`);
        const window = frame.u32();
        const name = frame.str();
        const args = kvOf(frame);
        if (name === 'put') {
          states.set(port, startPut(port, args));
        } else if (name === 'upload') {
          states.set(port, startUpload(port, args));
        } else {
          const call_: Call = { kind: 'call', credit: new HostCredit() };
          call_.credit.add(window);
          states.set(port, call_);
          call(port, call_, name, args).catch(error => fail(port, error));
        }
        return;
      }
      if (state.kind === 'put') {
        if (op === DATA) state.push(frame.rest().slice());
        else if (op === END) state.end();
        else throw new Error(`kozo:r2: unexpected frame ${op} in a put`);
        return;
      }
      if (state.kind === 'upload') {
        if (op === DATA) {
          uploadData(port, state, frame.rest());
        } else if (op === COMMIT) {
          commit(port, state, frame.str()).catch(error => failUpload(port, state, error));
        } else {
          throw new Error(`kozo:r2: unexpected frame ${op} in an upload`);
        }
        return;
      }
      throw new Error(`kozo:r2: unexpected frame ${op}`);
    },
    closed(port) {
      const state = states.get(port);
      states.delete(port);
      // Once commit starts it owns cleanup, including errors while sending parts.
      if (state?.kind === 'upload' && !state.committing) {
        const abort = () => abortMultipart(state);
        state.chain.then(abort, abort).catch(() => undefined);
      }
    },
  };
}
