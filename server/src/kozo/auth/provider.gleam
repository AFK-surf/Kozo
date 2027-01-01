//// Ways to sign in.  A provider sends the browser somewhere to prove who it
//// is (`GET /auth/{id}`) and, when it comes back (`GET /auth/{id}/callback`),
//// turns the callback's `code` into an `ExternalProfile`.  Everything after
//// that — finding or creating the user, the session — is the same for every
//// provider (`kozo/auth/login`), so adding a way to sign in is adding one
//// `AuthProvider` to `Services.providers`.
////
//// The OAuth `state` is HMAC-signed, names its provider, expires after ten
//// minutes and is bound to the browser by a nonce cookie, so a callback
//// cannot be replayed, forged across browsers, or delivered to another
//// provider's callback.

import gleam/crypto
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/auth/signing.{type Keyring}
import kozo/store/id

/// Who a provider says the browser is.  `subject` is the provider's stable,
/// never-reused id of the account (GitHub's numeric id, an OIDC `sub`);
/// the rest is profile, refreshed at every sign-in and never unique.
pub type ExternalProfile {
  ExternalProfile(
    provider: String,
    subject: String,
    name: String,
    email: String,
    avatar_url: String,
  )
}

pub type Start {
  /// Send the browser to `url`, with cookie `state_cookie` = `nonce`.
  Start(url: String, nonce: String)
}

pub type AuthProvider {
  AuthProvider(
    /// `[a-z0-9_]`, 1 to 32 characters: the `{provider}` of its routes and
    /// the directory of its identities.  Never change it once used.
    id: String,
    /// What the sign-in button says.
    label: String,
    /// Where to send the browser; `return_to` is where to come back to.
    /// The URL carries `new_state(keys, id, return_to)`.
    start: fn(Keyring, String) -> Start,
    /// The profile of a callback's `code`.  The state was checked already.
    finish: fn(String) -> Result(ExternalProfile, Problem),
  )
}

pub const state_cookie = "kozo_oauth"

const state_ttl_ms = 600_000

/// The enabled provider with this id.
pub fn find(
  providers: List(AuthProvider),
  id: String,
) -> Result(AuthProvider, Nil) {
  list.find(providers, fn(p) { p.id == id })
}

pub fn login_url(p: AuthProvider) -> String {
  "/auth/" <> p.id
}

pub fn to_json(p: AuthProvider) -> json.Json {
  json.object([
    #("id", json.string(p.id)),
    #("label", json.string(p.label)),
    #("kind", json.string("oauth")),
    #("login_url", json.string(login_url(p))),
  ])
}

/// A signed `state` for `provider_id` and the nonce to put in the browser's
/// `state_cookie`.
pub fn new_state(
  keys: Keyring,
  provider_id: String,
  return_to: String,
) -> #(String, String) {
  let nonce = id.secret("n")
  let payload =
    json.to_string(
      json.object([
        #("t", json.string("oauth_state")),
        #("p", json.string(provider_id)),
        #("n", json.string(nonce)),
        #("e", json.int(id.now_ms() + state_ttl_ms)),
        #("r", json.string(safe_return(return_to))),
      ]),
    )
  #(signing.sign(keys, payload), nonce)
}

/// The `return_to` of a valid state of `provider_id` for this browser's
/// nonce.
pub fn check_state(
  keys: Keyring,
  provider_id: String,
  state: String,
  nonce: String,
) -> Result(String, String) {
  use raw <- result.try(
    signing.verify(keys, state)
    |> result.replace_error("forged or malformed state"),
  )
  let decoder = {
    use _ <- decode.field(
      "t",
      decode.string
        |> decode.then(fn(t) {
          case t {
            "oauth_state" -> decode.success(Nil)
            _ -> decode.failure(Nil, "OAuth state")
          }
        }),
    )
    use p <- decode.field("p", decode.string)
    use n <- decode.field("n", decode.string)
    use e <- decode.field("e", decode.int)
    use r <- decode.field("r", decode.string)
    decode.success(#(p, n, e, r))
  }
  use #(p, n, e, r) <- result.try(
    json.parse(raw, decoder) |> result.replace_error("malformed state"),
  )
  case
    p == provider_id,
    e > id.now_ms(),
    nonce != "" && crypto.secure_compare(<<n:utf8>>, <<nonce:utf8>>)
  {
    False, _, _ -> Error("this sign-in was started with another provider")
    _, False, _ -> Error("the sign-in took too long; try again")
    _, _, False -> Error("this sign-in was started in another browser")
    True, True, True -> Ok(safe_return(r))
  }
}

/// Only same-site paths: never `//host` or a full URL (open redirect).
pub fn safe_return(r: String) -> String {
  case r {
    "//" <> _ -> "/"
    "/" <> _ ->
      case string.to_utf_codepoints(r) |> list.any(unsafe_return_character) {
        True -> "/"
        False -> r
      }
    _ -> "/"
  }
}

fn unsafe_return_character(character: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(character)
  code < 32 || code == 127 || code == 92
}
