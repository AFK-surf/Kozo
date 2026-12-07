//// The instance's storage, chosen once per deployment (DESIGN.md D9):
////
////   KOZO_STORAGE=local:///var/lib/kozo
////   KOZO_STORAGE=ssh://user@host[:port]/absolute/path
////   KOZO_STORAGE=ssh://user@host[:port]/~/path/in/home
////
//// with, for `ssh`, `KOZO_SSH_KEY_FILE` (or the key text in `KOZO_SSH_KEY`)
//// and the server's host key `KOZO_SSH_HOST_KEY_FP` (`SHA256:...`, as
//// `kozo ssh-fingerprint` or `ssh-keygen -lf` prints it).  The control
//// plane lives under `.kozo/` and workspaces under `workspaces/<id>/` of
//// that one storage; the server process itself keeps nothing on disk.

import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/storage/local_fs
import kozo/storage/otp_ssh
import kozo/storage/port.{type Storage}

pub type Spec {
  Local(path: String)
  Ssh(user: String, host: String, port: Int, base_path: String)
}

pub fn parse(url: String) -> Result(Spec, String) {
  case string.trim(url) {
    "local://" <> path ->
      case path {
        "" -> Error("local:// needs a path, e.g. local:///var/lib/kozo")
        _ -> Ok(Local(path))
      }
    "ssh://" <> rest -> parse_ssh(rest)
    other ->
      Error(
        "KOZO_STORAGE must be local:///path or ssh://user@host[:port]/path, not "
        <> other,
      )
  }
}

fn parse_ssh(rest: String) -> Result(Spec, String) {
  use #(authority, path) <- result.try(
    string.split_once(rest, "/")
    |> result.replace_error("KOZO_STORAGE: ssh:// needs a /path"),
  )
  use #(user, hostport) <- result.try(
    string.split_once(authority, "@")
    |> result.replace_error("KOZO_STORAGE: ssh:// needs user@host"),
  )
  use #(host, port) <- result.try(case string.starts_with(hostport, "[") {
    True ->
      case string.split_once(string.drop_start(hostport, 1), "]") {
        Ok(#(h, "")) -> Ok(#(h, 22))
        Ok(#(h, ":" <> p)) ->
          int.parse(p)
          |> result.map(fn(p) { #(h, p) })
          |> result.replace_error("KOZO_STORAGE: bad port")
        _ -> Error("KOZO_STORAGE: bad host")
      }
    False ->
      case string.split_once(hostport, ":") {
        Ok(#(h, p)) ->
          int.parse(p)
          |> result.map(fn(p) { #(h, p) })
          |> result.replace_error("KOZO_STORAGE: bad port")
        Error(_) -> Ok(#(hostport, 22))
      }
  })
  let base = case path {
    "~" -> ""
    "~/" <> in_home -> in_home
    _ -> "/" <> path
  }
  case user, host, port > 0 && port < 65_536 {
    "", _, _ | _, "", _ | _, _, False ->
      Error("KOZO_STORAGE: bad user, host or port")
    _, _, True -> Ok(Ssh(user:, host:, port:, base_path: base))
  }
}

/// Open the storage.  For `ssh`, the host key fingerprint is required and
/// the connection is tested now, so a misconfiguration stops the start.
pub fn open(
  spec: Spec,
  ssh_key: Option(String),
  host_key_fp: Option(String),
) -> Result(Storage, String) {
  case spec {
    Local(path) ->
      local_fs.open(path)
      |> result.map_error(fn(e) {
        "cannot open " <> path <> ": " <> string.inspect(e)
      })
    Ssh(..) -> {
      use cfg <- result.try(ssh_config(spec, ssh_key, host_key_fp))
      use fp <- result.try(case cfg.pinned_fingerprint {
        Some(fp) -> Ok(fp)
        None ->
          Error(
            "KOZO_SSH_HOST_KEY_FP is required with ssh:// storage (see `kozo ssh-fingerprint`)",
          )
      })
      let storage = otp_ssh.storage("instance", cfg)
      use _ <- result.map(
        storage.test_connection()
        |> result.map_error(fn(e) {
          "cannot reach "
          <> spec_text(spec)
          <> " (pinned "
          <> fp
          <> "): "
          <> string.inspect(e)
        }),
      )
      storage
    }
  }
}

/// The OtpSsh configuration of an `ssh` spec.
pub fn ssh_config(
  spec: Spec,
  ssh_key: Option(String),
  host_key_fp: Option(String),
) -> Result(otp_ssh.Config, String) {
  case spec {
    Local(_) -> Error("not ssh storage")
    Ssh(user:, host:, port:, base_path:) -> {
      use text <- result.try(option.to_result(
        ssh_key,
        "KOZO_SSH_KEY_FILE or KOZO_SSH_KEY is required with ssh:// storage",
      ))
      use key <- result.map(
        otp_ssh.decode_private_key(text)
        |> result.map_error(fn(e) { "the SSH key: " <> e }),
      )
      otp_ssh.config(
        host:,
        port:,
        user:,
        base_path:,
        pinned_fingerprint: host_key_fp,
        private_key: key,
      )
    }
  }
}

pub fn spec_text(spec: Spec) -> String {
  case spec {
    Local(path) -> "local://" <> path
    Ssh(user:, host:, port:, base_path:) ->
      "ssh://"
      <> user
      <> "@"
      <> host
      <> ":"
      <> int.to_string(port)
      <> "/"
      <> base_path
  }
}
