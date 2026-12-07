//// Signing in with the instance password (`POST /auth/password`): one
//// password for the whole instance, kept as plain text.  It is
//// `KOZO_PASSWORD` when that is set, else the file `.kozo/password` of the
//// instance storage, which the first start creates when no other sign-in
//// provider is configured.  The file is read at every attempt (no cache),
//// so every replica sees the same password and an operator may edit it.

import gleam/bit_array
import gleam/crypto
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/provider.{type ExternalProfile, ExternalProfile}
import kozo/storage/port.{type Storage, type StorageError}

pub const path = ".kozo/password"

pub const provider_id = "password"

pub type Password {
  /// `KOZO_PASSWORD`.
  FromEnv(String)
  /// `.kozo/password` of the instance storage.
  FromStorage(Storage)
}

/// The password sign-in a start enables: always with `KOZO_PASSWORD`, else
/// only when there is no other provider, from `.kozo/password` (created now
/// if missing; `on_created` is told).
pub fn enable(
  env: Option(String),
  other_providers: Bool,
  storage: Storage,
  on_created: fn() -> Nil,
) -> Result(Option(Password), StorageError) {
  case env, other_providers {
    Some(p), _ -> Ok(Some(FromEnv(p)))
    None, True -> Ok(None)
    None, False -> {
      use found <- result.try(read(storage))
      use _ <- result.map(case found {
        Ok(_) -> Ok(Nil)
        Error(Nil) -> {
          let new =
            crypto.strong_random_bytes(18) |> bit_array.base64_url_encode(False)
          use _ <- result.map(storage.write_atomic(path, <<new:utf8, "\n">>))
          // Replicas starting together may each write one: sign-ins read
          // the file, so the last writer's password is the one everywhere.
          on_created()
        }
      })
      Some(FromStorage(storage))
    }
  }
}

/// The current password; `Error(Nil)` when the file is missing.
fn read(storage: Storage) -> Result(Result(String, Nil), StorageError) {
  case storage.read_all(path) {
    Ok(bytes) ->
      bit_array.to_string(bytes)
      |> result.replace_error(port.IoError(path <> " is not UTF-8"))
      |> result.map(fn(text) { Ok(trim_newlines(text)) })
    Error(port.NotFound) -> Ok(Error(Nil))
    Error(e) -> Error(e)
  }
}

fn trim_newlines(text: String) -> String {
  case string.ends_with(text, "\n") || string.ends_with(text, "\r") {
    True -> trim_newlines(string.drop_end(text, 1))
    False ->
      case string.starts_with(text, "\n") || string.starts_with(text, "\r") {
        True -> trim_newlines(string.drop_start(text, 1))
        False -> text
      }
  }
}

/// Whether `given` is the password (constant time).  An empty password,
/// given or kept, never matches.
pub fn check(p: Password, given: String) -> Result(Bool, StorageError) {
  use expected <- result.map(case p {
    FromEnv(v) -> Ok(v)
    FromStorage(s) -> read(s) |> result.map(result.unwrap(_, ""))
  })
  expected != ""
  && given != ""
  && crypto.secure_compare(<<expected:utf8>>, <<given:utf8>>)
}

/// The one account the password signs in.
pub const profile: ExternalProfile =
  ExternalProfile(
    provider: provider_id,
    subject: "owner",
    name: "Owner",
    email: "",
    avatar_url: "",
  )

/// Its entry in `auth.providers`.
pub fn to_json() -> json.Json {
  json.object([
    #("id", json.string(provider_id)),
    #("label", json.string("Password")),
    #("kind", json.string("password")),
    #("login_url", json.string("/auth/" <> provider_id)),
  ])
}
