//// A loopback RESP2 server for the index tests (`kozo_redis_mock`): Redis
//// strings, hashes, sorted and plain sets, and the full-text search of one
//// dialect (`upstash`, `redisearch`, or `plain` for none), with faults to
//// inject.

import gleam/option.{type Option}

pub type Mock

@external(erlang, "kozo_redis_mock", "start")
pub fn start(mode: String, password: Option(String)) -> Mock

/// `start`, on `port`.
@external(erlang, "kozo_redis_mock", "start")
pub fn start_on(mode: String, password: Option(String), port: Int) -> Mock

@external(erlang, "kozo_redis_mock", "port")
pub fn port(mock: Mock) -> Int

/// `none`, `down` (connections closed and refused), `failing` (every command
/// answers an error) or `stalled` (nothing is answered).
@external(erlang, "kozo_redis_mock", "set_fault")
pub fn set_fault(mock: Mock, fault: String) -> Nil

/// `FLUSHDB`, full-text indexes included.
/// The fault now (`none` once a `cut_before:` / `cut_after:` happened).
@external(erlang, "kozo_redis_mock", "fault")
pub fn fault(mock: Mock) -> String

@external(erlang, "kozo_redis_mock", "flush")
pub fn flush(mock: Mock) -> Nil

/// Every command name received so far, oldest first.
@external(erlang, "kozo_redis_mock", "commands")
pub fn commands(mock: Mock) -> List(String)

@external(erlang, "kozo_redis_mock", "keys")
pub fn keys(mock: Mock) -> List(String)

@external(erlang, "kozo_redis_mock", "stop")
pub fn stop(mock: Mock) -> Nil
