//// The instance's signing key (HMAC-SHA256) for web access tokens and
//// OAuth state.  No configuration: the first start generates 32 random
//// bytes into `.kozo/signing_key.json` of the instance storage, and every
//// start (and replica) reads it back, so tokens survive restarts and work
//// on every replica.
////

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

/// A key this young may still be replaced: `settle_ms` and clock skew.
const fresh_ms = 10_000

/// On ordinary storage without conditional writes, let competing first
/// writes settle before the server loads its key. Supported storage elects
/// one key in load_or_create.
pub fn settle(c: Control) -> Result(Nil, StorageError) {
  let storage = control.storage(c)
  case storage.publication {
    port.PublicationUnsupported -> {
      case storage.stat(key_path) {
        Ok(found) ->
          case int.absolute_value(id.now_ms() - found.mtime_ms) > fresh_ms {
            True -> Ok(Nil)
            False -> Ok(process.sleep(settle_ms))
          }
        Error(port.NotFound) -> {
          use _ <- result.map(load_or_create(c))
          process.sleep(settle_ms)
        }
        Error(error) -> Error(error)
      }
    }
    _ -> Ok(Nil)
  }
}

pub fn load_or_create(c: Control) -> Result(Keyring, StorageError) {
  let outcome =
    control.update(
      c,
      key_path,
      key_decoder(),
      key_json,
      fn(error) { error },
      fn(found) {
        case found {
          Some(key) -> Ok(#(control.Keep, key))
          None -> {
            let key = Keyring(id.random_hex(8), crypto.strong_random_bytes(32))
            Ok(#(control.Put(key), key))
          }
        }
      },
    )
  case outcome {
    Error(port.OutcomeUnknown(_)) ->
      case control.read(c, key_path, key_decoder()) {
        Ok(Some(key)) -> Ok(key)
        _ -> outcome
      }
    _ -> outcome
  }
}

fn key_decoder() -> decode.Decoder(Keyring) {
  use kid <- decode.field("kid", decode.string)
  use key <- decode.field("key", decode.string)
  case bit_array.base64_decode(key) {
    Ok(key) ->
      case bit_array.byte_size(key) {
        32 -> decode.success(Keyring(kid, key))
        _ -> decode.failure(Keyring(kid, <<>>), "32-byte signing key")
      }
    _ -> decode.failure(Keyring(kid, <<>>), "32-byte signing key")
  }
}

fn key_json(key: Keyring) -> json.Json {
  json.object([
    #("v", json.int(1)),
    #("kid", json.string(key.kid)),
    #("key", json.string(bit_array.base64_encode(key.key, True))),
  ])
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
