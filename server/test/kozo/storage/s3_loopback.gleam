//// A loopback S3 (`kozo_s3_loopback.erl`) for the tests:
//// in-memory objects, path-style, every request's SigV4 signature checked.

import gleam/option.{type Option, None}
import kozo/storage/port
import kozo/storage/s3
import kozo/storage/s3_sigv4

pub type Server

pub type Loopback {
  Loopback(port: Int, server: Server, bucket: String, cfg: s3.Config)
}

pub type Stats {
  Stats(
    objects: Int,
    /// Multipart uploads neither completed nor aborted.
    uploads: Int,
    requests: Int,
    bad_signatures: Int,
  )
}

pub const access_key = "AKIDLOOPBACKEXAMPLE"

pub const secret_key = "loopback/secret+KEY/EXAMPLEKEYEXAMPLEKEY"

/// A server for bucket `kozo-test` answering at most `page` keys per
/// listing page, and the `S3` configuration that reaches it under `prefix`
/// (path-style, region `auto` as R2, parts of `part_size` bytes, quick
/// retries).
pub fn start(prefix: String, page: Int, part_size: Int) -> Loopback {
  start_with(prefix, page, part_size, None)
}

pub fn start_with(
  prefix: String,
  page: Int,
  part_size: Int,
  token: Option(String),
) -> Loopback {
  let bucket = "kozo-test"
  let #(port, server) = start_ffi(bucket, access_key, secret_key, token, page)
  let cfg =
    s3.Config(
      bucket:,
      prefix:,
      endpoint: "http://127.0.0.1:" <> int_text(port),
      region: "auto",
      path_style: True,
      publication: port.ConditionalHead,
      credentials: s3_sigv4.Credentials(access_key, secret_key, token),
      part_size:,
      retries: 3,
      backoff_ms: 5,
    )
  Loopback(port:, server:, bucket:, cfg:)
}

@external(erlang, "kozo_s3_loopback", "start")
fn start_ffi(
  bucket: String,
  access_key: String,
  secret: String,
  token: Option(String),
  page: Int,
) -> #(Int, Server)

@external(erlang, "kozo_s3_loopback", "stop")
pub fn stop(server: Server) -> Nil

/// Answer the next `n` requests with 503 SlowDown.
@external(erlang, "kozo_s3_loopback", "fail_next")
pub fn fail_next(server: Server, n: Int) -> Nil

@external(erlang, "kozo_s3_loopback", "drop_next_put")
pub fn drop_next_put(server: Server) -> Nil

@external(erlang, "kozo_s3_loopback", "ignore_conditions")
pub fn ignore_conditions(server: Server) -> Nil

pub fn stats(server: Server) -> Stats {
  let #(objects, uploads, requests, bad) = stats_ffi(server)
  Stats(objects:, uploads:, requests:, bad_signatures: bad)
}

@external(erlang, "kozo_s3_loopback", "stats")
fn stats_ffi(server: Server) -> #(Int, Int, Int, Int)

/// Every object key, sorted.
@external(erlang, "kozo_s3_loopback", "keys")
pub fn keys(server: Server) -> List(String)

@external(erlang, "erlang", "integer_to_binary")
fn int_text(i: Int) -> String
