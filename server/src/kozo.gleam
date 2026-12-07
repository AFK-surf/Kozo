//// Command line entry point: `kozo [serve | smoke | ssh-fingerprint | version]`.

import gleam/erlang/process
import gleam/io
import gleam/string
import kozo/app
import kozo/config
import kozo/smoke
import kozo/version

pub fn main() -> Nil {
  case plain_arguments() {
    [] | ["serve"] ->
      case app.start(config.load()) {
        Ok(_) -> process.sleep_forever()
        Error(reason) -> fail("cannot start: " <> reason)
      }
    ["smoke"] ->
      case smoke.run() {
        True -> halt(0)
        False -> halt(1)
      }
    // Print the host key fingerprint of the KOZO_STORAGE ssh server (trust
    // on first use), for KOZO_SSH_HOST_KEY_FP.
    ["ssh-fingerprint"] ->
      case app.ssh_fingerprint(config.load()) {
        Ok(fp) -> {
          io.println(fp)
          halt(0)
        }
        Error(reason) -> fail(reason)
      }
    ["version"] -> {
      io.println("kozo " <> version.current())
      halt(0)
    }
    other -> fail("unknown arguments: " <> string.join(other, " "))
  }
}

fn fail(message: String) -> Nil {
  io.println_error("kozo: " <> message)
  halt(1)
}

@external(erlang, "kozo_ffi", "plain_arguments")
fn plain_arguments() -> List(String)

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
