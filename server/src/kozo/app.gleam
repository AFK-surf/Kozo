//// Start-up.  The process is stateless: it opens the instance storage
//// (`KOZO_STORAGE`), loads or creates the signing key there, and serves
//// HTTP.  Any number of replicas may share one storage.

import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import kozo/auth/context.{type Services}
import kozo/auth/httpc_fetch
import kozo/auth/password
import kozo/config.{type Config}
import kozo/events/relay
import kozo/http/mist_adapter
import kozo/index/index
import kozo/index/reconcile
import kozo/index/redis
import kozo/maintenance/temporary
import kozo/services
import kozo/storage/instance
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/workspace_record
import kozo/sync/state
import logging
import mist

/// The services of a storage (`kozo/services`), with OTP `httpc` for the
/// sign-in providers and Redis (index and relay of events) when configured.
pub fn services(storage: Storage, cfg: Config) -> Result(Services, String) {
  services.build(
    storage,
    cfg,
    httpc_fetch.fetch,
    start_redis(cfg, storage, _),
    io.println_error,
  )
}

/// The optional Redis: the index, and the relay of live events between
/// replicas over the same client.  The client connects in the background, so
/// a Redis that is down never stops the start (or any request); the periodic
/// reconciliation starts with it.
pub fn start_redis(
  cfg: Config,
  storage: Storage,
  c: control.Control,
) -> Result(option.Option(services.Redis), String) {
  case cfg.redis_url {
    None -> Ok(None)
    Some(url) -> {
      use settings <- result.try(redis.parse_url(url))
      use client <- result.map(
        redis.start(settings)
        |> result.map_error(fn(e) { "cannot start the Redis client: " <> e }),
      )
      let idx =
        index.Index(client:, reconcile_ms: cfg.redis_reconcile_seconds * 1000)
      reconcile.start_periodic(idx, fn(ws_id) {
        case workspace_record.read(c, ws_id) {
          Ok(Some(workspace_record.Synced(location))) ->
            case state.open_registered(storage, ws_id, location) {
              Ok(view) -> {
                let _ = case state.terminated(view) {
                  True -> index.purge(idx, ws_id)
                  False ->
                    reconcile.advance_sync(idx, view)
                    |> result.replace(Nil)
                    |> result.map_error(string.inspect)
                }
                Nil
              }
              Error(_) -> Nil
            }
          Ok(None) | Ok(Some(workspace_record.Retired)) -> {
            let _ = index.purge(idx, ws_id)
            Nil
          }
          _ -> Nil
        }
      })
      Some(services.Redis(
        index: idx,
        relay: relay.new(client, fn() { redis.start(settings) }),
      ))
    }
  }
}

/// The instance storage of a configuration.
pub fn open_storage(cfg: Config) -> Result(Storage, String) {
  use spec <- result.try(instance.parse(cfg.storage))
  instance.open(spec, cfg.s3)
}

pub fn start(
  cfg: Config,
) -> Result(actor.Started(supervisor.Supervisor), String) {
  logging.configure()
  use storage <- result.try(open_storage(cfg))
  use services <- result.try(services(storage, cfg))
  use started <- result.map(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(
      mist.new(mist_adapter.serve(_, services))
      |> mist.bind(cfg.bind)
      |> mist.port(cfg.port)
      |> mist.supervised,
    )
    |> supervisor.start
    |> result.map_error(string.inspect),
  )
  temporary.start(storage)
  logging.log(
    logging.Info,
    "kozo listening on "
      <> cfg.bind
      <> ":"
      <> int.to_string(cfg.port)
      <> ", storage "
      <> cfg.storage
      <> case
      list.map(services.providers, fn(p) { p.id })
      |> list.append(case services.password {
        Some(_) -> [password.provider_id]
        None -> []
      })
    {
      [] -> " (no sign-in provider configured)"
      ids -> ", sign-in: " <> string.join(ids, ", ")
    },
  )
  started
}
