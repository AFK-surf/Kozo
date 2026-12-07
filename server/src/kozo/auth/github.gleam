//// GitHub OAuth web flow (`GET /auth/github` -> GitHub ->
//// `GET /auth/github/callback`).  The `state` is HMAC-signed, expires after
//// ten minutes and is bound to the browser by a nonce cookie, so a callback
//// cannot be replayed or forged across browsers.  Endpoints come from
//// `context.GitHub`, so tests and offline setups point them at a mock.

import gleam/crypto
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import gleam/uri
import kozo/auth/context.{type GitHub, type Services}
import kozo/auth/session
import kozo/auth/signing.{type Keyring}
import kozo/auth/tokens
import kozo/auth/users
import kozo/store/control
import kozo/store/id
import kozo/store/model.{type User, User}
import kozo/workspace/workspace

pub const state_cookie = "kozo_oauth"

const state_ttl_ms = 600_000

pub type Start {
  /// Send the browser to `url`, with cookie `state_cookie` = `nonce`.
  Start(url: String, nonce: String)
}

pub fn start(gh: GitHub, keys: Keyring, return_to: String) -> Start {
  let nonce = id.secret("n")
  let payload =
    json.to_string(
      json.object([
        #("t", json.string("oauth_state")),
        #("n", json.string(nonce)),
        #("e", json.int(id.now_ms() + state_ttl_ms)),
        #("r", json.string(safe_return(return_to))),
      ]),
    )
  let state = signing.sign(keys, payload)
  let query =
    uri.query_to_string([
      #("client_id", gh.client_id),
      #("redirect_uri", gh.redirect_uri),
      #("scope", "read:user user:email"),
      #("state", state),
      #("allow_signup", "true"),
    ])
  Start(url: gh.authorize_url <> "?" <> query, nonce:)
}

/// Only same-site paths: never `//host` or a full URL (open redirect).
fn safe_return(r: String) -> String {
  case r {
    "//" <> _ -> "/"
    "/\\" <> _ -> "/"
    "/" <> _ -> r
    _ -> "/"
  }
}

/// The `return_to` of a valid state for this browser's nonce.
pub fn check_state(
  keys: Keyring,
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
    use n <- decode.field("n", decode.string)
    use e <- decode.field("e", decode.int)
    use r <- decode.field("r", decode.string)
    decode.success(#(n, e, r))
  }
  use #(n, e, r) <- result.try(
    json.parse(raw, decoder) |> result.replace_error("malformed state"),
  )
  case
    e > id.now_ms(),
    nonce != "" && crypto.secure_compare(<<n:utf8>>, <<nonce:utf8>>)
  {
    False, _ -> Error("the sign-in took too long; try again")
    _, False -> Error("this sign-in was started in another browser")
    True, True -> Ok(safe_return(r))
  }
}

pub type Profile {
  Profile(
    github_id: Int,
    login: String,
    name: String,
    email: String,
    avatar_url: String,
  )
}

/// Trade the callback's `code` for an access token and read the profile.
pub fn fetch_profile(gh: GitHub, code: String) -> Result(Profile, String) {
  use token_req <- result.try(
    request.to(gh.token_url) |> result.replace_error("bad token URL"),
  )
  let token_req =
    token_req
    |> request.set_method(http.Post)
    |> request.set_header("accept", "application/json")
    |> request.set_header("content-type", "application/x-www-form-urlencoded")
    |> request.set_body(
      uri.query_to_string([
        #("client_id", gh.client_id),
        #("client_secret", gh.client_secret),
        #("code", code),
        #("redirect_uri", gh.redirect_uri),
      ]),
    )
  use body <- result.try(send(token_req))
  use access <- result.try(
    json.parse(body, decode.at(["access_token"], decode.string))
    |> result.replace_error("GitHub did not grant an access token"),
  )
  use user_body <- result.try(api(gh, access, "/user"))
  let profile_decoder = {
    use id <- decode.field("id", decode.int)
    use login <- decode.field("login", decode.string)
    use name <- decode.optional_field(
      "name",
      "",
      decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
    )
    use email <- decode.optional_field(
      "email",
      "",
      decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
    )
    use avatar <- decode.optional_field("avatar_url", "", decode.string)
    decode.success(Profile(id, login, name, email, avatar))
  }
  use profile <- result.try(
    json.parse(user_body, profile_decoder)
    |> result.replace_error("unexpected GitHub user answer"),
  )
  case profile.email {
    "" ->
      Ok(
        Profile(
          ..profile,
          email: primary_email(gh, access) |> option.unwrap(""),
        ),
      )
    _ -> Ok(profile)
  }
}

fn primary_email(gh: GitHub, access: String) -> Option(String) {
  let decoder =
    decode.list({
      use email <- decode.field("email", decode.string)
      use primary <- decode.optional_field("primary", False, decode.bool)
      use verified <- decode.optional_field("verified", False, decode.bool)
      decode.success(#(email, primary && verified))
    })
  api(gh, access, "/user/emails")
  |> result.try(fn(b) { json.parse(b, decoder) |> result.replace_error("") })
  |> result.try(fn(emails: List(#(String, Bool))) {
    list.find(emails, fn(e) { e.1 })
    |> result.map(fn(e) { e.0 })
    |> result.replace_error("")
  })
  |> option.from_result
}

fn api(gh: GitHub, access: String, path: String) -> Result(String, String) {
  use req <- result.try(
    request.to(gh.api_url <> path) |> result.replace_error("bad API URL"),
  )
  req
  |> request.set_header("accept", "application/vnd.github+json")
  |> request.set_header("authorization", "Bearer " <> access)
  |> request.set_header("user-agent", "kozo")
  |> send
}

fn send(req: request.Request(String)) -> Result(String, String) {
  case httpc.configure() |> httpc.timeout(15_000) |> httpc.dispatch(req) {
    Ok(resp) if resp.status >= 200 && resp.status < 300 -> Ok(resp.body)
    Ok(resp) -> Error("GitHub answered HTTP " <> int.to_string(resp.status))
    Error(e) -> Error("cannot reach GitHub: " <> string.inspect(e))
  }
}

/// Sign the profile in: create the user and their personal workspace on
/// first sign-in, refresh the profile otherwise, and start a web session.
pub fn sign_in(
  services: Services,
  p: Profile,
) -> Result(#(User, session.Pair), context.Problem) {
  let c = services.control
  let fresh =
    User(
      id: model.user_id(p.github_id),
      github_id: p.github_id,
      login: p.login,
      name: p.name,
      email: p.email,
      avatar_url: p.avatar_url,
      created_at: id.now_ms(),
      workspace_ids: [],
      token_hashes: [],
    )
  use #(user, is_new) <- result.try(users.upsert(c, fresh))
  use _ <- result.try(case is_new {
    True -> workspace.create_personal(services, user) |> result.replace(Nil)
    False -> Ok(Nil)
  })
  use pair <- result.map(
    session.start(
      c,
      services.keys,
      user.id,
      session.Lifetimes(services.access_ttl_ms, services.refresh_ttl_ms),
    )
    |> result.map_error(context.storage_problem),
  )
  control.audit(
    c,
    tokens.event("auth.login", user.id, [
      #("github_id", json.int(p.github_id)),
      #("first", json.bool(is_new)),
    ]),
  )
  #(user, pair)
}

pub fn user_json(u: User) -> json.Json {
  json.object([
    #("id", json.string(u.id)),
    #("github_id", json.int(u.github_id)),
    #("login", json.string(u.login)),
    #("name", json.string(u.name)),
    #("email", json.string(u.email)),
    #("avatar_url", json.string(u.avatar_url)),
  ])
}
