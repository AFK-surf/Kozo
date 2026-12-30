//// Process configuration, read once from the environment.  The server is
//// stateless: everything persistent is in the storage `KOZO_STORAGE` names.

import envoy
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/storage/s3

pub type Config {
  Config(
    /// `KOZO_BIND`, default `127.0.0.1`.
    bind: String,
    /// `KOZO_PORT`, default 8080.
    port: Int,
    /// `KOZO_STORAGE`: `local:///path`, `ssh://user@host[:port]/path` or
    /// `s3://bucket[/prefix]` (see `kozo/storage/instance`).  Default
    /// `local://$HOME/.kozo`.
    storage: String,
    /// `KOZO_SSH_KEY` (the key text) or the file `KOZO_SSH_KEY_FILE`.
    ssh_key: Option(String),
    ssh_key_file: Option(String),
    /// `KOZO_SSH_HOST_KEY_FP`: `SHA256:...` of the storage server.
    ssh_host_key_fp: Option(String),
    /// For `s3://`: `KOZO_S3_ENDPOINT` (else `AWS_ENDPOINT_URL_S3`,
    /// `AWS_ENDPOINT_URL`), `KOZO_S3_REGION` (else `AWS_REGION`,
    /// `AWS_DEFAULT_REGION`), `KOZO_S3_ACCESS_KEY_ID`,
    /// `KOZO_S3_SECRET_ACCESS_KEY`, `KOZO_S3_SESSION_TOKEN` (else their
    /// `AWS_*` names), `KOZO_S3_PATH_STYLE`, `KOZO_S3_PART_SIZE` and
    /// `KOZO_S3_PUBLICATION` (`head` or `append` for verified endpoints).
    s3: s3.Settings,
    /// `KOZO_PUBLIC_URL`, default `http://<bind>:<port>`: where browsers
    /// reach this server (the OAuth redirect URI is derived from it).
    public_url: String,
    /// `KOZO_GITHUB_CLIENT_ID` / `KOZO_GITHUB_CLIENT_SECRET` of the GitHub
    /// OAuth app; sign-in is off without them.
    github_client_id: String,
    github_client_secret: String,
    /// `KOZO_GITHUB_ALLOWED_USERS`: comma-separated GitHub logins (optional
    /// `@`, case-insensitive) or `id:<numeric_id>` entries.  Unset or empty
    /// allows any GitHub account; any non-empty value enforces an allowlist
    /// (fail-closed if no entry is valid).
    github_allowed_users: Option(String),
    /// `KOZO_GITHUB_AUTHORIZE_URL`, `KOZO_GITHUB_TOKEN_URL`,
    /// `KOZO_GITHUB_API_URL`: only to point at a mock (tests, offline).
    github_authorize_url: Option(String),
    github_token_url: Option(String),
    github_api_url: Option(String),
    /// `KOZO_PASSWORD`: the instance password, used as it is.  Without it,
    /// password sign-in is on only when no other provider is configured,
    /// with the password in `.kozo/password` of the storage.
    password: Option(String),
    /// `KOZO_REDIS_URL` (`redis://` or `rediss://`): the optional derived
    /// index (folder listings, full-text search) in Redis; the storage stays
    /// the only source of truth.  Without it `doc.search` answers 503.
    redis_url: Option(String),
    /// `KOZO_REDIS_RECONCILE_SECONDS`, default 3600: how often every indexed
    /// workspace is reconciled with the storage; 0 turns that off.
    redis_reconcile_seconds: Int,
    /// `KOZO_MAX_OP_BODY_BYTES`, default 64 MiB: the largest request body an
    /// operation reads (a 16 MiB document, an archive imported as base64).
    /// The Workers build sets 8 MiB (workers/wrangler.toml).
    max_op_body_bytes: Int,
    /// `KOZO_MAX_DOC_BYTES`, default 16 MiB: the largest document opened or
    /// written (a larger file is listed, never parsed). The Workers build sets
    /// 512 KiB: its requests share one bounded memory (docs/workers-deploy.md).
    max_doc_bytes: Int,
    /// `KOZO_MAX_ASSET_BYTES`, default 2 GiB: the largest image or video
    /// uploaded. The Workers build sets 100 MB, Cloudflare's request body
    /// limit on the Free and Pro plans.
    max_asset_bytes: Int,
  )
}

