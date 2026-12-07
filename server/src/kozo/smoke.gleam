//// `kozo smoke`: exercise, inside the running executable, the OTP
//// subsystems that an ahead-of-time compiled build is most likely to break
//// and that storage and auth depend on.

import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/app
import kozo/auth/context
import kozo/auth/login
import kozo/auth/provider
import kozo/auth/session
import kozo/auth/tokens
import kozo/auth/users
import kozo/config
import kozo/doc/markdown
import kozo/doc/service
import kozo/events/hub
import kozo/media/asset
import kozo/media/transfer
import kozo/media/zip
import kozo/share/share
import kozo/share/store as share_store
import kozo/storage/otp_ssh
import kozo/store/control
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
    Check("documents", documents),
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

/// Documents, media, ZIP transfer, a public share and events on `OtpSsh`.
fn documents() -> Result(String, String) {
  let #(server, port, fp, key) = sftp_server()
  let outcome = documents_on(port, fp, key)
  otp_ssh.stop_all()
  stop_sftp_server(server)
  outcome
}

/// The smallest PNG header: signature and an IHDR saying 3 by 2 pixels.
const png = <<
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44,
  0x52, 0, 0, 0, 3, 0, 0, 0, 2, 8, 6, 0, 0, 0,
>>

fn documents_on(
  port: Int,
  fp: String,
  key: otp_ssh.PrivateKey,
) -> Result(String, String) {
  let root =
    otp_ssh.storage(
      "smoke-docs",
      otp_ssh.config(
        host: "127.0.0.1",
        port:,
        user: "kozo",
        base_path: "/kozo",
        pinned_fingerprint: Some(fp),
        private_key: key,
      ),
    )
  use started <- result.try(hub.start(8) |> describe)
  let events = process.new_subject()
  hub.subscribe(started.data, process.self(), process.send(events, _), None)
  let shares = share_store.shares(control.new(root))
  let ws =
    service.workspace(
      "ws_SMOKE",
      context.workspace_storage(root, "ws_SMOKE"),
      hub.publish(started.data, _),
      share.follow_moves(shares, "ws_SMOKE"),
    )
  // An upload in pieces lands under its hash, with its size read.
  use upload <- result.try(asset.begin(ws.storage, 1000) |> describe)
  let assert <<first:bytes-size(10), rest:bits>> = png
  use upload <- result.try(asset.feed(upload, first) |> describe)
  use upload <- result.try(asset.feed(upload, rest) |> describe)
  use image <- result.try(asset.finish(upload) |> describe)
  use _ <- result.try(case image.width, image.height, image.ext {
    Some(3), Some(2), "png" -> Ok(Nil)
    _, _, _ -> Error("asset: " <> string.inspect(image))
  })
  // Create, edit by unique text, find by a Chinese substring.
  use doc <- result.try(
    service.create(
      ws,
      folder: "笔记",
      title: "纸与墨",
      body: "# 纸与墨\n\n晨间写作。\n\n" <> asset.markdown(image, "图") <> "\n",
      font: Some(markdown.Serif),
      tags: [],
      actor: "smoke",
    )
    |> describe,
  )
  use edited <- result.try(
    service.edit(
      ws,
      path: doc.path,
      edits: [service.Edit("晨间写作", "夜间写作")],
      base_rev: Some(doc.rev),
      actor: "smoke",
    )
    |> describe,
  )
  use _ <- result.try(
    case service.write(ws, doc.path, "x", Some(doc.rev), "smoke") {
      Error(service.Conflict(rev, _)) if rev == edited.rev -> Ok(Nil)
      other -> Error("stale write: " <> string.inspect(other))
    },
  )
  use hits <- result.try(service.search(ws, "夜间", 10) |> describe)
  use _ <- result.try(case hits {
    [service.Hit(count: 1, ..)] -> Ok(Nil)
    _ -> Error("search: " <> string.inspect(hits))
  })
  // Out as a ZIP, back in through the bounded reader.
  use archive <- result.try(transfer.export_workspace_zip(ws) |> describe)
  use files <- result.try(
    zip.read(archive.bytes, zip.default_limits) |> describe,
  )
  use imported <- result.try(
    transfer.import_zip(ws, "copy", archive.bytes, zip.default_limits, "smoke")
    |> describe,
  )
  // Shared, moved, still served: the page, and the image it shows.
  use made <- result.try(
    share.create(shares, ws, "ws_SMOKE", doc.path, "smoke") |> describe,
  )
  use moved <- result.try(
    service.move(ws, from: doc.path, to: "archive/", actor: "smoke") |> describe,
  )
  let answer = fn(route) {
    share.respond(
      shares,
      fn(_) { Ok(ws) },
      share.Site("https://kozo.example", None),
      route,
      range: Some("bytes=1-3"),
      if_none_match: None,
    )
  }
  use _ <- result.try(case answer(share.Page(made.token)) {
    asset.Reply(200, _, asset.Bytes(page)) ->
      case bit_array.to_string(page) {
        Ok(html) ->
          case
            string.contains(html, "<h1>纸与墨</h1>")
            && string.contains(html, "width=\"3\" height=\"2\"")
          {
            True -> Ok(Nil)
            False -> Error("share page: " <> html)
          }
        Error(_) -> Error("share page is not text")
      }
    other -> Error("share page: " <> string.inspect(other.status))
  })
  use _ <- result.try(case answer(share.Asset(made.token, image.hash)) {
    asset.Reply(206, _, asset.Bytes(<<"PNG":utf8>>)) -> Ok(Nil)
    other -> Error("share asset: " <> string.inspect(other.status))
  })
  let heard = drain(events)
  use _ <- result.try(case list.length(heard) >= 5 {
    True -> Ok(Nil)
    False -> Error("events: " <> string.inspect(heard))
  })
  Ok(
    "edit/search/conflict, streamed asset "
    <> string.slice(image.hash, 0, 8)
    <> ", zip "
    <> int.to_string(list.length(files))
    <> " files round trip ("
    <> int.to_string(list.length(imported.docs))
    <> " doc), share follows move to "
    <> moved.to
    <> ", "
    <> int.to_string(list.length(heard))
    <> " events",
  )
}

fn drain(inbox: process.Subject(a)) -> List(a) {
  case process.receive(inbox, 200) {
    Ok(message) -> [message, ..drain(inbox)]
    Error(_) -> []
  }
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
  let lin =
    provider.ExternalProfile("github", "1", "Lin", "lin@example.com", "")
  use #(first, pair) <- result.try(login.sign_in(services, lin) |> describe)
  // Signing in again is the same user; another account named Lin is not.
  use #(again, _) <- result.try(login.sign_in(services, lin) |> describe)
  use #(other, _) <- result.try(
    login.sign_in(services, provider.ExternalProfile(..lin, subject: "2"))
    |> describe,
  )
  use _ <- result.try(
    case first.id == again.id && first.id != other.id && other.name == "Lin" {
      True -> Ok(Nil)
      False -> Error("identity lookup gave the wrong user")
    },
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
