//// Identifiers, secrets and clocks shared by the control plane.

import crypto_kit
import gleam/string
import utc_time

/// `<prefix>_<26 Crockford base32 chars>`: 48-bit millisecond time, then 80
/// random bits, so ids sort by creation time (ULID layout).
pub fn new(prefix: String) -> String {
  let assert Ok(random) = crypto_kit.random_bytes(10)
  let bits = <<now_ms():48, random:bits>>
  prefix <> "_" <> crockford(bits, "")
}

fn crockford(bits: BitArray, acc: String) -> String {
  case bits {
    <<v:5, rest:bits>> -> crockford(rest, acc <> digit(v))
    <<v:3>> -> acc <> digit(v * 4)
    _ -> acc
  }
}

fn digit(v: Int) -> String {
  string.slice("0123456789ABCDEFGHJKMNPQRSTVWXYZ", v, 1)
}

/// A bearer secret: `<prefix>_` followed by 256 random bits, base64url.
pub fn secret(prefix: String) -> String {
  let assert Ok(token) = crypto_kit.random_url_token(32)
  prefix <> "_" <> token
}

pub fn sha256_hex(text: String) -> String {
  crypto_kit.sha256_hex(<<text:utf8>>)
}

pub fn now_ms() -> Int {
  utc_time.now_ms()
}

/// A clock for durations, never for timestamps.
pub fn monotonic_ms() -> Int {
  utc_time.monotonic_ms()
}

pub fn random_hex(bytes: Int) -> String {
  let assert Ok(hex) = crypto_kit.random_hex(bytes)
  hex
}
