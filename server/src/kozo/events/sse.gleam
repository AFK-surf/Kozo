//// Server-sent events: the wire format, and the long-lived response that
//// carries a hub's events to one client.

import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/events/event
import kozo/events/hub.{type Delivery, type Hub}
import mist

/// A comment line: keeps proxies from closing an idle stream, and tells the
/// server when the client has gone.
pub const keepalive = ": keepalive\n\n"

pub const default_keepalive_ms = 15_000

/// One event as it goes over the wire.
pub fn frame(delivery: Delivery) -> String {
  "id: "
  <> delivery.id
  <> "\nevent: "
  <> event.name(delivery.event)
  // JSON has no raw line break, so the payload is always one data line.
  <> "\ndata: "
  <> json.to_string(event.to_json(delivery.event))
  <> "\n\n"
}

/// The id the client says it saw last: the `Last-Event-ID` header a browser
/// sends when it reconnects, or a `last_event_id` query parameter.
pub fn last_event_id(req: Request(body)) -> Option(String) {
  let from_query =
    request.get_query(req)
    |> option.from_result
    |> option.unwrap([])
    |> list.key_find("last_event_id")
  case request.get_header(req, "last-event-id"), from_query {
    Ok(id), _ | _, Ok(id) ->
      case string.trim(id) {
        "" -> None
        id -> Some(id)
      }
    _, _ -> None
  }
}

type Message {
  Deliver(Delivery)
  Tick
}

type State {
  State(self: Subject(Message), keepalive_ms: Int)
}

/// Answer `req` with the hub's events until the client goes away.  The caller
/// has already decided that this client may read the workspace.
pub fn stream(
  req: Request(mist.Connection),
  hub: Hub,
  keepalive_ms: Int,
) -> Response(mist.ResponseData) {
  let seen = last_event_id(req)
  let headers =
    response.new(200)
    |> response.set_header("content-type", "text/event-stream")
    |> response.set_header("cache-control", "no-cache, no-transform")
    |> response.set_header("x-accel-buffering", "no")
  mist.chunked(
    request: req,
    response: headers,
    init: fn(self) {
      // In the process that owns the socket from here on.
      hub.subscribe(
        hub,
        process.self(),
        fn(d) { process.send(self, Deliver(d)) },
        seen,
      )
      process.send(self, Tick)
      State(self:, keepalive_ms:)
    },
    loop: fn(state: State, message, connection) {
      let sent = case message {
        Deliver(delivery) ->
          mist.send_chunk(connection, <<frame(delivery):utf8>>)
        Tick -> {
          process.send_after(state.self, state.keepalive_ms, Tick)
          mist.send_chunk(connection, <<keepalive:utf8>>)
        }
      }
      case sent {
        Ok(_) -> mist.ChunkContinue(state)
        // The client closed: stopping ends the subscription with us.
        Error(_) -> mist.ChunkStop
      }
    },
  )
}
