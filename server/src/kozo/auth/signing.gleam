//// The instance's signing key (HMAC-SHA256) for web access tokens and
//// OAuth state.  No configuration: the first start generates 32 random
//// bytes into `.kozo/signing_key.json` of the instance storage, and every
//// start (and replica) reads it back, so tokens survive restarts and work
//// on every replica.
////

import crypto_kit
import gleam/bit_array
import gleam/dynamic/decode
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
            let assert Ok(bytes) = crypto_kit.random_bytes(32)
            let key = Keyring(id.random_hex(8), bytes)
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

pub fn key_decoder() -> decode.Decoder(Keyring) {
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
  let body = ring.kid <> "." <> crypto_kit.base64url_encode(<<payload:utf8>>)
  body <> "." <> mac(ring, body)
}

/// The payload of a token this instance signed.
pub fn verify(ring: Keyring, token: String) -> Result(String, Nil) {
  case string.split(token, ".") {
    [kid, payload, provided] if kid == ring.kid -> {
      let body = kid <> "." <> payload
      case crypto_kit.ct_equal_string(mac(ring, body), provided) {
        False -> Error(Nil)
        True ->
          crypto_kit.base64url_decode(payload)
          |> result.try(bit_array.to_string)
      }
    }
    _ -> Error(Nil)
  }
}

fn mac(ring: Keyring, body: String) -> String {
  crypto_kit.hmac_sha256(ring.key, <<body:utf8>>) |> crypto_kit.base64url_encode
}
