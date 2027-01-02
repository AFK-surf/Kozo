//// Track B end to end: the real router on a real socket, with a personal
//// access token, over a local-filesystem instance storage.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http
import gleam/http/request as http_request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/session
import kozo/auth/signing
import kozo/auth/tokens
import kozo/auth/upload
import kozo/doc/service
import kozo/http/mist_adapter
import kozo/http/router
import kozo/http/transport
import kozo/maintenance/upgrade
import kozo/media/asset
import kozo/media_fixtures as fx
import kozo/sim
import kozo/store/id
import kozo/store/model
import kozo/store/workspace_record
import kozo/support
import kozo/sync/digest
import kozo/sync/head
import kozo/sync/model as sync_model
import kozo/transfer_test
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
    owner_id: String,
    outsider_id: String,
  )
}

fn start() -> Api {
  let #(services, _) = support.with_index(support.services(), "redisearch")
  start_with(services)
}

fn start_with(services: context.Services) -> Api {
  let owner = support.ctx(services, support.sign_in(services, 1, "lin"))
  let other = support.ctx(services, support.sign_in(services, 2, "mei"))
  let assert Some(owner_user) = owner.user
  let assert Some(other_user) = other.user
  let assert Ok(ws) = workspace.create_sync(owner, "Paper", "api-fixture")
  let assert Ok(full) =
    tokens.create_once(owner, "agent", model.all_scopes, None, "api-agent")
  let assert Ok(read) =
    tokens.create_once(owner, "reader", [model.ScopeRead], None, "api-reader")
  let assert Ok(theirs) =
    tokens.create_once(other, "other", model.all_scopes, None, "api-other")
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
    owner_id: owner_user.id,
    outsider_id: other_user.id,
  )
}

// Each scenario makes several actual loopback requests and storage commits.
fn socket_test(run: fn() -> Nil) {
  #(atom.create("timeout"), 20, run)
}

pub fn single_creation_and_required_write_preconditions_over_http_test_() {
  socket_test(single_creation_and_required_write_preconditions_over_http)
}

