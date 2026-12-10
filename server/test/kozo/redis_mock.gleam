//// A loopback RESP2 proxy for the index tests (`kozo_redis_mock`) in front
//// of the real Redis `KOZO_TEST_REDIS_URL` names: every command runs there;
//// the proxy has a password of its own, answers SELECT itself (database 0,
//// where Redis keeps search indexes), hides search in mode `plain`, and
//// injects faults.  That Redis must be one for tests alone: `flush` deletes
//// every `kozo:*` key in its database 0 and the search index.

import gleam/option.{type Option}

pub type Mock

@external(erlang, "kozo_redis_mock", "start")
pub fn start(mode: String, password: Option(String)) -> Mock

@external(erlang, "kozo_redis_mock", "port")
pub fn port(mock: Mock) -> Int

/// `none`, `down` (connections closed and refused), `failing` (every command
/// answers an error), `stalled` (nothing is answered), `garbage` (a reply
/// that is not RESP), `refuse:<text>` or `cut_after:<name>`.
@external(erlang, "kozo_redis_mock", "set_fault")
pub fn set_fault(mock: Mock, fault: String) -> Nil

/// The fault now (`none` once a `cut_after:` happened).
@external(erlang, "kozo_redis_mock", "fault")
pub fn fault(mock: Mock) -> String

/// Every `kozo:*` key of the real Redis and its search index deleted (Kozo's
/// state gone, as after a `FLUSHDB`).
@external(erlang, "kozo_redis_mock", "flush")
pub fn flush(mock: Mock) -> Nil

/// Every command name received so far, oldest first.
@external(erlang, "kozo_redis_mock", "commands")
pub fn commands(mock: Mock) -> List(String)

/// The real Redis's `kozo:*` keys.
@external(erlang, "kozo_redis_mock", "keys")
pub fn keys(mock: Mock) -> List(String)

@external(erlang, "kozo_redis_mock", "stop")
pub fn stop(mock: Mock) -> Nil
