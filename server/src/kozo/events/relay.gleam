//// Live events between instances (native replicas, Workers objects) through
//// the optional Redis (`KOZO_REDIS_URL`): every event an instance publishes
//// is also added, without waiting, to one stream of the whole Redis; each
//// instance that has listeners reads the stream and gives its listeners what
//// the others published.  Nothing is resent or replayed: an event that
//// cannot be added, or that comes while an instance reads nothing, is one
//// its listeners miss (they read the document when they next open it, or
//// resync on reconnecting), never a write that waits or fails.

import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/events/event.{type Event}
import kozo/index/redis

/// The one stream: newest entries only (`MAXLEN ~`), read from the end.
pub const stream = "kozo:ev:v1"

const max_len = "10000"

/// How long a read waits for new entries: under the client's 5 s command
/// timeout, and how often a reader with no listeners left notices.
const block_ms = 3000

pub type Relay {
  Relay(
    /// Adds to the stream (the index's client: one connection for both).
    client: redis.Client,
    /// A second client, for the reader alone: a blocking read holds its
    /// connection.
    connect: fn() -> Result(redis.Client, String),
    /// This instance, so it does not give its listeners its own events twice.
    origin: String,
  )
}

pub fn new(
  client: redis.Client,
  connect: fn() -> Result(redis.Client, String),
) -> Relay {
  let origin =
    crypto.strong_random_bytes(8)
    |> bit_array.base16_encode
    |> string.lowercase
  Relay(client:, connect:, origin:)
}

/// Adds an event to the stream, without waiting.
pub fn publish(relay: Relay, workspace_id: String, event: Event) -> Nil {
  redis.fire(relay.client, [
    [
      "XADD",
      stream,
      "MAXLEN",
      "~",
      max_len,
      "*",
      "o",
      relay.origin,
      "w",
      workspace_id,
      "n",
      event.name(event),
      "d",
      json.to_string(event.to_json(event)),
    ],
  ])
}

/// Reads the stream from its end until `keep_going()` says there is no one
/// left to tell, giving `deliver` every event of the other instances.
/// Its connection is named `kozo-relay-<origin>` once it knows where it
/// starts (`CLIENT LIST`): anything added after that is read.  Run in a
/// process of its own; it ends its client.
pub fn read(
  relay: Relay,
  deliver: fn(String, Event) -> Nil,
  keep_going: fn() -> Bool,
) -> Nil {
  case relay.connect() {
    Error(_) -> Nil
    Ok(client) -> {
      case start(relay, client, keep_going) {
        Some(from) -> {
          follow(relay, client, from, deliver, keep_going, now_ms())
        }
        None -> Nil
      }
      redis.stop(client)
    }
  }
}

/// The id of the newest entry, once the client is connected (`0-0` for an
/// empty stream); `None` when there is no one left to tell first.
fn start(
  relay: Relay,
  client: redis.Client,
  keep_going: fn() -> Bool,
) -> Option(String) {
  // Named once its start is known: `CLIENT LIST` shows whose reader a
  // connection is, and that it reads.
  let first =
    redis.pipeline(client, [
      ["XREVRANGE", stream, "+", "-", "COUNT", "1"],
      ["CLIENT", "SETNAME", "kozo-relay-" <> relay.origin],
    ])
  case first {
    Ok([redis.Array([redis.Array([id, ..]), ..]), _]) ->
      Some(redis.text(id) |> option.unwrap("0-0"))
    Ok([redis.Array([]), _]) -> Some("0-0")
    _ ->
      case keep_going() {
        True -> {
          // Not connected yet, or Redis is away: the client reconnects.
          process.sleep(250)
          start(relay, client, keep_going)
        }
        False -> None
      }
  }
}

@external(erlang, "kozo_doc_ffi", "now_ms")
fn now_ms() -> Int

/// `asked`: when `keep_going` was last asked.  It is asked when nothing came
/// for a while, and at most every `block_ms` while entries keep coming (a
/// stream busy with other instances' workspaces keeps no reader alive).
fn follow(
  relay: Relay,
  client: redis.Client,
  from: String,
  deliver: fn(String, Event) -> Nil,
  keep_going: fn() -> Bool,
  asked: Int,
) -> Nil {
  let read =
    redis.command(client, [
      "XREAD",
      "COUNT",
      "100",
      "BLOCK",
      int.to_string(block_ms),
      "STREAMS",
      stream,
      from,
    ])
  case read {
    Ok(redis.Array([redis.Array([_, redis.Array(entries)]), ..])) -> {
      let last =
        list.fold(entries, from, fn(prev, e) { entry(relay, e, deliver, prev) })
      let now = now_ms()
      case now - asked < block_ms {
        True -> follow(relay, client, last, deliver, keep_going, asked)
        False ->
          case keep_going() {
            True -> follow(relay, client, last, deliver, keep_going, now)
            False -> Nil
          }
      }
    }
    // Nothing new for a while, or no connection: stop once no one listens.
    _ ->
      case keep_going() {
        True -> {
          case read {
            Error(_) -> process.sleep(250)
            _ -> Nil
          }
          follow(relay, client, from, deliver, keep_going, now_ms())
        }
        False -> Nil
      }
  }
}

/// Delivers one entry (`id`, `[field, value, ...]`) of another instance and
/// answers its id (`prev` for one it cannot read).
fn entry(
  relay: Relay,
  e: redis.Reply,
  deliver: fn(String, Event) -> Nil,
  prev: String,
) -> String {
  case e {
    redis.Array([id, redis.Array(fields)]) -> {
      let f = pairs(fields, [])
      let get = fn(k) { list.key_find(f, k) }
      let _ = {
        use origin <- result.try(get("o"))
        use ws <- result.try(get("w"))
        use name <- result.try(get("n"))
        use data <- result.try(get("d"))
        use ev <- result.map(event.from_json(name, data))
        case origin == relay.origin {
          True -> Nil
          False -> deliver(ws, ev)
        }
      }
      redis.text(id) |> option.unwrap(prev)
    }
    _ -> prev
  }
}

fn pairs(
  fields: List(redis.Reply),
  acc: List(#(String, String)),
) -> List(#(String, String)) {
  case fields {
    [k, v, ..rest] ->
      case redis.text(k), redis.text(v) {
        Some(k), Some(v) -> pairs(rest, [#(k, v), ..acc])
        _, _ -> pairs(rest, acc)
      }
    _ -> acc
  }
}
