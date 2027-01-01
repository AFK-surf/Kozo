//// The Workers transport: the host's requests (`beamc:ingress/1`) carry the
//// router's (`kozo/http/transport`), as `kozo/http/mist_adapter` does over
//// sockets natively.  A request body is read as the handler asks for it, so
//// an upload advances only as fast as storage takes it; a stored file goes out
//// in 256 KiB pieces, each read only once the client took the last; an event
//// stream runs in the request's process, which the host ends when the client
//// goes away.

import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/events/hub.{type Delivery}
import kozo/events/sse
import kozo/http/transport.{type In, type Reader, type Reply}
import kozo/store/id

/// A request of the host, as `beamc_wasm_ingress` gives it.
pub type HostRequest

/// How much of a stored file is read and sent at a time: four frames, and
/// the host's window.
pub const piece_bytes = 262_144

/// Serve `handle`: each request in a process of its own.
pub fn serve(handle: fn(In) -> Reply) -> Nil {
  serve_ffi(fn(host) { answer(host, handle) })
}

@external(erlang, "kozo_ingress_ffi", "serve")
fn serve_ffi(handle: fn(HostRequest) -> a) -> Nil

@external(erlang, "kozo_ingress_ffi", "request")
fn head_of(host: HostRequest) -> #(String, String, List(#(String, String)))

type HostRead {
  Chunk(BitArray)
  Done
}

@external(erlang, "kozo_ingress_ffi", "read_chunk")
fn read_chunk(host: HostRequest) -> Result(HostRead, Nil)

@external(erlang, "kozo_ingress_ffi", "reply")
fn reply(
  host: HostRequest,
  status: Int,
  headers: List(#(String, String)),
  body: bytes_tree.BytesTree,
) -> Result(Nil, Nil)

@external(erlang, "kozo_ingress_ffi", "stream_reply")
fn stream_reply(
  host: HostRequest,
  status: Int,
  headers: List(#(String, String)),
) -> Result(Nil, Nil)

@external(erlang, "kozo_ingress_ffi", "send")
fn send(host: HostRequest, data: BitArray) -> Result(Nil, Nil)

@external(erlang, "kozo_ingress_ffi", "finish")
fn finish(host: HostRequest) -> Result(Nil, Nil)

/// A line on the host's log.
@external(erlang, "kozo_ingress_ffi", "say")
pub fn say(text: String) -> Nil

fn answer(host: HostRequest, handle: fn(In) -> Reply) -> Nil {
  let out = case to_request(host) {
    Ok(req) ->
      transport.rescue(fn() { handle(request.set_body(req, body(host))) }, say)
    Error(Nil) ->
      response.new(400)
      |> response.set_header("content-type", "text/plain")
      |> response.set_body(
        transport.Bytes(bytes_tree.from_string("Bad request")),
      )
  }
  respond(host, out)
}

/// The request body, read from the host as the handler asks for it.
fn body(host: HostRequest) -> Reader {
  fn(_size) {
    case read_chunk(host) {
      Ok(Chunk(data)) -> Ok(transport.Chunk(data, body(host)))
      Ok(Done) -> Ok(transport.Done)
      Error(Nil) -> Error(Nil)
    }
  }
}

/// The host's absolute URL, split by hand: `uri_string` would validate an
/// IP-literal host with `inet`, which this build has not.  This is how it
/// stays: the kernel-less build has no `inet`, and beamc will not provide a
/// stand-in for it.  The router reads the path and the query only; the URL is
/// the host's own, already checked.
fn to_request(host: HostRequest) -> Result(Request(Nil), Nil) {
  let #(method, url, headers) = head_of(host)
  use #(scheme, rest) <- result.try(string.split_once(url, "://"))
  let #(authority, target) = case string.split_once(rest, "/") {
    Ok(#(authority, target)) -> #(authority, "/" <> target)
    Error(Nil) -> #(rest, "/")
  }
  let #(path, query) = case string.split_once(target, "?") {
    Ok(#(path, query)) -> #(path, Some(query))
    Error(Nil) -> #(target, None)
  }
  let #(hostname, port) = case string.split_once(authority, ":") {
    Ok(#(h, p)) -> #(h, int.parse(p) |> option.from_result)
    Error(Nil) -> #(authority, None)
  }
  Ok(request.Request(
    method: http.parse_method(method) |> result.unwrap(http.Other(method)),
    headers:,
    body: Nil,
    scheme: case scheme {
      "http" -> http.Http
      _ -> http.Https
    },
    host: hostname,
    port:,
    path:,
    query:,
  ))
}

fn respond(host: HostRequest, out: Reply) -> Nil {
  let _ = case out.body {
    transport.Bytes(tree) -> reply(host, out.status, out.headers, tree)
    transport.Pieces(size:, read:) -> {
      use _ <- result.try(stream_reply(host, out.status, out.headers))
      use _ <- result.try(pieces(host, 0, size, read))
      finish(host)
    }
    transport.Events(subscribe:, last_event_id:, keepalive_ms:, expires_at_ms:) -> {
      use _ <- result.try(stream_reply(host, out.status, out.headers))
      events(host, subscribe, last_event_id, keepalive_ms, expires_at_ms)
      finish(host)
    }
  }
  Nil
}

/// The file from `offset`; a failed read or a client that left ends it short.
fn pieces(
  host: HostRequest,
  offset: Int,
  size: Int,
  read: fn(Int, Int) -> Result(BitArray, Nil),
) -> Result(Nil, Nil) {
  case offset < size {
    False -> Ok(Nil)
    True -> {
      let length = int.min(piece_bytes, size - offset)
      use bytes <- result.try(read(offset, length))
      use _ <- result.try(send(host, bytes))
      pieces(host, offset + length, size, read)
    }
  }
}

type Message {
  Deliver(Delivery)
  Tick
}

/// The hub's events until the client goes away: the host then ends this
/// process, and the hub drops the subscription when it sees it go.
fn events(
  host: HostRequest,
  subscribe: transport.Subscribe,
  seen: Option(String),
  keepalive_ms: Int,
  expires_at_ms: Int,
) -> Nil {
  let inbox = process.new_subject()
  subscribe(
    process.self(),
    fn(d) { process.send(inbox, Deliver(d)) },
    seen,
  )
  process.send(inbox, Tick)
  event_loop(host, inbox, keepalive_ms, expires_at_ms)
}

fn event_loop(
  host: HostRequest,
  inbox: Subject(Message),
  keepalive_ms: Int,
  expires_at_ms: Int,
) {
  let message = process.receive_forever(inbox)
  let remaining = expires_at_ms - id.now_ms()
  let sent = case message, remaining > 0 {
    _, False -> Error(Nil)
    Deliver(delivery), True -> send(host, <<sse.frame(delivery):utf8>>)
    Tick, True -> {
      process.send_after(inbox, int.min(keepalive_ms, remaining), Tick)
      send(host, <<sse.keepalive:utf8>>)
    }
  }
  case sent {
    Ok(_) -> event_loop(host, inbox, keepalive_ms, expires_at_ms)
    Error(_) -> Nil
  }
}
