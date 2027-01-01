//// Server-sent events: the wire format, and the long-lived response that
//// carries a hub's events to one client.  Each transport runs the stream
//// (`kozo/http/mist_adapter`, `kozo_workers/ingress`): it subscribes its
//// connection's process with the supplied subscription, sends `frame` per delivery and
//// `keepalive` every `keepalive_ms`, until expiry or disconnect.

import gleam/http/request.{type Request}
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/events/event
import kozo/events/hub.{type Delivery}
import kozo/http/transport.{type Reply, type Subscribe}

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

/// The response that carries a hub's events to one client until expiry.  The caller has already decided that this client may read the
/// workspace; the transport runs the stream (`transport.Events`).
pub fn stream(
  req: Request(body),
  subscribe: Subscribe,
  keepalive_ms: Int,
  expires_at_ms: Int,
) -> Reply {
  response.new(200)
  |> response.set_header("content-type", "text/event-stream")
  |> response.set_header("cache-control", "no-cache, no-transform")
  |> response.set_header("x-accel-buffering", "no")
  |> response.set_body(transport.Events(
    subscribe,
    last_event_id(req),
    keepalive_ms,
    expires_at_ms,
  ))
}
