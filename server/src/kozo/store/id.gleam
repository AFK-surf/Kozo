//// Identifiers, secrets and clocks shared by the control plane.

import gleam/bit_array
import gleam/crypto
import gleam/string

/// `<prefix>_<26 Crockford base32 chars>`: 48-bit millisecond time, then 80
/// random bits, so ids sort by creation time (ULID layout).
pub fn new(prefix: String) -> String {
  let bits = <<now_ms():48, crypto.strong_random_bytes(10):bits>>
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
  prefix
  <> "_"
  <> bit_array.base64_url_encode(crypto.strong_random_bytes(32), False)
}

pub fn sha256_hex(text: String) -> String {
  crypto.hash(crypto.Sha256, bit_array.from_string(text))
  |> bit_array.base16_encode
  |> string.lowercase
}

@external(erlang, "kozo_id_ffi", "now_ms")
pub fn now_ms() -> Int

/// A clock for durations, never for timestamps.
@external(erlang, "kozo_id_ffi", "monotonic_ms")
pub fn monotonic_ms() -> Int

@external(erlang, "kozo_id_ffi", "random_hex")
pub fn random_hex(bytes: Int) -> String
