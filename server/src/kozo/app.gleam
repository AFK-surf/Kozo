//// Start-up.  The process is stateless: it opens the instance storage
//// (`KOZO_STORAGE`), loads or creates the signing key there, and serves
//// HTTP.  Any number of replicas may share one storage.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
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
import kozo/http/router
import kozo/index/index
import kozo/index/reconcile
import kozo/index/redis
import kozo/storage/instance
import kozo/storage/otp_ssh
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/workspace/access
import logging
import mist
import wisp

pub const access_ttl_ms = 900_000

pub const refresh_ttl_ms = 2_592_000_000

/// The services of a storage: loads (or, the first time, creates) the
/// signing key in it, and the password file when password sign-in needs it.
pub fn services(storage: Storage, cfg: Config) -> Result(Services, String) {
  let c = control.new(storage)
  use keys <- result.try(
    signing.load_or_create(c)
    |> result.map_error(fn(e) {
      "cannot load the signing key: " <> string.inspect(e)
    }),
  )
  let providers = providers(cfg)
  use password <- result.try(
    password.enable(cfg.password, providers != [], storage, fn() {
      io.println_error(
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
  use events <- result.try(
    hubs.start()
    |> result.map_error(fn(e) { "cannot start events: " <> string.inspect(e) }),
  )
  use index <- result.map(start_index(cfg, storage, c))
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
  )
}

/// The optional index in Redis: the client connects in the background, so a
/// Redis that is down never stops the start (or any request); the periodic
/// reconciliation starts with it.
pub fn start_index(
  cfg: Config,
  storage: Storage,
  c: control.Control,
) -> Result(option.Option(index.Index), String) {
  case cfg.redis_url {
    None -> Ok(None)
    Some(url) -> {
      use settings <- result.try(redis.parse_url(url))
      use dialect <- result.try(index.parse_dialect(cfg.redis_fts_dialect))
      use client <- result.map(
        redis.start(settings)
        |> result.map_error(fn(e) { "cannot start the Redis client: " <> e }),
      )
      let idx =
        index.Index(
          client:,
          dialect:,
          reconcile_ms: cfg.redis_reconcile_seconds * 1000,
        )
      reconcile.start_periodic(idx, fn(ws_id) {
        use _ <- result.map(access.read(c, ws_id) |> result.replace_error(Nil))
        service.workspace(
          ws_id,
          context.workspace_storage(storage, ws_id),
          fn(_) { Nil },
          fn(_) { Nil },
        )
      })
      Some(idx)
    }
  }
}

/// The sign-in providers a configuration enables: GitHub once it has a
/// client id.
pub fn providers(cfg: Config) -> List(provider.AuthProvider) {
  case cfg.github_client_id {
    "" -> []
    client_id -> {
      let d =
        github.defaults(client_id, cfg.github_client_secret, cfg.public_url)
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

/// The instance storage of a configuration.
pub fn open_storage(cfg: Config) -> Result(Storage, String) {
  use spec <- result.try(instance.parse(cfg.storage))
  use key <- result.try(ssh_key(cfg))
  instance.open(spec, key, cfg.ssh_host_key_fp, cfg.s3)
}

/// The `SHA256:` host key fingerprint the `ssh://` storage server presents
/// now, without checking it (trust on first use).
pub fn ssh_fingerprint(cfg: Config) -> Result(String, String) {
  use spec <- result.try(instance.parse(cfg.storage))
  use key <- result.try(ssh_key(cfg))
  use ssh <- result.try(instance.ssh_config(spec, key, None))
  otp_ssh.probe(ssh) |> result.map_error(string.inspect)
}

pub fn ssh_key(cfg: Config) -> Result(option.Option(String), String) {
  case cfg.ssh_key, cfg.ssh_key_file {
    Some(text), _ -> Ok(Some(text))
    None, Some(file) ->
      read_file(file)
      |> result.map(Some)
      |> result.replace_error("cannot read KOZO_SSH_KEY_FILE " <> file)
    None, None -> Ok(None)
  }
}

@external(erlang, "kozo_control_ffi", "read_text_file")
fn read_file(path: String) -> Result(String, Nil)

pub fn start(
  cfg: Config,
) -> Result(actor.Started(supervisor.Supervisor), String) {
  wisp.configure_logger()
  use _ <- result.try(
    otp_ssh.start_supervisor() |> result.map_error(string.inspect),
  )
  use storage <- result.try(open_storage(cfg))
  use services <- result.try(services(storage, cfg))
  // Wisp's own signing key is unused: Kozo's tokens use the instance key.
  let secret_key_base =
    crypto.strong_random_bytes(48) |> bit_array.base64_url_encode(False)
  use started <- result.map(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(
      mist.new(router.serve(_, services, secret_key_base))
      |> mist.bind(cfg.bind)
      |> mist.port(cfg.port)
      |> mist.supervised,
    )
    |> supervisor.start
    |> result.map_error(string.inspect),
  )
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
