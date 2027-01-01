//// The native server's transport: `mist` sockets carry the router's requests
//// and responses (`kozo/http/transport`).  A stored file goes out in 1 MiB
//// pieces, each read from storage only once the previous one is sent, and an
//// event stream runs in the process that owns the socket.

import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/context.{type Services}
import kozo/events/hub.{type Delivery}
import kozo/events/sse
import kozo/http/router
import kozo/http/transport.{type In, type Reader, type Reply}
import kozo/store/id
import logging
import mist.{type Connection, type ResponseData}

/// How much of a stored file is read and sent at a time.
pub const piece_bytes = 1_048_576

/// The server's entry point: the router over this connection.
pub fn serve(
  req: Request(Connection),
  services: Services,
) -> Response(ResponseData) {
  handler(router.handle(_, services))(req)
}

/// Any transport-neutral handler over `mist`; a crash is logged and answered
/// 500.
pub fn handler(
  handle: fn(In) -> Reply,
) -> fn(Request(Connection)) -> Response(ResponseData) {
  fn(req: Request(Connection)) {
    let reply =
      transport.rescue(fn() { handle(request.set_body(req, reader(req))) }, log)
    send(req, reply)
  }
}

fn log(text: String) -> Nil {
  logging.log(logging.Error, text)
}

/// The body, read only once the handler asks for it: `mist.stream` answers
/// `Expect: 100-continue`, which a request refused before its body is read (too
/// large, not signed in) must never get.
fn reader(req: Request(Connection)) -> Reader {
  fn(size) {
    case mist.stream(req) {
      // The body cannot be read (a failed `100 Continue`): reading it fails,
      // as the upload route always answered (400), not an empty body.
      Error(_) -> Error(Nil)
      Ok(consume) -> wrap(consume)(size)
    }
  }
}

fn wrap(consume: fn(Int) -> Result(mist.Chunk, mist.ReadError)) -> Reader {
  fn(size) {
    case consume(size) {
      Error(_) -> Error(Nil)
      Ok(mist.Done) -> Ok(transport.Done)
      Ok(mist.Chunk(data:, consume:)) ->
        Ok(transport.Chunk(data, wrap(consume)))
    }
  }
}

fn send(req: Request(Connection), reply: Reply) -> Response(ResponseData) {
  case reply.body {
    transport.Bytes(tree) -> response.set_body(reply, mist.Bytes(tree))
    transport.Pieces(size:, read:) ->
      pieces(req, response.set_body(reply, Nil), size, read)
    transport.Events(subscribe:, last_event_id:, keepalive_ms:, expires_at_ms:) ->
      events(
        req,
        response.set_body(reply, Nil),
        subscribe,
        last_event_id,
        keepalive_ms,
        expires_at_ms,
      )
  }
}

fn chunked(
  req: Request(Connection),
  head: Response(Nil),
  init: fn(Subject(message)) -> state,
  loop: fn(state, message, Connection) -> mist.ChunkNext(state),
) -> Response(ResponseData) {
  let owner = process.self()
  mist.chunked(
    request: req,
    response: response.set_header(head, "connection", "close"),
    init: fn(self) { #(Some(owner), init(self)) },
    loop: fn(stream, message, connection) {
      let #(owner, state) = stream
      // Mist waits for init to return before transferring the socket, then the
      // request process exits. Wait on the first message before writing.
      case owner {
        Some(owner) ->
          process.new_selector()
          |> process.select_specific_monitor(process.monitor(owner), fn(_) {
            Nil
          })
          |> process.selector_receive_forever
        None -> Nil
      }
      case loop(state, message, connection) {
        mist.ChunkContinue(state) -> mist.ChunkContinue(#(None, state))
        mist.ChunkStop -> mist.ChunkStop
        mist.ChunkAbort(reason) -> mist.ChunkAbort(reason)
      }
    },
  )
}

fn pieces(
  req: Request(Connection),
  head: Response(Nil),
  size: Int,
  read: fn(Int, Int) -> Result(BitArray, Nil),
) -> Response(ResponseData) {
  chunked(
    req,
    head,
    fn(self) {
      process.send(self, 0)
      self
    },
    fn(self, offset, connection) {
      let length = int.clamp(size - offset, min: 0, max: piece_bytes)
      case send_piece(read, offset, length, mist.send_chunk(connection, _)) {
        Ok(_) if offset + length < size -> {
          process.send(self, offset + length)
          mist.ChunkContinue(self)
        }
        Ok(_) -> mist.ChunkStop
        // Storage failed or the client left: the stream just ends short.
        Error(_) -> mist.ChunkAbort("the download was cut off")
      }
    },
  )
}

/// Even an empty download must run its guarded read. Mist writes the
/// terminating chunk on ChunkStop, so only data goes to the sender here.
@internal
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

type Message {
  Deliver(Delivery)
  Tick
}

type State {
  State(self: Subject(Message), keepalive_ms: Int)
}

/// A hub's events to this client until it goes away.
fn events(
  req: Request(Connection),
  head: Response(Nil),
  subscribe: transport.Subscribe,
  seen: Option(String),
  keepalive_ms: Int,
  expires_at_ms: Int,
) -> Response(ResponseData) {
  chunked(
    req,
    head,
    fn(self) {
      subscribe(process.self(), fn(d) { process.send(self, Deliver(d)) }, seen)
      process.send(self, Tick)
      State(self:, keepalive_ms:)
    },
    fn(state: State, message, connection) {
      let remaining = expires_at_ms - id.now_ms()
      case remaining <= 0 {
        True -> mist.ChunkStop
        False -> {
          let sent = case message {
            Deliver(delivery) ->
              mist.send_chunk(connection, <<sse.frame(delivery):utf8>>)
            Tick -> {
              process.send_after(
                state.self,
                int.min(state.keepalive_ms, remaining),
                Tick,
              )
              mist.send_chunk(connection, <<sse.keepalive:utf8>>)
            }
          }
          case sent {
            Ok(_) -> mist.ChunkContinue(state)
            // The client closed: stopping ends the subscription with us.
            Error(_) -> mist.ChunkStop
          }
        }
      }
    },
  )
}
