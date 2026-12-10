//// A minimal RESP2 client over OTP `gen_tcp` / `ssl` (`kozo_redis_ffi`):
//// no Hex package, no C, so the single-file `beamc` binary carries it.  It
//// speaks to Redis, Valkey, Dragonfly and Upstash Redis (`rediss://`).
////
//// The client is one process holding one pipelined connection; a call
//// waits at most 5 s, a connection attempt at most 3 s (and never in a
//// caller), and a broken connection is made again with backoff.

import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

pub type Reply {
  Simple(String)
  Bulk(String)
  Integer(Int)
  Array(List(Reply))
  Null
  RedisError(String)
}

/// Where the server is (`KOZO_REDIS_URL`).
pub type Settings {
  Settings(
    host: String,
    port: Int,
    tls: Bool,
    user: Option(String),
    password: Option(String),
    db: Int,
  )
}

pub type Client

/// `redis://[user:password@]host[:port][/db]`, or `rediss://` for TLS
/// (Upstash: `rediss://default:<password>@<name>.upstash.io:6379`).  Read by
/// hand, not with `gleam/uri`: OTP's `uri_string` asks `inet` (kernel) about
/// an IP address, and the Workers build has no kernel.
pub fn parse_url(url: String) -> Result(Settings, String) {
  let bad = fn(why) { Error("KOZO_REDIS_URL: " <> why) }
  // What follows `?` or `#` (a host's options) says nothing Kozo uses.
  let url = case string.split_once(url, "#") {
    Ok(#(before, _)) -> before
    Error(_) -> url
  }
  let url = case string.split_once(url, "?") {
    Ok(#(before, _)) -> before
    Error(_) -> url
  }
  let #(scheme, rest) = case string.split_once(url, "://") {
    Ok(parts) -> parts
    Error(_) -> #("", url)
  }
  let tls = case string.lowercase(scheme) {
    "redis" -> Ok(False)
    "rediss" -> Ok(True)
    _ -> Error(Nil)
  }
  // The authority ends at the first `/`; the userinfo at its last `@`.
  let #(authority, path) = case string.split_once(rest, "/") {
    Ok(#(a, p)) -> #(a, p)
    Error(_) -> #(rest, "")
  }
  let #(userinfo, hostport) = case string.split(authority, "@") {
    [_] -> #(None, authority)
    parts -> {
      let assert [hostport, ..before] = list.reverse(parts)
      #(Some(string.join(list.reverse(before), "@")), hostport)
    }
  }
  let port_of = fn(p) {
    case p {
      "" -> Ok(6379)
      _ ->
        case int.parse(p) {
          Ok(n) if n >= 1 && n <= 65_535 -> Ok(n)
          _ -> Error(Nil)
        }
    }
  }
  let #(host, port) = case hostport {
    "[" <> v6 ->
      case string.split_once(v6, "]") {
        Ok(#(h, "")) -> #(h, Ok(6379))
        Ok(#(h, ":" <> p)) -> #(h, port_of(p))
        _ -> #("", Error(Nil))
      }
    _ ->
      case string.split_once(hostport, ":") {
        Ok(#(h, p)) -> #(h, port_of(p))
        Error(_) -> #(hostport, Ok(6379))
      }
  }
  // Host names in lower case, the form the Workers host's policy compares.
  let host = string.lowercase(host)
  let db = case path {
    "" -> Ok(0)
    n -> int.parse(n) |> result.replace_error(Nil)
  }
  case tls, host, port, db {
    Error(_), _, _, _ -> bad("the scheme must be redis:// or rediss://")
    _, "", _, _ -> bad("no host")
    _, _, Error(_), _ -> bad("the port must be a number from 1 to 65535")
    _, _, _, Error(_) -> bad("the path must be a database number")
    Ok(tls), host, Ok(port), Ok(db) -> {
      let #(user, password) = case userinfo {
        None -> #(None, None)
        Some(info) ->
          case string.split_once(info, ":") {
            Ok(#(user, password)) -> #(
              non_empty(decode(user)),
              non_empty(decode(password)),
            )
            Error(_) -> #(None, non_empty(decode(info)))
          }
      }
      Ok(Settings(host:, port:, tls:, user:, password:, db:))
    }
  }
}

fn decode(s: String) -> String {
  uri.percent_decode(s) |> result.unwrap(s)
}

fn non_empty(s: String) -> Option(String) {
  case s {
    "" -> None
    _ -> Some(s)
  }
}

/// Start the client, linked to the caller; it connects in the background,
/// so a server that is down does not stop Kozo from starting.
@external(erlang, "kozo_redis_ffi", "start")
pub fn start(settings: Settings) -> Result(Client, String)

/// `start` over another transport than OTP's `gen_tcp`/`ssl`: the module
/// (`kozo_redis_ffi` says what it exports), the Workers build's
/// `kozo_redis_wasm`.
@external(erlang, "kozo_redis_ffi", "start")
pub fn start_over(settings: Settings, transport: Atom) -> Result(Client, String)

@external(erlang, "kozo_redis_ffi", "stop")
pub fn stop(client: Client) -> Nil

/// Run commands in order on the connection and wait for their replies.
@external(erlang, "kozo_redis_ffi", "pipeline")
pub fn pipeline(
  client: Client,
  commands: List(List(String)),
) -> Result(List(Reply), String)

/// Send commands without waiting.  When they cannot be delivered, or one is
/// refused, the index of `workspace` is rebuilt on its next use.
@external(erlang, "kozo_redis_ffi", "send")
pub fn send(
  client: Client,
  workspace: String,
  commands: List(List(String)),
) -> Nil

/// Send commands without waiting, for something that may be lost (the
/// relay of live events): nothing is marked or redone when they are.
@external(erlang, "kozo_redis_ffi", "fire")
pub fn fire(client: Client, commands: List(List(String))) -> Nil

@external(erlang, "kozo_redis_ffi", "recall")
pub fn recall(client: Client, key: String) -> Result(String, Nil)

@external(erlang, "kozo_redis_ffi", "remember")
pub fn remember(client: Client, key: String, value: String) -> Nil

/// One command; a Redis error reply is an `Error` too.
pub fn command(client: Client, args: List(String)) -> Result(Reply, String) {
  use replies <- result.try(pipeline(client, [args]))
  case replies {
    [RedisError(why)] -> Error(why)
    [reply] -> Ok(reply)
    _ -> Error("no reply")
  }
}

/// Every reply of a pipeline, or the first error among them.
pub fn all_ok(
  replies: Result(List(Reply), String),
) -> Result(List(Reply), String) {
  use replies <- result.try(replies)
  case
    list.find_map(replies, fn(r) {
      case r {
        RedisError(why) -> Ok(why)
        _ -> Error(Nil)
      }
    })
  {
    Ok(why) -> Error(why)
    Error(_) -> Ok(replies)
  }
}

/// A bulk or simple string reply as text.
pub fn text(reply: Reply) -> Option(String) {
  case reply {
    Bulk(s) | Simple(s) -> Some(s)
    Integer(n) -> Some(int.to_string(n))
    _ -> None
  }
}