pub const default_max_op_body_bytes = 67_108_864

pub fn load() -> Config {
  let bind = env("KOZO_BIND", "127.0.0.1")
  let port =
    envoy.get("KOZO_PORT") |> result.try(int.parse) |> result.unwrap(8080)
  Config(
    bind:,
    port:,
    storage: env("KOZO_STORAGE", "local://" <> env("HOME", ".") <> "/.kozo"),
    ssh_key: optional("KOZO_SSH_KEY"),
    ssh_key_file: optional("KOZO_SSH_KEY_FILE"),
    ssh_host_key_fp: optional("KOZO_SSH_HOST_KEY_FP"),
    s3: s3.Settings(
      endpoint: first_of([
        "KOZO_S3_ENDPOINT", "AWS_ENDPOINT_URL_S3", "AWS_ENDPOINT_URL",
      ]),
      region: first_of(["KOZO_S3_REGION", "AWS_REGION", "AWS_DEFAULT_REGION"]),
      access_key_id: first_of(["KOZO_S3_ACCESS_KEY_ID", "AWS_ACCESS_KEY_ID"]),
      secret_access_key: first_of([
        "KOZO_S3_SECRET_ACCESS_KEY", "AWS_SECRET_ACCESS_KEY",
      ]),
      session_token: first_of(["KOZO_S3_SESSION_TOKEN", "AWS_SESSION_TOKEN"]),
      path_style: optional("KOZO_S3_PATH_STYLE"),
      part_size: optional("KOZO_S3_PART_SIZE"),
      publication: optional("KOZO_S3_PUBLICATION"),
    ),
    public_url: env(
      "KOZO_PUBLIC_URL",
      "http://" <> bind <> ":" <> int.to_string(port),
    )
      |> trim_trailing_slash,
    github_client_id: env("KOZO_GITHUB_CLIENT_ID", ""),
    github_client_secret: env("KOZO_GITHUB_CLIENT_SECRET", ""),
    github_allowed_users: optional("KOZO_GITHUB_ALLOWED_USERS"),
    github_authorize_url: optional("KOZO_GITHUB_AUTHORIZE_URL"),
    github_token_url: optional("KOZO_GITHUB_TOKEN_URL"),
    github_api_url: optional("KOZO_GITHUB_API_URL"),
    password: optional("KOZO_PASSWORD"),
    redis_url: optional("KOZO_REDIS_URL"),
    redis_reconcile_seconds: envoy.get("KOZO_REDIS_RECONCILE_SECONDS")
      |> result.try(int.parse)
      |> result.unwrap(3600)
      |> int.max(0),
    max_op_body_bytes: envoy.get("KOZO_MAX_OP_BODY_BYTES")
      |> result.try(int.parse)
      |> result.unwrap(default_max_op_body_bytes)
      |> int.max(1),
    max_doc_bytes: envoy.get("KOZO_MAX_DOC_BYTES")
      |> result.try(int.parse)
      |> result.unwrap(16_777_216)
      |> int.max(1),
    max_asset_bytes: envoy.get("KOZO_MAX_ASSET_BYTES")
      |> result.try(int.parse)
      |> result.unwrap(2_147_483_648)
      |> int.max(1),
  )
}

fn env(name: String, default: String) -> String {
  case envoy.get(name) {
    Ok("") | Error(_) -> default
    Ok(v) -> v
  }
}

fn optional(name: String) -> Option(String) {
  case envoy.get(name) {
    Ok("") | Error(_) -> None
    Ok(v) -> Some(v)
  }
}

/// The first of these variables that is set and not empty.
fn first_of(names: List(String)) -> Option(String) {
  list.find_map(names, fn(name) { optional(name) |> option.to_result(Nil) })
  |> option.from_result
}

fn trim_trailing_slash(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> trim_trailing_slash(string.drop_end(url, 1))
    False -> url
  }
}
