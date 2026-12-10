//// The entry of the Workers build (`beamc --entry kozo_workers:main/0`): one
//// VM per Durable Object, serving the same router, operations and storage
//// layout as the native server, over the host's ingress, with the instance
//// storage in R2 and outbound HTTP through the host's fetch.  The process is
//// stateless as the native one is: nothing here outlives the VM but what is
//// in the bucket.

import gleam/erlang/process
import gleam/option.{None}
import gleam/result
import kozo/config
import kozo/http/router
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
    services.build(storage, cfg, fetch.fetch, fn(_) { Ok(None) }, ingress.say)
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
