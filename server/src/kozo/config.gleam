//// Process configuration, read once from the environment.  The server is
//// stateless: everything persistent is in the storage `KOZO_STORAGE` names.

import envoy
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Config {
  Config(
    /// `KOZO_BIND`, default `127.0.0.1`.
    bind: String,
    /// `KOZO_PORT`, default 8080.
    port: Int,
    /// `KOZO_STORAGE`: `local:///path` or `ssh://user@host[:port]/path`
    /// (see `kozo/storage/instance`).  Default `local://$HOME/.kozo`.
    storage: String,
    /// `KOZO_SSH_KEY` (the key text) or the file `KOZO_SSH_KEY_FILE`.
    ssh_key: Option(String),
    ssh_key_file: Option(String),
    /// `KOZO_SSH_HOST_KEY_FP`: `SHA256:...` of the storage server.
    ssh_host_key_fp: Option(String),
    /// `KOZO_PUBLIC_URL`, default `http://<bind>:<port>`: where browsers
    /// reach this server (the OAuth redirect URI is derived from it).
    public_url: String,
    /// `KOZO_GITHUB_CLIENT_ID` / `KOZO_GITHUB_CLIENT_SECRET` of the GitHub
    /// OAuth app; sign-in is off without them.
    github_client_id: String,
    github_client_secret: String,
    /// `KOZO_GITHUB_AUTHORIZE_URL`, `KOZO_GITHUB_TOKEN_URL`,
    /// `KOZO_GITHUB_API_URL`: only to point at a mock (tests, offline).
    github_authorize_url: Option(String),
    github_token_url: Option(String),
    github_api_url: Option(String),
  )
}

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
    public_url: env(
      "KOZO_PUBLIC_URL",
      "http://" <> bind <> ":" <> int.to_string(port),
    )
      |> trim_trailing_slash,
    github_client_id: env("KOZO_GITHUB_CLIENT_ID", ""),
    github_client_secret: env("KOZO_GITHUB_CLIENT_SECRET", ""),
    github_authorize_url: optional("KOZO_GITHUB_AUTHORIZE_URL"),
    github_token_url: optional("KOZO_GITHUB_TOKEN_URL"),
    github_api_url: optional("KOZO_GITHUB_API_URL"),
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

fn trim_trailing_slash(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> trim_trailing_slash(string.drop_end(url, 1))
    False -> url
  }
}
