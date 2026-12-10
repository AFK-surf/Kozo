//// GitHub as a sign-in provider (`/auth/github`): the OAuth web flow.
//// Endpoints come from `Config`, so tests and offline setups point them at
//// a mock.

import gleam/bool
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import kozo/auth/problem.{type Problem}
import kozo/auth/provider.{
  type AuthProvider, type ExternalProfile, AuthProvider, ExternalProfile, Start,
}
import kozo/auth/signing.{type Keyring}

pub const provider_id = "github"

pub type AllowedUser {
  /// Lowercased GitHub login.
  Login(String)
  /// Canonical positive decimal GitHub numeric user id.
  Id(String)
}

pub type Config {
  Config(
    client_id: String,
    client_secret: String,
    /// Where GitHub sends the browser back: `<public url>/auth/github/callback`.
    redirect_uri: String,
    authorize_url: String,
    token_url: String,
    api_url: String,
    /// Optional allowlist of GitHub accounts (`None` allows any account;
    /// `Some([])` denies all accounts).
    allowed_users: Option(List(AllowedUser)),
    /// The outbound HTTP client: OTP `httpc` in the native server
    /// (`kozo/auth/httpc_fetch`), the host's `fetch` on Workers.  An `Error`
    /// is a transport failure; any status is an `Ok`.
    fetch: Fetch,
  )
}

/// One outbound HTTP exchange with a 15 s budget.
pub type Fetch =
  fn(request.Request(String)) -> Result(response.Response(String), String)

pub fn defaults(
  client_id: String,
  client_secret: String,
  public_url: String,
  fetch: Fetch,
) -> Config {
  Config(
    fetch:,
    client_id:,
    client_secret:,
    redirect_uri: public_url <> "/auth/" <> provider_id <> "/callback",
    authorize_url: "https://github.com/login/oauth/authorize",
    token_url: "https://github.com/login/oauth/access_token",
    api_url: "https://api.github.com",
    allowed_users: None,
  )
}

/// Parse `KOZO_GITHUB_ALLOWED_USERS`.  `None` leaves sign-in unrestricted;
/// `Some(raw)` always returns `Some(rules)` so malformed/blank entries fail
/// closed (`Some([])`) instead of opening access.
pub fn parse_allowed_users(raw: Option(String)) -> Option(List(AllowedUser)) {
  option.map(raw, fn(text) {
    text
    |> string.split(",")
    |> list.filter_map(parse_allowed_entry)
  })
}

fn parse_allowed_entry(raw: String) -> Result(AllowedUser, Nil) {
  let item = string.trim(raw)
  case item {
    "" -> Error(Nil)
    _ -> {
      let lower = string.lowercase(item)
      case string.starts_with(lower, "id:") {
        True -> {
          let digits = item |> string.drop_start(3) |> string.trim
          use <- bool.guard(
            digits == "" || !is_ascii_digits(digits),
            Error(Nil),
          )
          case int.parse(digits) {
            Ok(n) if n > 0 -> Ok(Id(int.to_string(n)))
            _ -> Error(Nil)
          }
        }
        False -> {
          let name = case item {
            "@" <> rest -> rest
            _ -> item
          }
          case name != "" && is_login(name) {
            True -> Ok(Login(string.lowercase(name)))
            False -> Error(Nil)
          }
        }
      }
    }
  }
}

fn is_ascii_digits(s: String) -> Bool {
  string.to_utf_codepoints(s)
  |> list.all(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    n >= 48 && n <= 57
  })
}

fn is_login(s: String) -> Bool {
  string.to_utf_codepoints(s)
  |> list.all(fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    { n >= 48 && n <= 57 }
    || { n >= 65 && n <= 90 }
    || { n >= 97 && n <= 122 }
    || n == 45
    || n == 95
  })
}