fn single_creation_and_required_write_preconditions_over_http() {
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
    request(http.Post, "/api/v1/workspaces", api.token, [], body)
  assert old_status == 405
  let #(missing_id, _) =
    request(http.Post, "/api/v1/sync/workspaces", api.token, [], [
      #("name", json.string("Missing identity")),
    ])
  assert missing_id == 400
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
  assert status == 405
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
  let bytes = case method, body {
    http.Get, _ | http.Delete, [] -> <<>>
    _, _ -> <<json.to_string(json.object(body)):utf8>>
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

type Snapshot {
  Snapshot(
    cursor: sync_model.Cursor,
    members: Int,
    revision: Int,
    entries: List(Dynamic),
  )
}

fn snapshot(api: Api) -> Snapshot {
  let #(status, body) = call(api, api.reader, http.Post, "/sync/snapshot", [])
  assert status == 200 as body
  let decoder = {
    use cursor <- decode.field("snapshot", head.cursor_decoder())
    use members <- decode.field("members_rev", decode.int)
    use revision <- decode.field("workspace_revision", decode.int)
    use entries <- decode.field("entries", decode.list(decode.dynamic))
    decode.success(Snapshot(cursor, members, revision, entries))
  }
  let assert Ok(view) = json.parse(body, decoder)
  view
}

fn guard(view: Snapshot, key: String) -> List(#(String, json.Json)) {
  [
    #("idempotency_key", json.string(key)),
    #("cursor", head.cursor_json(view.cursor)),
    #("members_rev", json.int(view.members)),
  ]
}

fn destination(parent: option.Option(String)) -> #(String, json.Json) {
  #("parent_id", json.nullable(parent, json.string))
}

fn new_object(
  view: Snapshot,
  id: String,
  parent: option.Option(String),
) -> json.Json {
  json.object([
    #("object_id", json.string(id)),
    destination(parent),
    ..guard(view, id)
  ])
}

fn existing_object(
  view: Snapshot,
  key: String,
  id: String,
) -> List(#(String, json.Json)) {
  let assert Ok(entry) =
    list.find(view.entries, fn(entry) {
      decode.run(entry, decode.at(["object_id"], decode.string)) == Ok(id)
    })
  let versions =
    list.map(
      ["generation", "location_rev", "content_rev", "tree_rev", "share_rev"],
      fn(name) {
        let assert Ok(value) = decode.run(entry, decode.at([name], decode.int))
        #(name, json.int(value))
      },
    )
  [#("object_id", json.string(id)), ..list.append(versions, guard(view, key))]
}

fn make_folder(api: Api, id: String, path: String) -> Nil {
  let #(status, body) =
    call(api, api.token, http.Post, "/folders", [
      #("path", json.string(path)),
      #("sync", new_object(snapshot(api), id, None)),
    ])
  assert status == 200 as body
}

fn stage_bytes(api: Api, id: String, kind: String, bytes: BitArray) -> Nil {
  let view = snapshot(api)
  let #(status, body) =
    call(api, api.token, http.Post, "/stages", [
      #("upload_id", json.string(id)),
      #("kind", json.string(kind)),
      #("sha256", json.string(service.rev_of(bytes))),
      #("size", json.int(bit_array.byte_size(bytes))),
      #("members_rev", json.int(view.members)),
    ])
  assert status == 200 as body
  let part = "/stages/" <> id <> "/parts/0"
  let #(status, _, _) =
    http_call(
      http.Put,
      api.base <> "/api/v1/workspaces/" <> api.ws <> part,
      [
        #("authorization", "Bearer " <> api.token),
        #("content-type", "application/octet-stream"),
      ],
      bytes,
    )
  assert status == 200
  let #(status, body) =
    call(api, api.token, http.Post, "/stages/" <> id <> "/seal", [])
  assert status == 200 as body
}

fn upload_asset(api: Api, id: String, ext: String, bytes: BitArray) -> String {
  let id = string.slice(service.rev_of(<<id:utf8>>), 0, 32)
  stage_bytes(api, id, "asset", bytes)
  let hash = service.rev_of(bytes)
  let view = snapshot(api)
  let operations = [
    sync_model.Operation(
      id,
      [],
      sync_model.PublishAsset(
        id,
        hash,
        ext,
        None,
        sync_model.Audience(view.members, 0),
      ),
    ),
  ]
  let assert Ok(operations_json) =
    bit_array.to_string(digest.encode(operations))
  let payload =
    json.to_string(
      json.object([
        #("replica_id", json.string(id)),
        #("batch_id", json.int(1)),
        #("cursor", head.cursor_json(view.cursor)),
        #("consumed", json.int(0)),
        #("digest", json.string(digest.digest(operations))),
      ]),
    )
  let body =
    string.drop_end(payload, 1) <> ",\"operations\":" <> operations_json <> "}"
  let #(status, _, answer) =
    http_call(
      http.Post,
      api.base <> "/api/v1/workspaces/" <> api.ws <> "/sync/push",
      [
        #("authorization", "Bearer " <> api.token),
        #("content-type", "application/json"),
      ],
      <<body:utf8>>,
    )
  let assert Ok(answer) = bit_array.to_string(answer)
  assert status == 200 as answer
  assert field(answer, ["status"]) == "committed" as answer
  hash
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

pub fn documents_over_rest_test_() {
  socket_test(documents_over_rest)
}

fn documents_over_rest() {
  let api = start()
  let s = json.string

  // Create, read, list.
  make_folder(api, "folder_notes", "notes")
  let #(status, body) =
    call(api, api.token, http.Post, "/docs", [
      #("sync", new_object(snapshot(api), "doc_ink", Some("folder_notes"))),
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
  let before = snapshot(api)
  let edit = fn(old, new) {
    call(api, api.token, http.Post, "/doc/edit", [
      #("path", s("notes/纸与墨.md")),
      #(
        "edits",
        json.preprocessed_array([
          json.object([#("old_text", s(old)), #("new_text", s(new))]),
        ]),
      ),
      #(
        "sync",
        json.object(existing_object(
          before,
          "edit-" <> support.unique(),
          "doc_ink",
        )),
      ),
    ])
  }
  let #(status, body) = edit("alpha", "x")
  assert status == 422 && field(body, ["code"]) == "edit_ambiguous"
  assert json.parse(body, decode.at(["details", "matches"], decode.int))
    == Ok(2)
  let #(status, body) = edit("nowhere", "x")
  assert status == 422 && field(body, ["code"]) == "edit_no_match"
  let #(status, body) = edit("alpha beta", "first")
  assert status == 200
  assert field(body, ["doc", "content"]) == "# 纸与墨\n\nfirst\nalpha gamma\n"

  // A stale content revision cannot overwrite the newer document.
  let write = fn(base) {
    call(api, api.token, http.Put, "/doc", [
      #("path", s("notes/纸与墨.md")),
      #("content", s("overwritten\n")),
      #(
        "sync",
        json.object(existing_object(
          base,
          "write-" <> support.unique(),
          "doc_ink",
        )),
      ),
    ])
  }
  let #(status, body) = write(before)
  assert status == 409 && field(body, ["code"]) == "document content changed"
  let #(status, live) = call(api, api.reader, http.Get, "/doc" <> query, [])
  assert status == 200
  assert field(live, ["doc", "content"]) == "# 纸与墨\n\nfirst\nalpha gamma\n"
  let #(status, _) = write(snapshot(api))
  assert status == 200

  // Search the refreshed published index, then move, delete and restore.
  let #(status, body) = call(api, api.token, http.Post, "/index/rebuild", [])
  assert status == 200 as body
  let #(_, body) = call(api, api.reader, http.Get, "/search?q=OVERWRITTEN", [])
  assert string.contains(body, "\"path\":\"notes/纸与墨.md\"")
  assert string.contains(body, "\"count\":1")
  make_folder(api, "folder_archive", "archive")
  let #(status, body) =
    call(api, api.token, http.Post, "/doc/move", [
      #("from", s("notes/纸与墨.md")),
      #("to", s("archive/ink.md")),
      #(
        "sync",
        json.object([
          destination(Some("folder_archive")),
          ..existing_object(snapshot(api), "move-ink", "doc_ink")
        ]),
      ),
    ])
  assert status == 200 && field(body, ["to"]) == "archive/ink.md"
  let #(status, body) =
    call(api, api.token, http.Delete, "/doc?path=archive/ink.md", [
      #(
        "sync",
        json.object(existing_object(snapshot(api), "trash-ink", "doc_ink")),
      ),
    ])
  assert status == 200
  let name = field(body, ["trashed", "name"])
  let #(status, _) =
    call(api, api.reader, http.Get, "/doc?path=archive/ink.md", [])
  assert status == 404
  let #(_, body) = call(api, api.reader, http.Get, "/trash", [])
  assert string.contains(body, "\"original_path\":\"archive/ink.md\"")
  let #(status, body) =
    call(api, api.token, http.Post, "/trash/restore", [
      #("name", s(name)),
      #(
        "sync",
        json.object([
          destination(Some("folder_archive")),
          ..existing_object(snapshot(api), "restore-ink", "doc_ink")
        ]),
      ),
    ])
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

pub fn media_shares_and_events_over_http_test_() {
  socket_test(media_shares_and_events_over_http)
}

fn media_shares_and_events_over_http() {
  let api = start_with(support.services())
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

  let #(status, body) =
    call(api, api.token, http.Post, "/stages", [
      #("upload_id", s("00000000000000000000000000000000")),
      #("kind", s("asset")),
      #("sha256", s(string.repeat("0", 64))),
      #("size", json.int(99_999_999_999)),
      #("members_rev", json.int(snapshot(api).members)),
    ])
  assert status == 413 as body

  // Stage and publish; the original comes back through the Range route.
  let png = fx.decode(fx.png_37x21)
  let hash = upload_asset(api, "upload_png", "png", png)
  let path = asset.path_of(hash, "png")
  assert hash == service.rev_of(png)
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
  let #(status, _) =
    call(api, api.reader, http.Post, "/stages", [
      #("upload_id", s("forbidden-upload")),
    ])
  assert status == 403
  let #(status, _, _) = http_call(http.Put, assets, auth, png)
  assert status == 405
  let #(_, body) = call(api, api.reader, http.Get, "/assets", [])
  assert string.contains(body, "\"hash\":\"" <> hash <> "\",\"ext\":\"png\"")
  let #(_, body) =
    call(api, api.reader, http.Get, "/assets/" <> hash <> "/info", [])
  assert string.contains(body, "\"width\":37,\"height\":21")

  // A document that shows it; the listener hears of it.
  let #(status, _) =
    call(api, api.token, http.Put, "/doc", [
      #("path", s("shared.md")),
      #("sync", new_object(snapshot(api), "doc_shared", None)),
      #("content", s("# Shared\n\n![pic](" <> path <> ")\n")),
    ])
  assert status == 200
  let assert Ok(heard) =
    raw_read_until(listener, "event: workspace.changed", 3000)
  assert string.contains(heard, "event: workspace.changed")
  raw_close(listener)

  // In use: not deleted without force.
  let #(status, body) =
    call(api, api.token, http.Delete, "/assets/" <> hash, [
      #("sync", json.object(guard(snapshot(api), "remove-png"))),
    ])
  assert status == 409 && field(body, ["code"]) == "asset_in_use"

  // Share it: page, Markdown and the image, without credentials.
  let share = fn(path, nonce) {
    call(api, api.token, http.Post, "/shares", [
      #("path", s(path)),
      #(
        "sync",
        json.object([
          #("nonce", s(nonce)),
          ..existing_object(snapshot(api), nonce, "doc_shared")
        ]),
      ),
    ])
  }
  let #(status, body) = share("shared.md", "first-share-nonce-01")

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
  assert list.key_find(headers, "cache-control") == Ok("no-store")
  // Another asset of the workspace is not reachable through the share.
  let gif = fx.decode(fx.gif_5x9)
  let _ = upload_asset(api, "upload_gif", "gif", gif)
  let #(status, _, _) =
    http_call(
      http.Get,
      api.base <> "/s/" <> token <> "/assets/" <> service.rev_of(gif),
      [],
      <<>>,
    )
  assert status == 404

  // The share follows a move and ends with its revocation.
  make_folder(api, "folder_public", "public")
  let #(status, _) =
    call(api, api.token, http.Post, "/doc/move", [
      #("from", s("shared.md")),
      #("to", s("public/")),
      #(
        "sync",
        json.object([
          destination(Some("folder_public")),
          ..existing_object(snapshot(api), "move-shared", "doc_shared")
        ]),
      ),
    ])
  assert status == 200
  let #(_, body) = call(api, api.reader, http.Get, "/shares", [])
  assert string.contains(body, "\"path\":\"public/shared.md\"")
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 200
  let #(status, _) = call(api, api.reader, http.Delete, "/shares/" <> token, [])
  assert status == 403
  let #(status, _) =
    call(api, api.token, http.Delete, "/shares/" <> token, [
      #(
        "sync",
        json.object(existing_object(snapshot(api), "revoke-share", "doc_shared")),
      ),
    ])
  assert status == 200
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 404
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token <> ".md", [], <<>>)
  assert status == 404

  // A share of a workspace that is then deleted stops with it.
  let #(status, body) = share("public/shared.md", "second-share-nonce-01")
  assert status == 200
  let token = field(body, ["share", "token"])
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 200
  let view = snapshot(api)
  let #(status, _) =
    call(api, api.token, http.Delete, "", [
      #(
        "sync",
        json.object([
          #("if_revision", json.int(view.revision)),
          ..guard(view, "delete-workspace")
        ]),
      ),
    ])
  assert status == 200
  let #(status, _, _) =
    http_call(http.Get, api.base <> "/s/" <> token, [], <<>>)
  assert status == 404
}

