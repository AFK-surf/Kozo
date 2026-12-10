//// The entry of the Workers build (`beamc --entry kozo_workers:main/0`): one
//// VM per Durable Object, serving the same router, operations and storage
//// layout as the native server, over the host's ingress, with the instance
//// storage in R2 and outbound HTTP through the host's fetch.  The process is
//// stateless as the native one is: nothing here outlives the VM but what is
//// in the bucket.

import gleam/erlang/atom
import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/config.{type Config}
import kozo/events/relay
import kozo/http/router
import kozo/index/index
import kozo/index/redis
import kozo/services
import kozo_workers/fetch
import kozo_workers/ingress
import kozo_workers/r2

pub fn main() -> Nil {
  set_version(build_version())
  let cfg = config.load()
  let started = {
    use r2_cfg <- result.try(r2.parse(cfg.storage))
    let storage = r2.storage(r2_cfg)
    use _ <- result.try(
      storage.test_connection()
      |> result.replace_error("cannot reach " <> cfg.storage),
    )
    services.build(
      storage,
      cfg,
      fetch.fetch,
      fn(_) { start_redis(cfg) },
      ingress.say,
    )
  }
  case started {
    Ok(s) -> {
      ingress.serve(router.handle(_, s))
      ingress.say(
        "kozo listening on the Workers ingress, storage " <> cfg.storage,
      )
      // The guest's main must not return: the VM would end with it.
      process.sleep_forever()
    }
    // Returning ends this VM; the host answers 503 and starts a new one for
    // the next request.
    Error(reason) -> ingress.say("kozo: cannot start: " <> reason)
  }
}

@external(erlang, "kozo_ingress_ffi", "set_version")
fn set_version(version: String) -> Nil

/// Written by scripts/build-workers.sh (`KOZO_VERSION`, else gleam.toml's).
@external(erlang, "kozo_workers_build", "version")
fn build_version() -> String

/// The optional Redis (`KOZO_REDIS_URL`) through the host's TCP driver: the
/// index, and the relay of live events between the continents' objects.  No
/// periodic reconciliation: its timer would keep the object from being
/// evicted.  The index follows Kozo's own writes, and a workspace whose
/// updates were lost is rebuilt at its next use; files changed in the bucket
/// behind Kozo's back need `index.rebuild`.
fn start_redis(cfg: Config) -> Result(Option(services.Redis), String) {
  case cfg.redis_url {
    None -> Ok(None)
    Some(url) -> {
      use settings <- result.try(redis.parse_url(url))
      let transport = atom.create("kozo_redis_wasm")
      let connect = fn() { redis.start_over(settings, transport) }
      use client <- result.map(
        connect()
        |> result.map_error(fn(e) { "cannot start the Redis client: " <> e }),
      )
      Some(services.Redis(
        index: index.Index(client:, reconcile_ms: 0),
        relay: relay.new(client, connect),
      ))
    }
  }
}
