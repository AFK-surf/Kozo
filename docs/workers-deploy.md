# Kozo on Cloudflare Workers

Kozo has two deployment forms with one business core (`server/src/kozo`: routes, credentials,
operations, storage layout):

| | Native (`kozo`) | Workers |
| --- | --- | --- |
| Build | `scripts/build-server-beamc.sh`: one executable | `scripts/build-workers.sh`: `workers/build/kozo.wasm` |
| Transport | `mist` sockets (`kozo/http/mist_adapter`) | the host's ingress (`beamc:ingress/1`, `kozo_workers/ingress`) |
| Storage | `local://`, `s3://` | `r2://`: an R2 binding through the host driver `kozo:r2/1` |
| Sign-in HTTP | OTP `httpc` | the host's `fetch` (`beamc:http/1`) |
| Web app | embedded in the executable | Workers Static Assets |
| Redis (`KOZO_REDIS_URL`) | optional: index, events between replicas | optional, through the host's TCP (`beamc:tcp/1`): index without periodic reconciliation, events between the continents' objects |
| Events (SSE) | every replica's listeners (others' with Redis) | the object's listeners (every object's with Redis) |

## Shape

```
browser ── Worker (host/index.ts, stateless) ──► Durable Object "NA" | "SA" | "EU" | "AS" | "OC" | "AF"
   │                                               one beamc reactor (the Kozo VM) each
   └── Static Assets (web app, fonts)                    │
                                                         ├─ kozo:r2/1 ──► R2 bucket (KOZO_BUCKET)
                                                         ├─ beamc:http/1 ──► github.com (sign-in)
                                                         └─ beamc:tcp/1 ──► Redis (KOZO_REDIS_URL, optional)
```

- The Worker routes each request by `request.cf.continent` to the Durable Object named after
  it, created near it (`locationHint`: NA `enam`, SA `sam`, EU `weur`, AS `apac`, OC `oc`,
  AF `afr`). Without a continent (or from Antarctica) a request goes to `NA`. There is never
  an object per request or per workspace.
- An object runs one VM for all its requests; each request is a BEAM process. The VM keeps
  nothing that must survive: every entity is read from R2 on each request, as natively.
  Cloudflare may evict an object (and a crash resets it): the next request starts a new VM in
  about the time of one request, with the same data and the same sign-ins.
- Static Assets serve the web app; only `/api/*`, `/auth/*`, `/mcp`, `/s/*` and `/healthz`
  reach the Worker (`run_worker_first`). A path that is no file of the app is the app's page.

## Build

```sh
scripts/build-workers.sh     # needs gleam, OTP 29 and wasm-ld (lld; KOZO_WASM_LD to name it)
cd workers && npm ci         # wrangler, workerd, @beamc/wasm from the beamc release
```

`build-workers.sh` uses the pinned beamc release only. Its reactor has no `kernel`: Kozo's
Gleam modules and their Gleam dependencies, OTP's stdlib (without `zstd`), erts' `zlib`,
beamc's `beamc_wasm_*` and Kozo's own minimal `logger`/`error_logger`
(`workers/erlang/`: stdlib's crash reports call them; they print one line per error report).
`workers/build/report.txt` has the size and the module count.

## Deploy

The steps (bucket, its required lifecycle rule, secrets, `wrangler deploy`) are in
[`workers/release/README.md`](../workers/release/README.md), which ships in each release's
`kozo-workers.tar.gz`: deploy from that package, or from `workers/` after a build. Variables
and secrets reach the VM as `os:getenv` variables, read as natively (`kozo/config`).

## Limits (Workers only)

The VM's linear memory is one block of at most 96 MiB (linked below the isolate's 128 MB,
leaving room for JavaScript), shared by every request of the object. Three things keep it
there, each fixed and simple:

