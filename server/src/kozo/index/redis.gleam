//// A minimal RESP2 client over OTP `gen_tcp` / `ssl` (`kozo_redis_ffi`):
//// no Hex package, no C, so the single-file `beamc` binary carries it.  It
//// speaks to Redis, Valkey, Dragonfly and Upstash Redis (`rediss://`).
////
//// The client is one process holding one pipelined connection; a call
//// waits at most 5 s, a connection attempt at most 3 s (and never in a
//// caller), and a broken connection is made again with backoff.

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
/// (Upstash: `rediss://default:<password>@<name>.upstash.io:6379`).
pub fn parse_url(url: String) -> Result(Settings, String) {
  let bad = fn(why) { Error("KOZO_REDIS_URL: " <> why) }
  case uri.parse(url) {
    Error(_) -> bad("not a URL")
    Ok(u) -> {
      let tls = case u.scheme {
        Some("redis") -> Ok(False)
        Some("rediss") -> Ok(True)
        _ -> Error(Nil)
      }
      case tls, u.host {
        Error(_), _ -> bad("the scheme must be redis:// or rediss://")
        _, None | _, Some("") -> bad("no host")
        Ok(tls), Some(host) -> {
          let #(user, password) = case u.userinfo {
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
          let db = case string.drop_start(u.path, 1) {
            "" -> Ok(0)
            n -> int.parse(n) |> result.replace_error(Nil)
          }
          case db {
            Error(_) -> bad("the path must be a database number")
            Ok(db) ->
              Ok(Settings(
                host: string.replace(string.replace(host, "[", ""), "]", ""),
                port: option.unwrap(u.port, 6379),
                tls:,
                user:,
                password:,
                db:,
              ))
          }
        }
      }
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

/// Start the client; it connects in the background, so a server that is
/// down does not stop Kozo from starting.
@external(erlang, "kozo_redis_ffi", "start")
pub fn start(settings: Settings) -> Result(Client, String)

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

/// One command whose effect must not be lost (an idempotent script: a
/// lock's release).  When it cannot be answered now, or Redis answers it an
/// error, the client keeps it and sends it again (first on each new
/// connection, and each second while connected) until it is answered
/// without an error or `deadline_ms` (`erlang:monotonic_time`, ms) has
/// passed.  The answer is the first try's.
@external(erlang, "kozo_redis_ffi", "settle")
pub fn settle(
  client: Client,
  args: List(String),
  deadline_ms: Int,
) -> Result(Reply, String)

/// A build of `workspace` was cut off with Redis: once Redis is reachable
/// again its `state` is deleted, and its `cooldown` too (at most once a
/// minute), so it is built again on its next use.
@external(erlang, "kozo_redis_ffi", "taint")
pub fn taint(client: Client, workspace: String) -> Nil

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
