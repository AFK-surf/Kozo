//// The process-wide services of a storage, the same for every transport:
//// the native server (`kozo/app`) and the Workers build (`kozo_workers`) differ
//// only in how they reach the network (`fetch`) and whether they have
//// Redis (the index and the relay of live events).

import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{type Services, Services}
import kozo/auth/github
import kozo/auth/password
import kozo/auth/provider
import kozo/auth/signing
import kozo/config.{type Config}
import kozo/doc/service
import kozo/events/hubs
import kozo/events/relay.{type Relay}
import kozo/index/index
import kozo/maintenance/backup
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/sync/head

pub const access_ttl_ms = 900_000

pub const refresh_ttl_ms = 2_592_000_000

/// What the optional Redis (`KOZO_REDIS_URL`) gives: the index, and the
/// relay of live events between instances over the same client.
pub type Redis {
  Redis(index: index.Index, relay: Relay)
}

/// The services of a storage: loads (or, the first time, creates) the
/// signing key in it, and the password file when password sign-in needs it.
/// `start_redis` starts the optional Redis (native only); `say`
/// reports the generated password's whereabouts (stderr natively).
pub fn build(
  storage: Storage,
  cfg: Config,
  fetch: github.Fetch,
  start_redis: fn(control.Control) -> Result(Option(Redis), String),
  say: fn(String) -> Nil,
) -> Result(Services, String) {
  use _ <- result.try(backup.ensure_ready(storage))
  use _ <- result.try(
    head.verify_publication(storage) |> result.map_error(string.inspect),
  )
  service.set_max_doc_bytes(cfg.max_doc_bytes)
  let c = control.new(storage)
  use keys <- result.try(
    signing.load_or_create(c)
    |> result.map_error(fn(e) {
      "cannot load the signing key: " <> string.inspect(e)
    }),
  )
  let providers = providers(cfg, fetch)
  use password <- result.try(
    password.enable(cfg.password, providers != [], storage, fn() {
      say(
        "kozo: no sign-in provider configured; generated a password in "
        <> cfg.storage
        <> "/"
        <> password.path,
      )
    })
    |> result.map_error(fn(e) {
      "cannot load " <> password.path <> ": " <> string.inspect(e)
    }),
  )
  use redis <- result.try(start_redis(c))
  use events <- result.map(
    hubs.start(option.map(redis, fn(r) { r.relay }))
    |> result.map_error(fn(e) { "cannot start events: " <> string.inspect(e) }),
  )
  let index = case redis {
    Some(r) -> Some(r.index)
    None -> None
  }
  Services(
    storage:,
    control: c,
    keys:,
    providers:,
    password:,
    access_ttl_ms:,
    refresh_ttl_ms:,
    public_url: cfg.public_url,
    events: events.data,
    index:,
    max_op_body_bytes: cfg.max_op_body_bytes,
    max_asset_bytes: cfg.max_asset_bytes,
  )
}

/// The sign-in providers a configuration enables: GitHub once it has a
/// client id.
pub fn providers(
  cfg: Config,
  fetch: github.Fetch,
) -> List(provider.AuthProvider) {
  case cfg.github_client_id {
    "" -> []
    client_id -> {
      let d =
        github.defaults(
          client_id,
          cfg.github_client_secret,
          cfg.public_url,
          fetch,
        )
      [
        github.provider(
          github.Config(
            ..d,
            authorize_url: option.unwrap(
              cfg.github_authorize_url,
              d.authorize_url,
            ),
            token_url: option.unwrap(cfg.github_token_url, d.token_url),
            api_url: option.unwrap(cfg.github_api_url, d.api_url),
            allowed_users: github.parse_allowed_users(cfg.github_allowed_users),
          ),
        ),
      ]
    }
  }
}