1. **Byte limits at the door.** What one request can hold is bounded by what it may bring
   or open, refused before it is read:

   | Variable | Workers | Native default | Over it |
   | --- | --- | --- | --- |
   | `KOZO_MAX_OP_BODY_BYTES` | 8 MiB | 64 MiB | 413 (a body without a length too, once it passes it) |
   | `KOZO_MAX_DOC_BYTES` | 512 KiB | 16 MiB | oversized documents are rejected before parsing |
   | media upload | 100 MB (Cloudflare's request body limit on Free and Pro) | 2 GiB | Cloudflare answers 413 |

2. **Requests in the VM at once**, counted by the Durable Object before the VM
   (`KozoReactor.fetch`, `KOZO_MAX_IN_FLIGHT`, default 128): one more answers 503 `busy` with
   `retry-after: 1` at once and never reaches the VM. A request counts until its answer's
   head; a body that streams afterwards (a download, an event stream) holds one process in
   the VM, not a place. One object is one thread, so more requests at once add waiting, not
   throughput.
3. **If linear memory still runs out, the VM fails as a whole**: no request gets an error of
   its own (beamc ends the instance; there is no catchable out-of-memory), `BeamDurableObject`
   aborts the object with the reason `beamc: enomem: …`, the Worker answers every request
   waiting on it 503 `restarted` with `retry-after: 1` (`forward` in `workers/host/index.ts`;
   never retried there, since a body may be half read), and the next request starts a fresh
   object and VM (Kozo keeps nothing in it: the same data and sign-ins, in about the time of
   one request). An answer that was already streaming ends short. A trap fails the same way;
   only a runtime defect (`beamc: internal: …`, which a retry would repeat) answers 500.

Measured on workerd at Kozo `2b06fce` (beamc v2026.12.15, before Redis on Workers, so
without `KOZO_REDIS_URL`), documents of 10 KiB: one object is one thread, so throughput
stops growing above 64 in the VM (about 300 ok/s for reads at 64 clients with any
limit of 64 or more); what the limit sets is how many wait inside and how much linear memory
they hold. With 128, 64 clients get no 503, 256 clients a p99 of about 1.1 s and some 503
`busy`, and linear memory peaks at 50–59 MiB; with 256 an ordinary mixed load already peaks
at 91 MiB, too close to the 96 MiB, and with 32 even 64 clients get 503 `busy`. Hence 128.
1,024 clients at once never got a 502 at any limit (the rest are refused 503 at once).
(Under `wrangler dev` some of 1,024 connections also get 500 "Network connection lost" from
its local proxy, before the Worker.) The worst documents, `KOZO_MAX_DOC_BYTES` of short lines
(the parser's worst shape), measured 79 MiB written 32 at once (all 200) and filled linear
memory 64 at once; so, extrapolated from those, 128 such writes at once fill it too, with the outcome of 3.: a known limit of the default, traded
for ordinary loads not being refused. Fresh VM each, linear memory after one request (sizes
over the defaults measured with the limits raised): documents of short lines 128 / 256 /
512 KiB 14 / 24 / 35 MiB, 1 / 2 MiB 68 / 88 MiB, and 4 MiB fills it, with the outcome of 3.
(503 `restarted`, the next request served by a fresh object), never a wrong answer; ordinary
paragraphs 512 KiB / 4 MiB 14 / 45 MiB; ZIP imports of 10 KiB documents, 5 / 10 / 21 MiB
bodies 24 / 47 / 78 MiB, about 3.7 MiB per MiB of body, so an import far above the 8 MiB
default fails the VM the same way once other requests hold memory beside it.

A client that leaves an event stream is noticed at the stream's next write (workerd's
HTTP/1.1 half-close), so its process ends at most one keepalive period (15 s) later.

Clients stage originals in resumable parts. Sealing verifies the original hash and streams
the assembly into R2 within credit: up to one 8 MiB part becomes one `put`, while larger
originals use a temporary multipart upload under `.kozo/.uploads/<random>`. The original
becomes available through the workspace only after a sync commit publishes its reference.
Downloads are read in 256 KiB pieces as the client takes them. An interrupted R2 assembly
can restart from the staged parts. What is left behind under
`.kozo/.uploads/` is cleaned up by the bucket's lifecycle rule (above): a temporary object
whose delete failed after a commit, and a multipart upload whose abort never reached R2
because the object failed (the host tells the driver of every open upload when the VM
traps, but the object is reset before the abort can reach R2: measured, the upload was still
open afterwards).

## One object per continent: what it costs

Each continent's object is a replica of the same storage, as native replicas are, and that
is the default topology here:

- R2 stores one shared workspace history. A replica publishes its successor by conditionally
  creating the next permanent R2 record. Concurrent writers resolve through that history,
  and a retried batch can use its original receipt from either continent. Control records,
  including the signing key, also use conditional publication.
- Each VM reads the instance signing key from R2. An access token works wherever it was issued
  until it expires. The next refresh reads the current session from R2. If an operator
  replaces the signing key, restart every object to load it.
- Without `KOZO_REDIS_URL` event streams wake only on writes through the same object.
  Clients catch up from the shared history on reconnect. Published listings read the
  workspace tree. Full-text search returns 503 without the optional Redis index.

## Upgrading an existing bucket

Drain the previous Workers version across all continents and stop external writers to its
source prefixes before routing traffic to the new version. Keep the same R2 binding.
First authorized access to each old workspace, including a valid public link, triggers its
conversion. Login and workspace listing are available during this process. While a
workspace is converting, its API returns 503 `workspace_upgrading` with `Retry-After`.
The public HTML page refreshes automatically.

Migration checkpoints live in the same R2 bucket. A request after a VM reset or eviction
resumes conversion from the persisted checkpoint. The workspace keeps its ID and existing
valid share URLs. Original source files remain in the bucket and continue to count toward
R2 storage usage. An owner can review retained originals and broken references in the
workspace's migration report. New and personal workspaces start with a published history.

To verify an upgrade on local workerd, build both revisions and install their Workers
dependencies. Run from the newer checkout with the older checkout's absolute Workers path.

```sh
node scripts/e2e-sync-workers.mjs --upgrade /path/to/old-checkout/workers
```

The test writes the fixture with the old Worker over HTTP, stops it, and reuses that
isolated R2 state for the new Worker. It interrupts the first object after an imported
checkpoint has reached R2 and verifies the same publication and original bytes in two
continent objects.

## Redis (`KOZO_REDIS_URL`, optional)

With a Redis reachable over TCP from Workers (`rediss://` for TLS, e.g. Upstash; the TLS
server name is the URL's host), each object runs the index and the relay of live events
(DESIGN.md D15, D18) as a native replica does, through the host's TCP driver
(`tcpDriver(workersTcp())`), whose policy lets the VM reach that host and port alone:

- a change reaches the event streams of every object; an object reads the others' events only
  while it has listeners;
- `doc.search` uses the index. Listing, including recursive listing, reads the published tree;
- **no periodic reconciliation** (`KOZO_REDIS_RECONCILE_SECONDS` is not used): its timer
  would keep the object from being evicted. The index follows Kozo's own writes, and a
  workspace whose updates were lost is rebuilt at its next use. An admin can also rebuild
  the index with `index.rebuild`.

An open TCP connection keeps a Durable Object from being evicted, and billed for duration,
for up to 15 minutes per connection (Cloudflare's TCP sockets and Durable Object lifecycle
documents, as @beamc/wasm's README cites them; on workerd, 25 s idle with a socket open
kept the object, without one it was evicted after 10 s), so
neither connection stays open for nothing, and nothing connects in the background: the
index's closes after 30 s without a command and is made again by the next command, in the
client's own process (a 3 s connect, then `AUTH`/`SELECT`), so searches and recursive listings
that come meanwhile wait behind it and, at worst, time out; writes never wait for it. While
Redis is unreachable a command tries again only once the backoff after the last failure
has passed (up to 5 s), and fails at once before that. The events reader's connection ends
with the object's last listener.

A timer that waits in the VM (`erlang:send_after`, `process.sleep`) keeps the object from
being evicted too, as an open connection does (measured on workerd): nothing here may keep
one for nothing. The Redis client's 1 s watch runs only while it has a connection, and the
periodic reconciliation does not run. So an update to the index that could not be sent while
Redis was away waits in the VM's memory for the next command; if the object is evicted first
it is lost, as with an instance restart natively, and the index catches up at the
workspace's next use only if it had been marked unbuilt, else at `index.rebuild`.
`workers/test/eviction.mjs` (not in CI: a minute per case) checks that an object with a
Redis is evicted after a write, and after its last listener left.

## Release

Each release has `kozo-workers.tar.gz` (`scripts/package-workers.sh`): the reactor, the web
app, the host's TypeScript, `wrangler.toml` without the test environment, `package.json` and
its lock, and the README above. The release job and CI's workers lane deploy it as it ships
in an empty directory with Node alone (`scripts/package-workers.sh --check`).

## Test

```sh
scripts/smoke-workers.sh     # real workerd (wrangler dev --env test), local R2: CI runs it
scripts/bench-workers.sh --quick   # workerd against the native binary, about 5 minutes
```

`wrangler.toml`'s `[env.test]` is the same Worker with `host/test-entry.ts`, which lets a test
pick a continent by header and read the reactor's memory, end the VM or reset the object. It
is never deployed.

Local workerd evicts an idle Durable Object after 10 s (Cloudflare: 70–140 s), unless
something keeps it: an open event stream, an open outbound TCP connection or a pending timer.
It has been observed that after a request of 10 s or more with nothing else connected, the
next request found a fresh object (no error, no abort reason): consistent with that idle
eviction if its 10 s count from the last request's arrival (that starting point was not
verified separately). Keep an event stream open while measuring memory across such requests.
