//// `kozo smoke`: exercise, inside the running executable, the OTP
//// subsystems that an ahead-of-time compiled build is most likely to break
//// and that storage and auth depend on.

import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/app
import kozo/auth/context
import kozo/auth/github
import kozo/auth/session
import kozo/auth/tokens
import kozo/auth/users
import kozo/config
import kozo/storage/otp_ssh
import kozo/store/model
import kozo/workspace/workspace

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
    Check("control_plane", control_plane),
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

/// The stateless control plane on `OtpSsh`: sign-in, a workspace, a PAT
/// and a streamed write; then a second server built from nothing but the
/// storage honours the session, refresh token and PAT.
fn control_plane() -> Result(String, String) {
  let #(server, port, fp, key) = sftp_server()
  let outcome = control_plane_on(port, fp, key)
  otp_ssh.stop_all()
  stop_sftp_server(server)
  outcome
}

fn control_plane_on(
  port: Int,
  fp: String,
  key: otp_ssh.PrivateKey,
) -> Result(String, String) {
  let storage =
    otp_ssh.storage(
      "smoke",
      otp_ssh.config(
        host: "127.0.0.1",
        port:,
        user: "kozo",
        base_path: "/kozo",
        pinned_fingerprint: Some(fp),
        private_key: key,
      ),
    )
  use _ <- result.try(storage.test_connection() |> describe)
  let cfg = config.load()
  use services <- result.try(app.services(storage, cfg))
  use #(_, pair) <- result.try(
    github.sign_in(
      services,
      github.Profile(1, "lin", "Lin", "lin@example.com", ""),
    )
    |> describe,
  )
  use access <- result.try(
    session.check_access(services.keys, pair.access)
    |> result.replace_error("fresh access token refused"),
  )
  use user <- result.try(
    users.get(services.control, access.user_id)
    |> result.replace_error("no user"),
  )
  let ctx =
    context.AuthContext(
      ..context.anonymous(services),
      user: Some(user),
      via: context.WebSession(access.sid),
      token_scopes: context.all_scopes,
    )
  use ws <- result.try(workspace.create(ctx, "Smoke") |> describe)
  use pat <- result.try(
    tokens.create(ctx, "smoke", [model.ScopeRead], None) |> describe,
  )
  let files = context.workspace_storage(storage, ws.id)
  use h <- result.try(files.open_temp_write("uploads") |> describe)
  use _ <- result.try(h.write(<<"streamed":utf8>>) |> describe)
  use _ <- result.try(h.commit("assets/st/streamed.txt") |> describe)
  use _ <- result.try(case files.read_all("assets/st/streamed.txt") {
    Ok(<<"streamed":utf8>>) -> Ok(Nil)
    other -> Error("streamed write: " <> string.inspect(other))
  })

  // A restarted server: nothing but the storage.
  use again <- result.try(app.services(storage, cfg))
  use _ <- result.try(
    session.check_access(again.keys, pair.access)
    |> result.replace_error("access token refused after restart"),
  )
  use _ <- result.try(
    session.refresh(
      again.control,
      again.keys,
      pair.refresh,
      session.Lifetimes(again.access_ttl_ms, again.refresh_ttl_ms),
    )
    |> result.replace_error("refresh refused after restart"),
  )
  use _ <- result.try(
    tokens.authenticate(context.anonymous(again), pat.secret)
    |> result.replace_error("PAT refused after restart"),
  )
  use listed <- result.map(
    workspace.list_mine(
      context.AuthContext(..ctx, store: again.control, services: again),
    )
    |> describe,
  )
  "sign-in, workspace, PAT, streamed write over OtpSsh; restart honoured them ("
  <> int.to_string(list.length(listed))
  <> " workspaces)"
}

fn describe(r: Result(a, e)) -> Result(a, String) {
  result.map_error(r, string.inspect)
}

@external(erlang, "kozo_smoke", "sftp_server")
fn sftp_server() -> #(SftpServer, Int, String, otp_ssh.PrivateKey)

@external(erlang, "kozo_smoke", "stop_sftp_server")
fn stop_sftp_server(server: SftpServer) -> Nil

type SftpServer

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
