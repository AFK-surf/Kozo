//// The instance's signing key (HMAC-SHA256) for web access tokens and
//// OAuth state.  No configuration: the first start generates 32 random
//// bytes into `.kozo/signing_key.json` of the instance storage, and every
//// start (and replica) reads it back, so tokens survive restarts and work
//// on every replica.
////
//// A start holds the one key it read (or wrote and read back) for its whole
//// life.  Replicas started together on an empty storage may each write a key
//// before either reads the other's: a replica whose read came before the
//// last write keeps its own key until it restarts, and the replicas refuse
//// each other's access tokens (the browser refreshes them) and OAuth states.
//// Start one replica first on a new storage.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/storage/port.{type StorageError}
import kozo/store/control.{type Control}
import kozo/store/id

pub const key_path = ".kozo/signing_key.json"

pub opaque type Keyring {
  Keyring(kid: String, key: BitArray)
}

/// How long after its first write a new key may still be replaced by that of
/// another replica: from finding no key to having written one.
const settle_ms = 2000

/// A key this young may still be replaced: `settle_ms`, and what the storage's
/// clock and this one may differ by (some 7 s).
const fresh_ms = 10_000

/// Before the first load, where replicas may start together on a new storage:
/// each finds no key and writes its own, and the last one stays.  Waiting for
/// that one, all of them use the same, also a replica that finds the key of
/// one of them while another has yet to write.
pub fn settle(c: Control) -> Result(Nil, StorageError) {
  case control.storage(c).stat(key_path) {
    Ok(found) ->
      case int.absolute_value(id.now_ms() - found.mtime_ms) > fresh_ms {
        True -> Ok(Nil)
        False -> Ok(process.sleep(settle_ms))
      }
    Error(port.NotFound) -> {
      use _ <- result.map(load_or_create(c))
      process.sleep(settle_ms)
    }
    Error(e) -> Error(e)
  }
}

pub fn load_or_create(c: Control) -> Result(Keyring, StorageError) {
  use found <- result.try(read_file(c))
  use #(kid, key) <- result.map(case found {
    Some(k) -> Ok(k)
    None -> {
      let kid = id.random_hex(8)
      let key = crypto.strong_random_bytes(32)
      use _ <- result.try(control.write(
        c,
        key_path,
        json.object([
          #("v", json.int(1)),
          #("kid", json.string(kid)),
          #("key", json.string(bit_array.base64_encode(key, True))),
        ]),
      ))
      // Another replica may have written at the same moment: use what
      // the storage holds now.
      use again <- result.map(read_file(c))
      option.unwrap(again, #(kid, key))
    }
  })
  Keyring(kid:, key:)
}

fn read_file(
  c: Control,
) -> Result(option.Option(#(String, BitArray)), StorageError) {
  let decoder = {
    use kid <- decode.field("kid", decode.string)
    use key <- decode.field("key", decode.string)
    case bit_array.base64_decode(key) {
      Ok(k) -> decode.success(#(kid, k))
      Error(_) -> decode.failure(#(kid, <<>>), "base64 key")
    }
  }
  case c |> control.storage |> fn(s) { s.read_all(key_path) } {
    Ok(bytes) ->
      json.parse_bits(bytes, decoder)
      |> result.map(Some)
      |> result.replace_error(port.IoError("corrupt " <> key_path))
    Error(port.NotFound) -> Ok(None)
    Error(e) -> Error(e)
  }
}

pub fn kid(ring: Keyring) -> String {
  ring.kid
}

/// `<kid>.<payload>.<mac>`, base64url without padding.
pub fn sign(ring: Keyring, payload: String) -> String {
  let body = ring.kid <> "." <> b64(<<payload:utf8>>)
  body <> "." <> b64(crypto.hmac(<<body:utf8>>, crypto.Sha256, ring.key))
}

/// The payload of a token this instance signed.
pub fn verify(ring: Keyring, token: String) -> Result(String, Nil) {
  case string.split(token, ".") {
    [kid, payload, mac] if kid == ring.kid -> {
      let body = kid <> "." <> payload
      let expected = b64(crypto.hmac(<<body:utf8>>, crypto.Sha256, ring.key))
      case crypto.secure_compare(<<expected:utf8>>, <<mac:utf8>>) {
        False -> Error(Nil)
        True ->
          bit_array.base64_url_decode(payload)
          |> result.try(bit_array.to_string)
      }
    }
    _ -> Error(Nil)
  }
}

fn b64(bits: BitArray) -> String {
  bit_array.base64_url_encode(bits, False)
}
