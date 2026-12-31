# Simulation of the server

Two or three replicas of the native server, compiled to WebAssembly by [beamc](https://github.com/AFK-surf/beamc), run in
one Node.js process with models of S3, Redis and GitHub. A seed picks the schedule of the Erlang processes, the network
delays, the random bytes and the faults. The same seed and the same module repeat a run.
`.github/workflows/simulation.yml` runs new seeds against `main` every night.

```sh
export BEAMC_CACHE_DIR=$HOME/.cache/kozo/beamc-simulation; scripts/fetch-beamc.sh --simulation
export BEAMC=$BEAMC_CACHE_DIR/bin/beamc
cd server
gleam export erlang-shipment
sim/link.sh build/sim/kozo.wasm                         # erlc, escript, wasm-ld
sim/sweep.sh build/sim/kozo.wasm 1 20 4 build/sim/out   # seeds 1 to 20, 4 at once
LOG=1 node sim/cluster.mjs build/sim/kozo.wasm 8        # one seed, with its events
node --test sim/*.test.mjs                              # publication and Redis model checks
```

Requires Node.js 24.

## What a run does

For 5 minutes of virtual time, 1 to 6 users at once create, write, edit, rename, move, delete and restore documents and
folders, upload images, import, share, invite each other, make and revoke tokens, sign in and out, and follow the live
events, all in the same few workspaces. Meanwhile replicas are killed or start with a clock that is wrong, the network is
cut, Redis closes its connections, loses its data or is away, GitHub breaks, and S3 answers 503, stores an object without
saying so, stalls, closes the connection, or is away for some seconds. The seed picks how many of each there are. Random
faults stop before the users do. Each replica verifies the simulated S3 bucket's default conditional publication at
startup. Workspace creation uses its stable creation ID. Changes use IDs, cursors and versions from a pinned snapshot. Retries reuse the original write or batch identity.

A run fails when

- a confirmed line disappears outside a matching trash purge, a refused write publishes bytes, or an accepted operation
  has no matching durable receipt;
- a document read, trash item, folder page, pinned body or public response differs from the eligible published state;
- two writes to the same content version, or two actors competing for a single invitation, both succeed;
- a public link stops following the document after a move and reuse of its old path, or serves a different document;
- a revoked token or share, or a signed-out session, still works, or a valid credential is refused;
- the replicas disagree with the published tree, share records, member roster or original asset bytes, or Redis has a
  missing or stale document after reconciliation;
- Kozo answers 500, a replica exits or logs a crash, or a request still fails unexpectedly after faults have settled.

In half of the seeds workspace writes normally use a fixed replica. In the others they are distributed. Both test
conditional publication across replicas. The final check drops the S3 response to a head update, requires an accepted
write with a durable receipt, and checks that listeners wake and can pull the same publication. It verifies share
continuity and revocation across replicas.

The workflow also runs its first seed twice, and fails when the two runs differ. To repeat a seed of the workflow, use
the module in the artifacts of its run: it decides how a seed goes. `LOG=2` prints events as they happen, `SHOW=N` the
last N characters of the replicas' output, `FAULTS=store,crash` only those faults, `STOP=MS` ends early.

## How it works

- `link.sh` links Kozo and OTP. `erl/` replaces what WebAssembly has not: there are no system certificates.
- `sim_net.mjs` is the network and the clock. `world.mjs` has the replicas, S3 and the HTTP client, `redis.mjs` Redis and
  GitHub's sign-in.
- `truth.mjs` observes only the head selected by each workspace's active registration. It traverses the committed pages,
  verifies body chunks and receipt links, and keeps the resulting history of paths, shares and trash. `cluster.mjs` applies
  the seeded workloads and compares HTTP replies with that history.

The run starts with an empty S3 bucket. The network and Erlang scheduler are virtual.