pub fn import_export_and_mcp_test_() {
  socket_test(import_export_and_mcp)
}

fn import_export_and_mcp() {
  let api = start_with(support.services())
  let s = json.string
  let png = fx.decode(fx.png_37x21)
  let assert Ok(archive) =
    transfer_test.fixture_zip([
      #("Trip/Report.md", <<"# Report\n\n![c](img/c.png)\n":utf8>>),
      #("Trip/img/c.png", png),
    ])
  make_folder(api, "folder_in", "in")
  stage_bytes(api, "00000000000000000000000000000001", "zip", archive)
  let #(status, prepared) =
    call(api, api.token, http.Post, "/import/prepare", [
      #("upload_id", s("00000000000000000000000000000001")),
      #("name", s("trip.zip")),
    ])
  assert status == 200 as prepared
  let manifest =
    json.object(
      list.map(["upload_id", "key", "sha256"], fn(name) {
        #(name, s(field(prepared, ["manifest", name])))
      }),
    )
  let #(status, body) =
    call(api, api.token, http.Post, "/import/zip", [
      #(
        "sync",
        json.object([
          #("manifest", manifest),
          destination(Some("folder_in")),
          ..guard(snapshot(api), "publish-trip")
        ]),
      ),
    ])
  assert status == 200 as body
  assert body
    == "{\"docs\":[\"in/Trip/Report.md\"],\"assets\":1,\"warnings\":[]}"
  stage_bytes(api, "00000000000000000000000000000002", "zip", <<"junk":utf8>>)
  let #(status, body) =
    call(api, api.token, http.Post, "/import/prepare", [
      #("upload_id", s("00000000000000000000000000000002")),
      #("name", s("bad.zip")),
    ])
  assert status == 400 && string.contains(body, "Invalid ZIP")
  let #(status, body) =
    call(api, api.token, http.Post, "/import/markdown", [
      #("name", s("Loose Note.md")),
      #("content", s("loose\n")),
      #("sync", new_object(snapshot(api), "doc_loose", None)),
    ])
  assert status == 200
  assert body == "{\"docs\":[\"loose-note.md\"],\"assets\":0,\"warnings\":[]}"

  let #(status, body) = call(api, api.reader, http.Get, "/export/workspace", [])
  assert status == 200 && field(body, ["scope"]) == "workspace"
  let fetch_export = fn(response) {
    let url = field(response, ["url"])
    let #(status, _, bytes) =
      http_call(
        http.Get,
        api.base <> url,
        [#("authorization", "Bearer " <> api.reader)],
        <<>>,
      )
    assert status == 200
    let assert Ok(files) = support.unzip(bytes, transfer_test.fixture_limits)
    files
  }
  let hash = service.rev_of(png)
  let asset_path = asset.path_of(hash, "png")
  let rewritten = "# Report\n\n![c](" <> asset_path <> ")\n"
  let files = fetch_export(body)
  assert list.key_find(files, "in/Trip/Report.md") == Ok(<<rewritten:utf8>>)
  assert list.key_find(files, "loose-note.md") == Ok(<<"loose\n":utf8>>)
  assert list.key_find(files, asset_path) == Ok(png)
  let #(status, body) =
    call(
      api,
      api.reader,
      http.Get,
      "/export/doc?path=in/Trip/Report.md&format=zip",
      [],
    )
  assert status == 200 && field(body, ["scope"]) == "document"
  let selected = fetch_export(body)
  assert list.key_find(selected, "in/Trip/Report.md") == Ok(<<rewritten:utf8>>)
  assert list.key_find(selected, asset_path) == Ok(png)
  let names =
    selected |> list.map(fn(member) { member.0 }) |> list.sort(string.compare)
  assert names == [".kozo-export.jsonl", asset_path, "in/Trip/Report.md"]
  let assert Ok(manifest) = list.key_find(selected, ".kozo-export.jsonl")
  let assert Ok(manifest) = bit_array.to_string(manifest)
  assert string.contains(manifest, "\"format\":\"kozo-export-v1\"")
  assert string.contains(manifest, "\"sha256\":\"" <> hash <> "\"")
  let #(status, body) =
    call(api, api.reader, http.Get, "/export/doc?path=loose-note.md", [])
  assert status == 200 && field(body, ["name"]) == "loose-note.md"
  assert bit_array.base64_decode(field(body, ["data_base64"]))
    == Ok(<<"loose\n":utf8>>)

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
      "doc_list", "doc_get", "doc_create_upload", "doc_write_upload", "doc_edit",
      "doc_update", "doc_move", "doc_delete", "doc_search", "doc_trash_list",
      "doc_trash_restore", "doc_trash_purge", "asset_list", "asset_upload",
      "asset_info", "asset_delete", "share_create", "share_list", "share_revoke",
      "export_doc", "export_workspace", "import_markdown_upload", "import_zip",
      "sync_push_upload", "sync_cancel",
    ],
    fn(name) {
      assert string.contains(tools, "\"name\":\"" <> name <> "\"") as name
    },
  )
  assert string.contains(tools, "\"old_text\":{\"type\":\"string\"}")
  let tool_call = fn(name, arguments) {
    mcp(
      json.to_string(
        json.object([
          #("jsonrpc", s("2.0")),
          #("id", json.int(2)),
          #("method", s("tools/call")),
          #(
            "params",
            json.object([
              #("name", s(name)),
              #(
                "arguments",
                json.object([#("workspace_id", s(api.ws)), ..arguments]),
              ),
            ]),
          ),
        ]),
      ),
    )
  }
  let before = snapshot(api)
  let #(status, answer) =
    tool_call("doc_edit", [
      #("path", s("loose-note.md")),
      #(
        "edits",
        json.preprocessed_array([
          json.object([#("old_text", s("loose")), #("new_text", s("tight"))]),
        ]),
      ),
      #("sync", json.object(existing_object(before, "mcp-edit", "doc_loose"))),
    ])
  assert status == 200
  assert field(answer, ["result", "structuredContent", "doc", "content"])
    == "tight\n"
  let #(_, body) =
    call(api, api.reader, http.Get, "/doc?path=loose-note.md", [])
  assert field(body, ["doc", "content"]) == "tight\n"

  list.each(
    ["doc_write", "doc_create", "import_markdown", "sync_push"],
    fn(name) {
      assert !string.contains(tools, "\"name\":\"" <> name <> "\"")
      let #(_, refused) = tool_call(name, [])
      assert string.contains(refused, "unknown tool")
    },
  )
  let upload = fn(name, arguments) {
    let #(_, reply) = tool_call(name, arguments)
    assert field(reply, ["result", "structuredContent", "method"]) == "PUT"
    let url = field(reply, ["result", "structuredContent", "url"])
    assert string.starts_with(
      url,
      "https://kozo.test/api/v1/mcp/upload?ticket=",
    )
    // The test site uses an ephemeral loopback port.
    api.base <> string.drop_start(url, string.length("https://kozo.test"))
  }
  let put = fn(url, bytes) {
    let #(status, _, body) = http_call(http.Put, url, [], bytes)
    let assert Ok(text) = bit_array.to_string(body)
    #(status, text)
  }
  let png = fx.decode(fx.png_37x21)
  let base = snapshot(api)
  let image =
    upload("asset_upload", [#("sync", json.object(guard(base, "mcp-image")))])
  assert put(image, <<"not an image">>).0 == 400
  let #(status, media) = put(image, png)
  assert status == 200 as media
  assert put(image, png) == #(200, media)
  assert put(image, <<png:bits, 0>>).0 == 409
  let assert Ok(cursor) =
    json.parse(media, decode.at(["cursor"], head.cursor_decoder()))
  assert cursor == snapshot(api).cursor && cursor.seq == base.cursor.seq + 1
  let hash = service.rev_of(png)
  let path = asset.path_of(hash, "png")
  assert field(media, ["path"]) == path
  assert field(media, ["markdown"]) == "![](" <> path <> ")"
  let #(status, _, image_bytes) =
    http_call(
      http.Get,
      api.base <> "/api/v1/workspaces/" <> api.ws <> "/assets/" <> hash,
      [#("authorization", "Bearer " <> api.reader)],
      <<>>,
    )
  assert status == 200 && image_bytes == png
  let stale =
    upload("doc_write_upload", [
      #("path", s("loose-note.md")),
      #("sync", json.object(existing_object(before, "mcp-stale", "doc_loose"))),
    ])
  let #(status, answer) = put(stale, <<"x">>)
  assert status == 409
  assert field(answer, ["code"]) == "document content changed"
  let #(_, answer) =
    tool_call("doc_write_upload", [#("path", s("loose-note.md"))])
  assert field(answer, ["result", "structuredContent", "code"])
    == "sync_precondition_required"

  let before = snapshot(api)
  let url =
    upload("doc_write_upload", [
      #("path", s("paper.md")),
      #("sync", new_object(before, "doc_upload", None)),
    ])
  let bytes = <<
    "# 纸\r\n\r\n周六出发。\r\n":utf8,
    field(media, ["markdown"]):utf8,
    "\r\n",
  >>
  let #(status, _) = put(url, <<255>>)
  assert status == 400
  assert snapshot(api).cursor == before.cursor
  let #(status, answer) = put(url <> "&path=elsewhere.md", bytes)
  assert status == 200
  assert field(answer, ["status"]) == "committed"
  assert !string.contains(answer, "周六")
  assert put(url, bytes) == #(200, answer)
  assert put(url, <<"changed">>).0 == 409
  assert snapshot(api).cursor.seq == before.cursor.seq + 1
  let #(status, body) =
    call(api, api.reader, http.Get, "/doc?path=paper.md", [])
  assert status == 200
  assert bit_array.from_string(field(body, ["doc", "content"])) == bytes
}

pub fn mcp_signed_uploads_test_() {
  socket_test(mcp_signed_uploads)
}

fn mcp_signed_uploads() {
  let services = support.services()
  let api = start_with(services)
  let second = support.services_on(services.storage, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 1, "lin")
  let cookie = #("cookie", "kozo_access=" <> pair.access)
  let bearer = fn(pat) { #("authorization", "Bearer " <> pat) }
  let pat = bearer(api.token)
  let s = json.string
  let tool = fn(auth: #(String, String), name, metadata) {
    let reply =
      sim.request(http.Post, "/mcp")
      |> sim.header(auth.0, auth.1)
      |> sim.json_body(
        json.object([
          #("jsonrpc", s("2.0")),
          #("id", json.int(3)),
          #("method", s("tools/call")),
          #(
            "params",
            json.object([
              #("name", s(name)),
              #(
                "arguments",
                json.object([#("workspace_id", s(api.ws)), ..metadata]),
              ),
            ]),
          ),
        ]),
      )
      |> router.handle(services)
    sim.read_body(reply)
  }
  let value = fn(reply, key) {
    field(reply, ["result", "structuredContent", key])
  }
  let issue = fn(auth, name, metadata) {
    let reply = tool(auth, name, metadata)
    let assert Ok(expires) =
      json.parse(
        reply,
        decode.at(["result", "structuredContent", "expires_at_ms"], decode.int),
      )
    assert expires > id.now_ms() && expires <= id.now_ms() + 300_000
    let url = value(reply, "url")
    string.drop_start(url, string.length(services.public_url))
  }
  let put = fn(path, bytes) {
    let reply =
      sim.request(http.Put, path)
      |> sim.bit_array_body(bytes)
      |> router.handle(second)
    #(reply.status, sim.read_body(reply))
  }
  let initial = snapshot(api)
  let image =
    issue(pat, "asset_upload", [
      #("sync", json.object(guard(initial, "limited"))),
    ])
  let limited = context.Services(..second, max_asset_bytes: 8)
  let too_large =
    sim.request(http.Put, image)
    |> sim.bit_array_body(fx.decode(fx.png_37x21))
    |> router.handle(limited)
  assert too_large.status == 413
  let create = [
    #("title", s("My Title")),
    #("sync", new_object(initial, "doc_title", None)),
  ]
  list.each(
    ["doc_create_upload", "doc_write_upload", "import_markdown_upload"],
    fn(name) {
      let refused = tool(pat, name, [#("content", json.null()), ..create])
      assert value(refused, "code") == "invalid_argument"
    },
  )
  let create_tool = "doc_create_upload"
  assert value(tool(bearer(api.reader), create_tool, create), "code")
    == "forbidden"
  assert value(tool(bearer(api.outsider), create_tool, create), "code")
    == "not_found"
  let oversized = [
    #("tags", json.array([string.repeat("a", 8000)], s)),
    ..create
  ]
  assert value(tool(pat, create_tool, oversized), "code") == "invalid_argument"
  let url = issue(cookie, create_tool, create)
  assert put(url <> "x", <<"bad">>).0 == 401
  assert put("/api/v1/mcp/upload?ticket=" <> pair.access, <<"bad">>).0 == 401
  let expired =
    signing.sign(
      services.keys,
      "mcp-upload-v1:{\"expires\":1,\"user\":\"u\",\"credential\":\"session:s\",\"operation\":\"doc.create\",\"args\":{}}",
    )
  assert result.is_error(upload.verify(services, expired))
  let limited = context.Services(..second, max_op_body_bytes: 3)
  let over_limit =
    sim.request(http.Put, url)
    |> sim.string_body("four")
    |> router.handle(limited)
  assert over_limit.status == 413
  let interrupted =
    sim.request(http.Put, url)
    |> http_request.set_body(fn(_) { Error(Nil) })
    |> router.handle(limited)
  assert interrupted.status == 400
  assert put(url, <<>>).0 == 200
  let #(_, doc) = call(api, api.reader, http.Get, "/doc?path=my-title.md", [])
  assert field(doc, ["doc", "content"]) == "# My Title\n"
  let assert Ok(_) = session.sign_out(services.control, pair.refresh)
  assert put(url, <<>>).0 == 401

  let imported =
    issue(pat, "import_markdown_upload", [
      #("name", s("File Import.md")),
      #("sync", new_object(snapshot(api), "doc_file", None)),
    ])
  assert put(imported, <<"# 中文\r\n":utf8>>).0 == 200
  let #(_, doc) =
    call(api, api.reader, http.Get, "/doc?path=file-import.md", [])
  assert field(doc, ["doc", "content"]) == "# 中文\r\n"

  let before = snapshot(api)
  let operations = [
    sync_model.Operation(
      "op_upload",
      [],
      sync_model.CreateDocument(
        "doc_batch",
        sync_model.Target("", 0),
        "batch.md",
        sync_model.Inline(<<"batch text">>),
        sync_model.Audience(before.members, 0),
      ),
    ),
  ]
  let batch = fn(replica) {
    [
      #("replica_id", s(replica)),
      #("batch_id", json.int(1)),
      #("consumed", json.int(0)),
      #("cursor", head.cursor_json(before.cursor)),
      #("digest", s(digest.digest(operations))),
    ]
  }
  list.each(["sync_push_upload", "sync_cancel"], fn(name) {
    list.each(
      [
        #("operations", json.preprocessed_array([])),
        #("cancel", json.bool(False)),
      ],
      fn(extra) {
        assert value(tool(pat, name, [extra, ..batch("reject")]), "code")
          == "invalid_argument"
      },
    )
  })
  let url = issue(pat, "sync_push_upload", batch("publish"))
  assert put(url, <<"{">>).0 == 400
  assert put(url, <<"[]">>).0 == 400
  let #(status, receipt) = put(url, digest.encode(operations))
  assert status == 200 && field(receipt, ["status"]) == "committed"
  assert !string.contains(receipt, "batch text")
  assert put(url, digest.encode(operations)) == #(200, receipt)
  assert snapshot(api).cursor.seq == before.cursor.seq + 1
  assert value(tool(pat, "sync_cancel", batch("cancel")), "status")
    == "cancelled"

  let revoke =
    issue(pat, create_tool, [
      #("title", s("Unpublished")),
      #("sync", new_object(snapshot(api), "doc_revoked", None)),
    ])
  let fresh = support.ctx(services, support.sign_in(services, 1, "lin"))
  let before = snapshot(api)
  let stream =
    issue(pat, "asset_upload", [#("sync", json.object(guard(before, "stream")))])
  let finish = fn(_) {
    let assert Ok(_) =
      tokens.revoke(fresh, model.token_id(id.sha256_hex(api.token)))
    Ok(transport.Done)
  }
  let denied =
    sim.request(http.Put, stream)
    |> http_request.set_body(fn(_) {
      Ok(transport.Chunk(fx.decode(fx.png_37x21), finish))
    })
    |> router.handle(second)
  assert denied.status == 401
  assert snapshot(api).cursor == before.cursor
  assert put(revoke, <<"forbidden">>).0 == 401
}

pub fn first_sync_access_authorizes_upgrade_and_owner_alone_reads_issues_test_() {
  socket_test(first_sync_access_authorizes_upgrade_and_owner_alone_reads_issues)
}

fn first_sync_access_authorizes_upgrade_and_owner_alone_reads_issues() {
  let services = support.services()
  let api = start_with(services)
  let old = legacy_workspace(services, api.owner_id, [])
  let source = context.workspace_storage(services.storage, old.id)
  let assert Ok(_) = source.mkdir_p("")
  let assert Ok(_) = source.write_atomic("original.md", <<"First open\r\n">>)
  let base = api.base <> "/api/v1/workspaces/" <> old.id
  let request_snapshot = fn(token) {
    http_call(
      http.Post,
      base <> "/sync/snapshot",
      [
        #("authorization", "Bearer " <> token),
        #("content-type", "application/json"),
      ],
      <<"{}">>,
    )
  }
  let #(status, _, _) = request_snapshot(api.outsider)
  assert status == 404
  assert workspace_record.read(services.control, old.id)
    == Ok(Some(workspace_record.Ordinary(old)))

  // httpc follows Retry-After, so read the original response on the socket.
  let socket =
    raw_open(
      api.port,
      "POST /api/v1/workspaces/"
        <> old.id
        <> "/sync/snapshot HTTP/1.1\r\nhost: localhost\r\nauthorization: Bearer "
        <> api.token
        <> "\r\ncontent-type: application/json\r\ncontent-length: 2\r\n\r\n{}",
    )
  let assert Ok(first) =
    raw_read_until(socket, "\"code\":\"workspace_upgrading\"", 3000)
  raw_close(socket)
  assert string.starts_with(first, "HTTP/1.1 503")
  assert string.contains(string.lowercase(first), "\r\nretry-after: 1\r\n")

  // A separate source fixture is advanced explicitly to avoid racing the
  // background worker when verifying the post-activation permission boundary.
  let issue_space =
    legacy_workspace(services, api.owner_id, [
      model.Membership(api.outsider_id, model.Admin, 1),
    ])
  let source = context.workspace_storage(services.storage, issue_space.id)
  let assert Ok(_) = source.mkdir_p("")
  let assert Ok(_) = source.write_atomic("nontext.md", <<255, 0, 193>>)
  finish_upgrade(services, issue_space.id, 8)
  let issue_api = Api(..api, ws: issue_space.id)
  let #(status, body) = call(issue_api, api.token, http.Get, "", [])
  assert status == 200 as body
  let issue_decoder = {
    use path <- decode.field("path", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(path, reason))
  }
  let assert Ok([#("nontext.md", reason)]) =
    json.parse(body, decode.at(["upgrade_issues"], decode.list(issue_decoder)))
  assert reason != ""
  let #(status, body) = call(issue_api, api.outsider, http.Get, "", [])
  assert status == 200
  assert field(body, ["workspace", "role"]) == "admin"
  assert !string.contains(body, "upgrade_issues")
  let #(status, body) = call(issue_api, "", http.Get, "", [])
  assert status == 401
  assert !string.contains(body, "nontext.md")
}

fn legacy_workspace(
  services: context.Services,
  owner: String,
  members: List(model.Membership),
) -> model.Workspace {
  let ws_id = id.new("ws")
  let ws =
    model.Workspace(
      ws_id,
      "Legacy",
      owner,
      1,
      [model.Membership(owner, model.Owner, 1), ..members],
      [],
    )
  let assert Ok(_) = services.storage.mkdir_p(".kozo/workspaces")
  let bytes = json.to_string(model.workspace_to_json(ws))
  let assert Ok(_) =
    services.storage.write_atomic(model.workspace_path(ws_id), <<bytes:utf8>>)
  ws
}

fn finish_upgrade(
  services: context.Services,
  ws_id: String,
  remaining: Int,
) -> Nil {
  case remaining {
    0 -> panic as "upgrade did not finish for the one-file fixture"
    _ -> {
      let assert Ok(progress) = upgrade.advance(services.control, ws_id)
      case progress {
        upgrade.Ready(_) -> Nil
        upgrade.Pending -> finish_upgrade(services, ws_id, remaining - 1)
      }
    }
  }
}
