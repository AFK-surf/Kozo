//// Track B end to end: the real router on a real socket, with a personal
//// access token, over a local-filesystem instance storage.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/tokens
import kozo/doc/service
import kozo/http/mist_adapter
import kozo/http/router
import kozo/http/transport
import kozo/media/zip
import kozo/media_fixtures as fx
import kozo/sim
import kozo/store/model
import kozo/support
import kozo/sync/head
import kozo/workspace/workspace
import mist

type Api {
  Api(
    base: String,
    port: Int,
    ws: String,
    token: String,
    reader: String,
    outsider: String,
  )
}

fn start() -> Api {
  let #(services, _) = support.with_index(support.services(), "redisearch")
  start_with(services)
}

fn start_with(services: context.Services) -> Api {
  let owner = support.ctx(services, support.sign_in(services, 1, "lin"))
  let other = support.ctx(services, support.sign_in(services, 2, "mei"))
  let assert Ok(ws) = workspace.create(owner, "Paper")
  case services.index {
    Some(_) -> support.index_now(services, ws.id)
    None -> Nil
  }
  let assert Ok(full) = tokens.create(owner, "agent", model.all_scopes, None)
  let assert Ok(read) = tokens.create(owner, "reader", [model.ScopeRead], None)
  let assert Ok(theirs) = tokens.create(other, "other", model.all_scopes, None)
  let port_inbox = process.new_subject()
  let assert Ok(_) =
    mist.new(mist_adapter.serve(_, services))
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(port_inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(port_inbox, 2000)
  Api(
    base: "http://127.0.0.1:" <> int.to_string(port),
    port:,
    ws: ws.id,
    token: full.secret,
    reader: read.secret,
    outsider: theirs.secret,
  )
}

pub fn sync_creation_and_legacy_write_preconditions_over_http_test_() {
  #(
    atom.create("timeout"),
    20,
    sync_creation_and_legacy_write_preconditions_over_http,
  )
}

