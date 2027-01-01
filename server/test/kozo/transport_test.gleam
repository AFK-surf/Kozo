//// The native transport (`kozo/http/mist_adapter`) over real sockets: the
//// answers the server gave when the router ran on `wisp`, locked down now that
//// the router is transport-neutral.  The Workers transport is held to the same
//// list by scripts/smoke-workers.sh.

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http.{Get, Head, Post}
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string
import kozo/app
import kozo/auth/context
import kozo/config
import kozo/http/mist_adapter
import kozo/http/router
import kozo/http/transport
import kozo/sim as simulate
import kozo/storage/local_fs
import kozo/support
import kozo/workspace/workspace
import mist

@external(erlang, "kozo_media_test_ffi", "http")
fn http_call(
  method: http.Method,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> #(Int, List(#(String, String)), BitArray)

fn services() -> context.Services {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  let assert Ok(services) =
    app.services(
      storage,
      config.Config(
        ..config.load(),
        public_url: "https://kozo.test",
        github_client_id: "",
        password: Some("correct horse"),
        max_op_body_bytes: 64,
      ),
    )
  services
}

fn listen(handler) -> String {
  let port_inbox = process.new_subject()
  let assert Ok(_) =
    mist.new(handler)
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(port_inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(port_inbox, 2000)
  "http://127.0.0.1:" <> int.to_string(port)
}

fn server(services: context.Services) -> String {
  listen(mist_adapter.serve(_, services))
}

fn text(body: BitArray) -> String {
  let assert Ok(t) = bit_array.to_string(body)
  t
}

pub fn healthz_and_head_test() {
  let base = server(services())
  let #(status, headers, body) = http_call(Get, base <> "/healthz", [], <<>>)
  assert status == 200
  assert text(body) == "ok"
  assert list.key_find(headers, "content-type") == Ok("text/plain")
  // HEAD answers what GET does, without the body.
  let #(status, headers, body) = http_call(Head, base <> "/healthz", [], <<>>)
  assert status == 200 && body == <<>>
  assert list.key_find(headers, "content-type") == Ok("text/plain")
  assert list.key_find(headers, "content-length") == Ok("2")
  let #(_, _, document) =
    http_call(Get, base <> "/api/v1/openapi.json", [], <<>>)
  let #(status, headers, body) =
    http_call(Head, base <> "/api/v1/openapi.json", [], <<>>)
  assert status == 200 && body == <<>>
  assert list.key_find(headers, "content-length")
    == Ok(int.to_string(bit_array.byte_size(document)))
  let #(status, _, body) = http_call(Head, base <> "/w/notes", [], <<>>)
  assert status == 200 && body == <<>>
  // A route without GET is 405 to HEAD too; no route is 404.
  let #(status, headers, _) = http_call(Head, base <> "/mcp", [], <<>>)
  assert status == 405
  assert list.key_find(headers, "allow") == Ok("POST")
  let #(status, headers, _) = http_call(Post, base <> "/healthz", [], <<>>)
  assert status == 405
  assert list.key_find(headers, "allow") == Ok("GET, HEAD")
  let #(status, _, body) = http_call(Head, base <> "/api/v1/nope", [], <<>>)
  assert status == 404 && body == <<>>
}

pub fn body_limits_and_utf8_test() {
  let base = server(services())
  // Over KOZO_MAX_OP_BODY_BYTES (64 here): 413 before any operation runs.
  let big =
    json.to_string(
      json.object([#("name", json.string(string.repeat("x", 100)))]),
    )
  let #(status, _, body) =
    http_call(
      Post,
      base <> "/api/v1/sync/workspaces",
      [#("content-type", "application/json")],
      <<big:utf8>>,
    )
  assert status == 413
  assert text(body) == "Content too large"
  // Bytes that are not UTF-8: 400.
  let #(status, _, body) =
    http_call(Post, base <> "/mcp", [#("content-type", "application/json")], <<
      255,
      254,
    >>)
  assert status == 400
  assert text(body) == "Bad request: Invalid UTF-8"
}

pub fn a_crash_answers_500_test() {
  let base =
    listen(
      mist_adapter.handler(fn(_) {
        let crash = fn() -> transport.Reply { panic as "boom" }
        crash()
      }),
    )
  let #(status, headers, body) = http_call(Get, base <> "/x", [], <<>>)
  assert status == 500
  assert text(body) == "Internal server error"
  assert list.key_find(headers, "content-type") == Ok("text/plain")
}

pub fn both_cookies_arrive_in_order_test() {
  let s = services()
  let base = server(s)
  let body =
    json.to_string(json.object([#("password", json.string("correct horse"))]))
  let #(status, headers, _) =
    http_call(
      Post,
      base <> "/auth/password",
      [#("content-type", "application/json")],
      <<body:utf8>>,
    )
  assert status == 200
  let cookies =
    list.filter_map(headers, fn(h) {
      case h.0 {
        "set-cookie" -> Ok(h.1)
        _ -> Error(Nil)
      }
    })
  // The router's order, refresh then access, kept by the transport.
  let routed =
    simulate.request(Post, "/auth/password")
    |> simulate.string_body(body)
    |> router.handle(s)
  let routed_names =
    list.filter_map(routed.headers, fn(h) {
      case h.0 {
        "set-cookie" -> Ok(cookie_name(h.1))
        _ -> Error(Nil)
      }
    })
  assert list.map(cookies, cookie_name) == ["kozo_refresh", "kozo_access"]
  assert routed_names == ["kozo_refresh", "kozo_access"]
  let assert [refresh, access] = cookies
  assert string.contains(refresh, "Path=/auth; HttpOnly; Secure; SameSite=Lax")
  assert string.contains(access, "Path=/; HttpOnly; Secure; SameSite=Lax")
}

fn cookie_name(c: String) -> String {
  let assert Ok(#(name, _)) = string.split_once(c, "=")
  name
}

pub fn empty_download_checks_the_reader_without_sending_data_test() {
  let read = fn(offset, length) {
    assert #(offset, length) == #(0, 0)
    Ok(<<>>)
  }
  let send = fn(_) { panic as "an empty download has no data chunk" }
  assert mist_adapter.send_piece(read, 0, 0, send) == Ok(Nil)

  let denied = fn(_, _) { Error(Nil) }
  assert mist_adapter.send_piece(denied, 0, 0, send) == Error(Nil)
}

pub fn download_piece_requires_the_requested_byte_count_test() {
  let send = fn(_) { panic as "an incomplete read has no data chunk" }
  list.each([<<>>, <<1>>, <<1, 2, 3>>], fn(bytes) {
    let read = fn(_, _) { Ok(bytes) }
    assert mist_adapter.send_piece(read, 0, 2, send) == Error(Nil)
  })
}

pub fn range_206_and_416_test() {
  let s = services()
  let pair = support.sign_in(s, 7, "lin")
  let owner = support.ctx(s, pair)
  let assert Ok(ws) = workspace.create_sync(owner, "Paper", "transport-range")
  let base = server(s)
  let auth = [#("cookie", "kozo_access=" <> pair.access)]
  let movie =
    bit_array.concat([
      <<24:size(32), "ftypisom":utf8, 512:size(32), "isomiso2":utf8>>,
      <<0:size(80_000)>>,
    ])
  let hash = support.publish_asset(owner, ws.id, "mp4", movie)
  let size = bit_array.byte_size(movie)
  let url = base <> "/api/v1/workspaces/" <> ws.id <> "/assets/" <> hash
  let #(status, headers, body) =
    http_call(Get, url, [#("range", "bytes=4-11"), ..auth], <<>>)
  assert status == 206
  assert body == <<"ftypisom":utf8>>
  assert list.key_find(headers, "content-range")
    == Ok("bytes 4-11/" <> int.to_string(size))
  let #(status, headers, _) =
    http_call(Get, url, [#("range", "bytes=999999-"), ..auth], <<>>)
  assert status == 416
  assert list.key_find(headers, "content-range")
    == Ok("bytes */" <> int.to_string(size))
  let #(status, headers, body) = http_call(Get, url, auth, <<>>)
  assert status == 200 && body == movie
  let assert Ok(etag) = list.key_find(headers, "etag")
  // HEAD: the file's length without its bytes, a 304 without a length, the
  // event stream's headers without the stream.
  let #(status, headers, body) = http_call(Head, url, auth, <<>>)
  assert status == 200 && body == <<>>
  assert list.key_find(headers, "content-length") == Ok(int.to_string(size))
  let #(status, headers, body) =
    http_call(Head, url, [#("if-none-match", etag), ..auth], <<>>)
  assert status == 304 && body == <<>>
  assert list.key_find(headers, "content-length") == Error(Nil)
  let #(status, headers, body) =
    http_call(
      Head,
      base <> "/api/v1/workspaces/" <> ws.id <> "/events",
      auth,
      <<>>,
    )
  assert status == 200 && body == <<>>
  assert list.key_find(headers, "content-type") == Ok("text/event-stream")
}

@external(erlang, "kozo_media_test_ffi", "head_only")
fn head_only(port: Int, head: String) -> String

/// Reject a stage part with no valid reservation before asking for its body.
pub fn expect_continue_refused_without_continue_test() {
  let s = services()
  let pair = support.sign_in(s, 7, "lin")
  let assert Ok(ws) =
    workspace.create_sync(support.ctx(s, pair), "Paper", "transport-refusal")
  let base = server(s)
  let assert Ok(#(_, port)) = string.split_once(base, "127.0.0.1:")
  let assert Ok(port) = int.parse(port)
  let line =
    head_only(
      port,
      "PUT /api/v1/workspaces/"
        <> ws.id
        <> "/stages/00000000000000000000000000000001/parts/0 HTTP/1.1\r\n"
        <> "host: 127.0.0.1\r\ncookie: kozo_access="
        <> pair.access
        <> "\r\n"
        <> "content-type: video/mp4\r\nexpect: 100-continue\r\n"
        <> "content-length: 99999999999\r\n\r\n",
    )
  assert line == "HTTP/1.1 404 Not Found" as line
}

/// `transport.read_all`: the limit counts every byte, whatever the pieces.
pub fn read_all_limit_test() {
  let reader = fn(chunks: List(BitArray)) {
    list.fold_right(chunks, transport.no_body(), fn(next, chunk) {
      fn(_) { Ok(transport.Chunk(chunk, next)) }
    })
  }
  assert transport.read_all(reader([<<1, 2>>, <<3>>]), 3) == Ok(<<1, 2, 3>>)
  assert transport.read_all(reader([<<1, 2>>, <<3>>]), 2)
    == Error(transport.Unreadable)
  assert transport.read_all(fn(_) { Error(Nil) }, 10)
    == Error(transport.Unreadable)
  let _ = response.new(200) |> response.set_body(bytes_tree.new())
  Nil
}
