//// What the router speaks, whatever carries the bytes: requests whose body is
//// read piece by piece, and responses whose body is whole, a stored file read
//// a piece at a time, or a workspace's event stream.  `kozo/http/mist_adapter`
//// carries them over the native server's sockets (`mist`), and
//// `kozo_workers/ingress` (workers/) over the Workers host (`beamc:ingress/1`); the
//// routes, credentials and operations exist once, in `kozo/http/router`.

import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/erlang/process.{type Pid}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/option.{type Option}
import gleam/result
import kozo/events/hub.{type Delivery}

/// The next piece of a request body.
pub type Read {
  Chunk(data: BitArray, next: Reader)
  Done
}

/// Reads at most about this many bytes of the body (a transport may hand back
/// less); `Error` when the body cannot be read (the client went away).
pub type Reader =
  fn(Int) -> Result(Read, Nil)

/// A request as the router sees it.
pub type In =
  Request(Reader)

/// A response body.
pub type Out {
  Bytes(BytesTree)
  /// A stored file of `size` bytes, sent in pieces read with
  /// `read(offset, length)` as the client takes them, so it is never held
  /// whole.  A transport chooses the piece size.
  Pieces(size: Int, read: fn(Int, Int) -> Result(BitArray, Nil))
  /// Server-sent events of a workspace until expiry or disconnect (`kozo/events/sse`).
  Events(
    subscribe: Subscribe,
    last_event_id: Option(String),
    keepalive_ms: Int,
    expires_at_ms: Int,
  )
}

/// Even an empty download must run its guarded read. Only the transport
/// ends the stream, after every read has returned exactly what was asked.
pub fn send_piece(
  read: fn(Int, Int) -> Result(BitArray, Nil),
  offset: Int,
  length: Int,
  send: fn(BitArray) -> Result(Nil, Nil),
) -> Result(Nil, Nil) {
  use bytes <- result.try(read(offset, length))
  case length, bit_array.byte_size(bytes) {
    0, 0 -> Ok(Nil)
    expected, actual if expected == actual -> send(bytes)
    _, _ -> Error(Nil)
  }
}

pub type Subscribe =
  fn(Pid, fn(Delivery) -> Nil, Option(String)) -> Nil

pub type Reply =
  Response(Out)

/// A body with nothing in it.
pub fn no_body() -> Reader {
  fn(_) { Ok(Done) }
}

/// How much is asked of a transport at a time when a body is read whole.
pub const read_chunk_bytes = 1_000_000

/// The default limit of a body read whole (what `wisp` used: 8,000,000).
pub const default_max_body_bytes = 8_000_000

pub type BodyError {
  TooLarge
  Unreadable
}

/// The whole body, if it is at most `max` bytes.
pub fn read_all(reader: Reader, max: Int) -> Result(BitArray, BodyError) {
  read_loop(reader, max, <<>>)
}

fn read_loop(
  reader: Reader,
  max: Int,
  acc: BitArray,
) -> Result(BitArray, BodyError) {
  case reader(read_chunk_bytes) {
    Error(Nil) -> Error(Unreadable)
    Ok(Done) -> Ok(acc)
    Ok(Chunk(data, next)) -> {
      let acc = bit_array.append(acc, data)
      case bit_array.byte_size(acc) > max {
        True -> Error(TooLarge)
        False -> read_loop(next, max, acc)
      }
    }
  }
}

/// Run `handler`; a crash is logged with `log` and answered 500, as `wisp`
/// did.  Only the work before the response is returned is covered: a
/// streamed body that fails just ends.
pub fn rescue(handler: fn() -> Reply, log: fn(String) -> Nil) -> Reply {
  case rescue_ffi(handler) {
    Ok(reply) -> reply
    Error(detail) -> {
      log(detail)
      response.new(500)
      |> response.set_header("content-type", "text/plain")
      |> response.set_body(
        Bytes(bytes_tree.from_string("Internal server error")),
      )
    }
  }
}

@external(erlang, "kozo_http_ffi", "rescue")
fn rescue_ffi(handler: fn() -> Reply) -> Result(Reply, String)