fn sync_creation_and_legacy_write_preconditions_over_http() {
  let services = support.services()
  let api = start_with(services)
  let request = fn(method, path, token, headers, body) {
    let json_bytes = case method, body {
      http.Delete, [] -> <<>>
      _, _ -> <<json.to_string(json.object(body)):utf8>>
    }
    let #(status, _, bytes) =
      http_call(
        method,
        api.base <> path,
        [
          #("authorization", "Bearer " <> token),
          #("content-type", "application/json"),
          ..headers
        ],
        json_bytes,
      )
    let assert Ok(text) = bit_array.to_string(bytes)
    #(status, text)
  }
  let body = [
    #("name", json.string("Offline notes")),
    #("creation_id", json.string("test-create-once")),
  ]
  let #(old_status, _) =
    request(http.Post, "/api/v1/workspaces", api.token, [], [
      #("sync_mode", json.string("sync_v1")),
      ..body
    ])
  assert old_status == 400
  let #(mismatch, refused) =
    request(
      http.Post,
      "/api/v1/sync/workspaces",
      api.token,
      [
        #("x-kozo-expected-user", "usr_different_account"),
      ],
      body,
    )
  assert mismatch == 409
  assert field(refused, ["code"]) == "account_changed"

  let issuance = [
    #("name", json.string("Read fixture")),
    #("scopes", json.array(["read"], json.string)),
    #("operation_id", json.string("issue-once")),
  ]
  let #(status, _) =
    request(http.Post, "/api/v1/tokens", api.token, [], issuance)
  assert status == 400
  let status_path = "/api/v1/tokens/status?operation_id=issue-once"
  let #(status, _) = request(http.Get, status_path, api.token, [], [])
  assert status == 404
  let #(status, issued) =
    request(http.Post, "/api/v1/sync/tokens", api.token, [], issuance)
  assert status == 200
  let #(status, _) =
    request(http.Post, "/api/v1/sync/tokens", api.token, [], issuance)
  assert status == 409
  let #(status, found) = request(http.Get, status_path, api.token, [], [])
  assert status == 200
  assert field(found, ["token", "id"]) == field(issued, ["token", "id"])
  assert result.is_error(json.parse(found, decode.at(["secret"], decode.string)))

  let #(created, first) =
    request(http.Post, "/api/v1/sync/workspaces", api.token, [], body)
  assert created == 200
  assert field(first, ["workspace", "sync_mode"]) == "sync_v1"
  let ws = field(first, ["workspace", "id"])
  let #(replayed, second) =
    request(http.Post, "/api/v1/sync/workspaces", api.token, [], body)
  assert replayed == 200
  assert field(second, ["workspace", "id"]) == ws
  let base = "/api/v1/workspaces/" <> ws
  let document = [
    #("path", json.string("A.md")),
    #("content", json.string("周五出发\r\n")),
  ]
  let #(guarded, refused) =
    request(http.Put, base <> "/doc", api.token, [], document)
  assert guarded == 428
  assert field(refused, ["code"]) == "sync_precondition_required"
  let #(private, refused) =
    request(http.Put, base <> "/doc", api.outsider, [], document)
  assert private == 404
  assert field(refused, ["code"]) == "not_found"
  let #(ordinary, answer) = call(api, api.token, http.Put, "/doc", document)
  assert ordinary == 200
  assert field(answer, ["doc", "content"]) == "周五出发\r\n"

  let #(code, initial) =
    request(http.Post, base <> "/sync/snapshot", api.token, [], [])
  assert code == 200
  let assert Ok(cursor) =
    json.parse(initial, decode.at(["snapshot"], head.cursor_decoder()))
  let assert Ok(members) =
    json.parse(initial, decode.at(["members_rev"], decode.int))
  let #(status, synced_roster) =
    request(http.Get, base <> "/members", api.token, [], [])
  assert status == 200
  assert json.parse(synced_roster, decode.at(["members_rev"], decode.int))
    == Ok(members)
  let #(status, ordinary_roster) =
    call(api, api.token, http.Get, "/members", [])
  assert status == 200
  assert result.is_error(json.parse(
    ordinary_roster,
    decode.at(["members_rev"], decode.int),
  ))
  let guard =
    json.object([
      #("idempotency_key", json.string("create-doc-once")),
      #("cursor", head.cursor_json(cursor)),
      #("object_id", json.string("doc_socket_fixture")),
      #("parent_id", json.null()),
      #("members_rev", json.int(members)),
    ])
  let creation = [#("sync", guard), ..document]
  let #(status, published) =
    request(http.Put, base <> "/doc", api.token, [], creation)
  assert status == 200
  assert field(published, ["doc", "content"]) == "周五出发\r\n"
  let #(status, replay) =
    request(http.Put, base <> "/doc", api.token, [], creation)
  assert status == 200
  assert field(replay, ["doc", "rev"]) == field(published, ["doc", "rev"])
  let #(status, state) =
    request(http.Post, base <> "/sync/snapshot", api.token, [], [])
  assert status == 200
  let document_state = {
    use url <- decode.field("body", decode.at(["url"], decode.string))
    use generation <- decode.field("generation", decode.int)
    use content <- decode.field("content_rev", decode.int)
    use share <- decode.field("share_rev", decode.int)
    decode.success(#(url, generation, content, share))
  }
  let assert Ok([#(body_url, generation, content_rev, share_rev)]) =
    json.parse(state, decode.at(["entries"], decode.list(document_state)))
  let assert Ok(pin) =
    json.parse(state, decode.at(["snapshot"], head.cursor_decoder()))
  let operations =
    json.preprocessed_array([
      json.preprocessed_array([
        json.string("test-op"),
        json.preprocessed_array([]),
        json.preprocessed_array([
          json.string("folder.create"),
          json.string("folder_socket_fixture"),
          json.preprocessed_array([json.string(""), json.int(0)]),
          json.string("Offline"),
          json.preprocessed_array([json.int(members), json.int(0)]),
        ]),
      ]),
      json.preprocessed_array([
        json.string("test-edit"),
        json.preprocessed_array([]),
        json.preprocessed_array([
          json.string("doc.write"),
          json.preprocessed_array([
            json.string("doc_socket_fixture"),
            json.int(generation),
          ]),
          json.int(content_rev),
          json.preprocessed_array([json.string("inline"), json.string("次日\n")]),
          json.preprocessed_array([json.int(members), json.int(share_rev)]),
        ]),
      ]),
    ])
  let lookup = [
    #("replica_id", json.string("device-test")),
    #("batch_id", json.int(1)),
    #("cursor", head.cursor_json(pin)),
    #(
      "digest",
      json.string(service.rev_of(<<json.to_string(operations):utf8>>)),
    ),
  ]
  let #(status, unknown) =
    request(http.Post, base <> "/sync/status", api.token, [], lookup)
  assert status == 200
  assert field(unknown, ["status"]) == "not_found"
  let #(status, committed) =
    request(http.Post, base <> "/sync/push", api.token, [], [
      #("consumed", json.int(0)),
      #("operations", operations),
      ..lookup
    ])
  assert status == 200
  assert field(committed, ["status"]) == "committed"
  let #(status, recovered) =
    request(http.Post, base <> "/sync/status", api.token, [], lookup)
  assert status == 200
  assert recovered == committed
  let #(status, delta) =
    request(http.Post, base <> "/sync/pull", api.reader, [], [
      #("epoch", json.string(pin.epoch)),
      #("after", json.int(pin.seq)),
      #("commit_id", json.string(pin.commit_id)),
    ])
  assert status == 200
  let assert Ok(delta_cursor) =
    json.parse(delta, decode.at(["cursor"], head.cursor_decoder()))
  let assert Ok(receipt_cursor) =
    json.parse(
      committed,
      decode.at(["receipt", "cursor"], head.cursor_decoder()),
    )
  assert delta_cursor == receipt_cursor
  let #(status, new_document) =
    request(http.Get, base <> "/doc?path=A.md", api.reader, [], [])
  assert status == 200
  assert field(new_document, ["doc", "content"]) == "次日\n"
  let #(status, _, bytes) =
    http_call(
      http.Get,
      api.base <> body_url,
      [
        #("authorization", "Bearer " <> api.reader),
        #("range", "bytes=0-2"),
      ],
      <<>>,
    )
  assert status == 206
  assert bytes == <<"周":utf8>>

  // Pause at the same storage-reader boundary the real transports call.
  let response =
    sim.request(http.Get, body_url)
    |> sim.header("authorization", "Bearer " <> api.reader)
    |> router.handle(services)
  assert response.status == 200
  let assert transport.Pieces(read:, ..) = response.body
  assert read(0, 3) == Ok(<<"周":utf8>>)
  let reader_id = model.token_id(service.rev_of(<<api.reader:utf8>>))
  let #(status, _) =
    request(http.Delete, "/api/v1/tokens/" <> reader_id, api.token, [], [])
  assert status == 200
  assert read(3, 3) == Error(Nil)
}

@external(erlang, "kozo_media_test_ffi", "http")
fn http_call(
  method: http.Method,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> #(Int, List(#(String, String)), BitArray)

fn call(
  api: Api,
  token: String,
  method: http.Method,
  path: String,
  body: List(#(String, json.Json)),
) -> #(Int, String) {
  let bytes = case method {
    http.Get | http.Delete -> <<>>
    _ -> <<json.to_string(json.object(body)):utf8>>
  }
  let #(status, _, answer) =
    http_call(
      method,
      api.base <> "/api/v1/workspaces/" <> api.ws <> path,
      [
        #("authorization", "Bearer " <> token),
        #("content-type", "application/json"),
      ],
      bytes,
    )
  let assert Ok(text) = bit_array.to_string(answer)
  #(status, text)
}

fn field(body: String, at: List(String)) -> String {
  let assert Ok(value) = json.parse(body, decode.at(at, decode.string))
  value
}

type Socket

@external(erlang, "kozo_events_test_ffi", "open")
fn raw_open(port: Int, request: String) -> Socket

@external(erlang, "kozo_events_test_ffi", "read_until")
fn raw_read_until(
  socket: Socket,
  marker: String,
  timeout_ms: Int,
) -> Result(String, String)

@external(erlang, "kozo_events_test_ffi", "close")
fn raw_close(socket: Socket) -> Nil

pub fn documents_over_rest_test() {
  let api = start()
  let s = json.string

  // Create, read, list.
  let #(status, body) =
    call(api, api.token, http.Post, "/docs", [
      #("folder", s("Notes")),
      #("title", s("纸与墨")),
      #("content", s("# 纸与墨\n\nalpha beta\nalpha gamma\n")),
    ])
  assert status == 200
  assert field(body, ["doc", "path"]) == "notes/纸与墨.md"
  let rev = field(body, ["doc", "rev"])
  assert rev == service.rev_of(<<"# 纸与墨\n\nalpha beta\nalpha gamma\n":utf8>>)
  let query = "?path=notes%2F%E7%BA%B8%E4%B8%8E%E5%A2%A8.md"
  let #(status, body) = call(api, api.reader, http.Get, "/doc" <> query, [])
  assert status == 200
  assert field(body, ["doc", "content"]) == "# 纸与墨\n\nalpha beta\nalpha gamma\n"
  assert field(body, ["doc", "title"]) == "纸与墨"
  let #(_, body) = call(api, api.reader, http.Get, "/docs?detail=true", [])
  assert string.contains(
    body,
    "\"path\":\"notes/纸与墨.md\",\"folder\":\"notes\",\"title\":\"纸与墨\"",
  )

  // An ambiguous edit says so and writes nothing; a unique one lands.
  let edit = fn(old, new, extra) {
    call(api, api.token, http.Post, "/doc/edit", [
      #("path", s("notes/纸与墨.md")),
      #(
        "edits",
        json.preprocessed_array([
          json.object([#("old_text", s(old)), #("new_text", s(new))]),
        ]),
      ),
      ..extra
    ])
  }
  let #(status, body) = edit("alpha", "x", [])
  assert status == 422 && field(body, ["code"]) == "edit_ambiguous"
  assert json.parse(body, decode.at(["details", "matches"], decode.int))
    == Ok(2)
  let #(status, body) = edit("nowhere", "x", [])
  assert status == 422 && field(body, ["code"]) == "edit_no_match"
  let #(status, body) = edit("alpha beta", "first", [#("base_rev", s(rev))])
  assert status == 200
  let rev2 = field(body, ["doc", "rev"])
  assert field(body, ["doc", "content"]) == "# 纸与墨\n\nfirst\nalpha gamma\n"

  // A stale whole write is a 409 that carries the current file.
  let write = fn(base) {
    call(api, api.token, http.Put, "/doc", [
      #("path", s("notes/纸与墨.md")),
      #("content", s("overwritten\n")),
      #("base_rev", s(base)),
    ])
  }
  let #(status, body) = write(rev)
  assert status == 409 && field(body, ["code"]) == "conflict"
  assert field(body, ["details", "current_rev"]) == rev2
  assert field(body, ["details", "current_content"])
    == "# 纸与墨\n\nfirst\nalpha gamma\n"
  let #(status, _) = write(rev2)
  assert status == 200

  // Search, move, delete, restore.
  let #(_, body) = call(api, api.reader, http.Get, "/search?q=OVERWRITTEN", [])
  assert string.contains(body, "\"path\":\"notes/纸与墨.md\"")
  assert string.contains(body, "\"count\":1")
  let #(status, body) =
    call(api, api.token, http.Post, "/doc/move", [
      #("from", s("notes/纸与墨.md")),
      #("to", s("Archive/Ink")),
    ])
  assert status == 200 && field(body, ["to"]) == "archive/ink.md"
  let #(status, body) =
    call(api, api.token, http.Delete, "/doc?path=archive/ink.md", [])
  assert status == 200
  let name = field(body, ["trashed", "name"])
  let #(status, _) =
    call(api, api.reader, http.Get, "/doc?path=archive/ink.md", [])
  assert status == 404
  let #(_, body) = call(api, api.reader, http.Get, "/trash", [])
  assert string.contains(body, "\"original_path\":\"archive/ink.md\"")
  let #(status, body) =
    call(api, api.token, http.Post, "/trash/restore", [#("name", s(name))])
  assert status == 200 && field(body, ["doc", "path"]) == "archive/ink.md"

  // Who may: a read token cannot write, another user sees no workspace,
  // nobody without a token gets anything, and no path leaves the workspace.
  let #(status, _) =
    call(api, api.reader, http.Post, "/docs", [#("title", s("x"))])
  assert status == 403
  let #(status, _) = call(api, api.outsider, http.Get, "/docs", [])
  assert status == 404
  let #(status, _) = call(api, "", http.Get, "/docs", [])
  assert status == 401
  let #(status, _) =
    call(
      api,
      api.token,
      http.Get,
      "/doc?path=..%2F..%2F.kozo%2Fsigning_key.json",
      [],
    )
  assert status == 400
  let #(status, _) = call(api, api.token, http.Get, "/doc?path=.kozo/x.md", [])
  assert status == 400
}

pub fn media_shares_and_events_over_http_test() {
  let api = start()
  let s = json.string
  let auth = [#("authorization", "Bearer " <> api.token)]
  let assets = api.base <> "/api/v1/workspaces/" <> api.ws <> "/assets"

  // Listen first.
  let listener =
    raw_open(
      api.port,
      "GET /api/v1/workspaces/"
        <> api.ws
        <> "/events HTTP/1.1\r\nhost: localhost\r\nauthorization: Bearer "
        <> api.reader
        <> "\r\n\r\n",
    )
  let assert Ok(head) = raw_read_until(listener, ": keepalive\n\n", 3000)
  assert string.starts_with(head, "HTTP/1.1 200")

  // Upload: streamed to its content address; the same bytes come back.
  let png = fx.decode(fx.png_37x21)
  let #(status, _, body) = http_call(http.Put, assets, auth, png)
  assert status == 201
  let assert Ok(text) = bit_array.to_string(body)
  let hash = field(text, ["hash"])
  assert hash == service.rev_of(png)
  assert field(text, ["path"])
    == "assets/" <> string.slice(hash, 0, 2) <> "/" <> hash <> ".png"
  let #(status, headers, body) =
    http_call(
      http.Get,
      assets <> "/" <> hash,
      [#("range", "bytes=1-3"), ..auth],
      <<>>,
    )
  assert status == 206 && body == <<"PNG":utf8>>
  assert list.key_find(headers, "content-range") == Ok("bytes 1-3/113")
  let #(status, _, _) = http_call(http.Get, assets <> "/" <> hash, [], <<>>)
  assert status == 401
  let #(status, _, _) =
    http_call(
      http.Get,
      assets <> "/" <> hash,
      [#("authorization", "Bearer " <> api.outsider)],
      <<>>,
    )
  assert status == 404
  let #(status, _, _) =
    http_call(
      http.Put,
      assets,
      [#("authorization", "Bearer " <> api.reader)],
      png,
    )
  assert status == 403
  let #(_, body) = call(api, api.reader, http.Get, "/assets", [])
  assert string.contains(body, "\"hash\":\"" <> hash <> "\",\"ext\":\"png\"")
  let #(_, body) =
    call(api, api.reader, http.Get, "/assets/" <> hash <> "/info", [])
  assert string.contains(body, "\"width\":37,\"height\":21")

  // A document that shows it; the listener hears of it.
  let #(status, _) =
    call(api, api.token, http.Put, "/doc", [
      #("path", s("shared.md")),
      #("content", s("# Shared\n\n![pic](" <> field(text, ["path"]) <> ")\n")),
    ])
  assert status == 200
  let assert Ok(heard) =
    raw_read_until(listener, "event: workspace.changed", 3000)
  assert string.contains(
    heard,
    "event: doc.changed\ndata: {\"path\":\"shared.md\"",
  )
  raw_close(listener)

  // In use: not deleted without force.
  let #(status, body) =
    call(api, api.token, http.Delete, "/assets/" <> hash, [])
  assert status == 409 && field(body, ["code"]) == "asset_in_use"

  // Share it: page, Markdown and the image, without credentials.
  let #(status, body) =
    call(api, api.token, http.Post, "/shares", [#("path", s("shared.md"))])
  assert status == 200
  let token = field(body, ["share", "token"])
  assert field(body, ["share", "url"]) == "https://kozo.test/s/" <> token
  let #(status, headers, page) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 200
  assert list.key_find(headers, "content-type")
    == Ok("text/html; charset=utf-8")
  let assert Ok(page) = bit_array.to_string(page)
  assert string.contains(
    page,
    "<figure><img src=\"/s/"
      <> token
      <> "/assets/"
      <> hash
      <> "\" alt=\"pic\" width=\"37\" height=\"21\"",
  )
  let #(status, _, md) =
    http_call(http.Get, api.base <> "/s/" <> token <> ".md", [], <<>>)
  assert status == 200
  assert md
    == <<
      "# Shared\n\n![pic](assets/":utf8,
      { string.slice(hash, 0, 2) }:utf8,
      "/":utf8,
      hash:utf8,
      ".png)\n":utf8,
    >>
  let #(_, headers, md2) =
    http_call(
      http.Get,
      api.base <> "/s/" <> token,
      [#("accept", "text/markdown")],
      <<>>,
    )
  assert md2 == md
  assert list.key_find(headers, "content-type")
    == Ok("text/markdown; charset=utf-8")
  let #(status, headers, bytes) =
    http_call(
      http.Get,
      api.base <> "/s/" <> token <> "/assets/" <> hash,
      [],
      <<>>,
    )
  assert status == 200 && bytes == png
  assert list.key_find(headers, "cache-control")
    == Ok("public, max-age=31536000, immutable")
  // Another asset of the workspace is not reachable through the share.
  let gif = fx.decode(fx.gif_5x9)
  let #(_, _, _) = http_call(http.Put, assets, auth, gif)
  let #(status, _, _) =
    http_call(
      http.Get,
      api.base <> "/s/" <> token <> "/assets/" <> service.rev_of(gif),
      [],
      <<>>,
    )
  assert status == 404

  // The share follows a move and ends with its revocation.
  let #(status, _) =
    call(api, api.token, http.Post, "/doc/move", [
      #("from", s("shared.md")),
      #("to", s("public/")),
    ])
  assert status == 200
  let #(_, body) = call(api, api.reader, http.Get, "/shares", [])
  assert string.contains(body, "\"path\":\"public/shared.md\"")
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 200
  let #(status, _) = call(api, api.reader, http.Delete, "/shares/" <> token, [])
  assert status == 403
  let #(status, _) = call(api, api.token, http.Delete, "/shares/" <> token, [])
  assert status == 200
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 404
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token <> ".md", [], <<>>)
  assert status == 404

  // A share of a workspace that is then deleted stops with it.
  let #(_, body) =
    call(api, api.token, http.Post, "/shares", [
      #("path", s("public/shared.md")),
    ])
  let token = field(body, ["share", "token"])
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 200
  let #(status, _) = call(api, api.token, http.Delete, "", [])
  assert status == 200
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 404
}

pub fn import_export_and_mcp_test() {
  let api = start()
  let s = json.string
  let png = fx.decode(fx.png_37x21)
  let assert Ok(archive) =
    zip.create([
      #("Trip/Report.md", <<"# Report\n\n![c](img/c.png)\n":utf8>>),
      #("Trip/img/c.png", png),
    ])
  let #(status, body) =
    call(api, api.token, http.Post, "/import/zip", [
      #("folder", s("in")),
      #("data_base64", s(bit_array.base64_encode(archive, True))),
    ])
  assert status == 200
  // The whole answer, byte for byte: the paths, the asset count, the warnings.
  assert body == "{\"docs\":[\"in/report.md\"],\"assets\":1,\"warnings\":[]}"
  let #(status, body) =
    call(api, api.token, http.Post, "/import/zip", [
      #("data_base64", s(bit_array.base64_encode(<<"junk":utf8>>, True))),
    ])
  assert status == 400 && string.contains(body, "cannot read the archive")
  let #(status, body) =
    call(api, api.token, http.Post, "/import/markdown", [
      #("name", s("Loose Note.md")),
      #("content", s("loose\n")),
    ])
  assert status == 200
  assert body == "{\"docs\":[\"loose-note.md\"],\"assets\":0,\"warnings\":[]}"

  let #(status, body) = call(api, api.reader, http.Get, "/export/workspace", [])
  assert status == 200 && field(body, ["name"]) == "workspace.zip"
  let assert Ok(bytes) = bit_array.base64_decode(field(body, ["data_base64"]))
  let assert Ok(files) = support.unzip(bytes, zip.default_limits)
  let hash = service.rev_of(png)
  assert list.map(files, fn(f) { f.0 })
    == [
      "in/report.md",
      "loose-note.md",
      "assets/" <> string.slice(hash, 0, 2) <> "/" <> hash <> ".png",
    ]
  let #(_, body) =
    call(
      api,
      api.reader,
      http.Get,
      "/export/doc?path=in/report.md&format=zip",
      [],
    )
  assert field(body, ["name"]) == "report.zip"

  // The same operations as MCP tools.
  let mcp = fn(payload: String) {
    let #(status, _, answer) =
      http_call(
        http.Post,
        api.base <> "/mcp",
        [
          #("authorization", "Bearer " <> api.token),
          #("content-type", "application/json"),
        ],
        <<payload:utf8>>,
      )
    let assert Ok(text) = bit_array.to_string(answer)
    #(status, text)
  }
  let #(_, tools) =
    mcp("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")
  list.each(
    [
      "doc_list", "doc_get", "doc_create", "doc_write", "doc_edit", "doc_update",
      "doc_move", "doc_delete", "doc_search", "doc_trash_list",
      "doc_trash_restore", "doc_trash_purge", "asset_list", "asset_info",
      "asset_delete", "share_create", "share_list", "share_revoke", "export_doc",
      "export_workspace", "import_markdown", "import_zip",
    ],
    fn(name) {
      assert string.contains(tools, "\"name\":\"" <> name <> "\"") as name
    },
  )
  assert string.contains(tools, "\"old_text\":{\"type\":\"string\"}")
  let #(status, answer) =
    mcp(
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"doc_edit\",\"arguments\":{\"workspace_id\":\""
      <> api.ws
      <> "\",\"path\":\"loose-note.md\",\"edits\":[{\"old_text\":\"loose\",\"new_text\":\"tight\"}]}}}",
    )
  assert status == 200
  assert field(answer, ["result", "structuredContent", "doc", "content"])
    == "tight\n"
  let #(_, body) =
    call(api, api.reader, http.Get, "/doc?path=loose-note.md", [])
  assert field(body, ["doc", "content"]) == "tight\n"
  // A refusal through MCP carries the same details.
  let #(_, answer) =
    mcp(
      "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"doc_write\",\"arguments\":{\"workspace_id\":\""
      <> api.ws
      <> "\",\"path\":\"loose-note.md\",\"content\":\"x\",\"base_rev\":\"stale\"}}}",
    )
  assert string.contains(answer, "\"isError\":true")
  assert field(answer, [
      "result",
      "structuredContent",
      "details",
      "current_content",
    ])
    == "tight\n"
}
