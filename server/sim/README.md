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
```

Node.js 24. A run takes 10 to 60 s and up to 0.6 GB.

## What a run does

For 5 minutes of virtual time, 1 to 6 users at once create, write, edit, rename, move, delete and restore documents and
folders, upload images, import, share, invite each other, make and revoke tokens, sign in and out, and follow the live
events, all in the same few workspaces. Meanwhile replicas are killed or start with a clock that is wrong, the network is
cut, Redis closes its connections, loses its data or is away, GitHub breaks, and S3 answers 503, stores an object without
saying so, stalls, closes the connection, or is away for some seconds. The seed picks how many of each there are. The
faults stop before the users do. A run fails when

- a line that somebody wrote is in no document of its workspace any more, or a write that was refused is there;
- a read gave a text that the document did not have at that time, or a 404 or 409 for something that was not so;
- a revoked token, share or invite, or a session that was signed out, still worked, or a valid one was refused;
- two of several writes over the same `base_rev`, or two uses of one invite, succeeded at one replica;
- a share does not follow the document that moved, or shows another one;
- the listings, the index in Redis and the storage do not agree at the end;
- Kozo answered 500 at any time, or 503 or nothing when nothing had been broken for a while;
- a replica exited or logged a crash.

In half of the seeds each workspace has one replica of its own. In the others any replica takes any request; there Kozo
has no lock, so of two that change one file at the same time the last one wins (DESIGN.md D7), and the checks allow a
line to go only when another replica wrote or moved that line at the time, and a revoked share to come back only when
another replica changed the shares of the workspace meanwhile.

The workflow also runs its first seed twice, and fails when the two runs differ. To repeat a seed of the workflow, use
the module in the artifacts of its run: it decides how a seed goes. `LOG=2` prints events as they happen, `SHOW=N` the
last N characters of the replicas' output, `FAULTS=store,crash` only those faults, `STOP=MS` ends early.

## How it works

- `link.sh` links Kozo and OTP. `erl/` replaces what WebAssembly has not: there are no system certificates.
- `sim_net.mjs` is the network and the clock. `world.mjs` has the replicas, S3 and the HTTP client, `redis.mjs` Redis and
  GitHub's sign-in.
- `truth.mjs` keeps every version of every document that S3 ever held. `cluster.mjs` has the users, the faults and the
  checks.

It does not cover the `local://` and `ssh://` storages, full-text search, the Workers form, the web UI, TLS, or what
depends on several threads.
