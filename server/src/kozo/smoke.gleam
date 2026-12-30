//// `kozo smoke`: exercise, inside the running executable, the OTP
//// subsystems that an ahead-of-time compiled build is most likely to break:
//// crypto, ssh + sftp, ssl, zlib and the directory lock.  What the product does with them is the
//// end-to-end walk's (`scripts/e2e-single-file.py`) and the tests'.

import gleam/int
import gleam/io
import gleam/list

type Check {
  Check(name: String, run: fn() -> Result(String, String))
}

/// Run every check, even after a failure, and report whether all passed.
pub fn run() -> Bool {
  io.println("smoke: engine " <> engine())
  [
    Check("crypto", crypto),
    Check("ssh_sftp", ssh_sftp),
    Check("ssl", ssl),
    Check("zlib", zlib),
    Check("local_publication", local_publication),
  ]
  |> list.map(fn(check) {
    let #(ms, outcome) = timed(check.run)
    let took = " (" <> int.to_string(ms) <> " ms) "
    case outcome {
      Ok(detail) -> {
        io.println("PASS " <> check.name <> took <> detail)
        True
      }
      Error(reason) -> {
        io.println("FAIL " <> check.name <> took <> reason)
        False
      }
    }
  })
  |> list.all(fn(passed) { passed })
}

@external(erlang, "kozo_smoke", "engine")
fn engine() -> String

/// Runs in its own process: a crash or hang is a failed check.
@external(erlang, "kozo_smoke", "timed")
fn timed(run: fn() -> Result(String, String)) -> #(Int, Result(String, String))

@external(erlang, "kozo_smoke", "crypto")
fn crypto() -> Result(String, String)

@external(erlang, "kozo_smoke", "ssh_sftp")
fn ssh_sftp() -> Result(String, String)

@external(erlang, "kozo_smoke", "ssl")
fn ssl() -> Result(String, String)

@external(erlang, "kozo_smoke", "zlib")
fn zlib() -> Result(String, String)

@external(erlang, "kozo_smoke", "local_publication")
fn local_publication() -> Result(String, String)