fn is_allowed(
  allowed_users: Option(List(AllowedUser)),
  id: Int,
  login: String,
) -> Bool {
  case allowed_users {
    None -> True
    Some(rules) -> {
      let lowered_login = string.lowercase(login)
      let canonical_id = int.to_string(id)
      list.any(rules, fn(rule) {
        case rule {
          Login(want) -> want == lowered_login
          Id(want) -> want == canonical_id
        }
      })
    }
  }
}

pub fn provider(gh: Config) -> AuthProvider {
  AuthProvider(
    id: provider_id,
    label: "GitHub",
    start: fn(keys, return_to) { start(gh, keys, return_to) },
    finish: fn(code) { fetch_profile(gh, code) },
  )
}

fn start(gh: Config, keys: Keyring, return_to: String) -> provider.Start {
  let #(state, nonce) = provider.new_state(keys, provider_id, return_to)
  let allow_signup = case gh.allowed_users {
    Some(_) -> "false"
    None -> "true"
  }
  let query =
    uri.query_to_string([
      #("client_id", gh.client_id),
      #("redirect_uri", gh.redirect_uri),
      #("scope", "read:user user:email"),
      #("state", state),
      #("allow_signup", allow_signup),
    ])
  Start(url: gh.authorize_url <> "?" <> query, nonce:)
}

/// Trade the callback's `code` for an access token and read the profile.
fn fetch_profile(gh: Config, code: String) -> Result(ExternalProfile, Problem) {
  use token_req <- result.try(
    request.to(gh.token_url)
    |> result.replace_error(problem.Unavailable("bad token URL")),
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
  use body <- result.try(
    send(gh, token_req) |> result.map_error(problem.Unavailable),
  )
  use access <- result.try(
    case json.parse(body, decode.at(["access_token"], decode.string)) {
      Ok(token) -> Ok(token)
      Error(_) ->
        case json.parse(body, decode.at(["error"], decode.string)) {
          Ok("bad_verification_code") ->
            Error(problem.Invalid("GitHub did not grant an access token"))
          _ ->
            Error(problem.Unavailable("GitHub did not grant an access token"))
        }
    },
  )
  use user_body <- result.try(
    api(gh, access, "/user") |> result.map_error(problem.Unavailable),
  )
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
    // GitHub's numeric id is the account; the login can be renamed.
    decode.success(#(
      id,
      login,
      ExternalProfile(
        provider: provider_id,
        subject: int.to_string(id),
        name: case name {
          "" -> login
          n -> n
        },
        email:,
        avatar_url: avatar,
      ),
    ))
  }
  use #(id, login, profile) <- result.try(
    json.parse(user_body, profile_decoder)
    |> result.replace_error(problem.Unavailable("unexpected GitHub user answer")),
  )
  use <- bool.guard(
    !is_allowed(gh.allowed_users, id, login),
    Error(problem.Forbidden("this GitHub account is not allowed to sign in")),
  )
  case profile.email {
    "" ->
      Ok(
        ExternalProfile(
          ..profile,
          email: primary_email(gh, access) |> option.unwrap(""),
        ),
      )
    _ -> Ok(profile)
  }
}

fn primary_email(gh: Config, access: String) -> Option(String) {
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

fn api(gh: Config, access: String, path: String) -> Result(String, String) {
  use req <- result.try(
    request.to(gh.api_url <> path) |> result.replace_error("bad API URL"),
  )
  req
  |> request.set_header("accept", "application/vnd.github+json")
  |> request.set_header("authorization", "Bearer " <> access)
  |> request.set_header("user-agent", "kozo")
  |> send(gh, _)
}

fn send(gh: Config, req: request.Request(String)) -> Result(String, String) {
  case gh.fetch(req) {
    Ok(resp) if resp.status >= 200 && resp.status < 300 -> Ok(resp.body)
    Ok(resp) -> Error("GitHub answered HTTP " <> int.to_string(resp.status))
    Error(e) -> Error("cannot reach GitHub: " <> e)
  }
}
