//// The instance's signing key (HMAC-SHA256) for web access tokens and
//// OAuth state.  No configuration: the first start generates 32 random
//// bytes into `.kozo/signing_key.json` of the instance storage, and every
//// start (and replica) reads it back, so tokens survive restarts and work
//// on every replica.
////
//// Two replicas starting together on an empty storage may both generate a
//// key; each re-reads after writing and the file's last writer wins.  A
//// token signed with the losing key names an unknown `kid` on the other
//// replica, which then reloads the file (at most every few seconds); if the
//// key is still unknown the token is refused and the browser refreshes it.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/storage/port.{type StorageError}
import kozo/store/control.{type Control}
import kozo/store/id

pub const key_path = ".kozo/signing_key.json"

pub opaque type Keyring {
  Keyring(kid: String, key: BitArray, known: Known, control: Control)
}

type Known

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
      process.sleep(50)
      use again <- result.map(read_file(c))
      option.unwrap(again, #(kid, key))
    }
  })
  let known = new_known()
  remember(known, kid, key)
  Keyring(kid:, key:, known:, control: c)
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
  // Uncached: this must see other replicas' writes.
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
    [kid, payload, mac] -> {
      use key <- result.try(key_for(ring, kid))
      let body = kid <> "." <> payload
      let expected = b64(crypto.hmac(<<body:utf8>>, crypto.Sha256, key))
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

fn key_for(ring: Keyring, kid: String) -> Result(BitArray, Nil) {
  case lookup(ring.known, kid) {
    Ok(key) -> Ok(key)
    Error(_) ->
      case may_reload(ring.known) {
        False -> Error(Nil)
        True ->
          case read_file(ring.control) {
            Ok(Some(#(k, key))) -> {
              remember(ring.known, k, key)
              case k == kid {
                True -> Ok(key)
                False -> Error(Nil)
              }
            }
            _ -> Error(Nil)
          }
      }
  }
}

fn b64(bits: BitArray) -> String {
  bit_array.base64_url_encode(bits, False)
}

@external(erlang, "kozo_signing_ffi", "new_known")
fn new_known() -> Known

@external(erlang, "kozo_signing_ffi", "remember")
fn remember(known: Known, kid: String, key: BitArray) -> Nil

@external(erlang, "kozo_signing_ffi", "lookup")
fn lookup(known: Known, kid: String) -> Result(BitArray, Nil)

/// True at most once every few seconds.
@external(erlang, "kozo_signing_ffi", "may_reload")
fn may_reload(known: Known) -> Bool
