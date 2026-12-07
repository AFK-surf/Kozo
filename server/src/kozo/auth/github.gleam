//// GitHub as a sign-in provider (`/auth/github`): the OAuth web flow.
//// Endpoints come from `Config`, so tests and offline setups point them at
//// a mock.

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
import kozo/auth/problem
import kozo/auth/provider.{
  type AuthProvider, type ExternalProfile, AuthProvider, ExternalProfile, Start,
}
import kozo/auth/signing.{type Keyring}

pub const provider_id = "github"

pub type Config {
  Config(
    client_id: String,
    client_secret: String,
    /// Where GitHub sends the browser back: `<public url>/auth/github/callback`.
    redirect_uri: String,
    authorize_url: String,
    token_url: String,
    api_url: String,
  )
}

pub fn defaults(
  client_id: String,
  client_secret: String,
  public_url: String,
) -> Config {
  Config(
    client_id:,
    client_secret:,
    redirect_uri: public_url <> "/auth/" <> provider_id <> "/callback",
    authorize_url: "https://github.com/login/oauth/authorize",
    token_url: "https://github.com/login/oauth/access_token",
    api_url: "https://api.github.com",
  )
}

pub fn provider(gh: Config) -> AuthProvider {
  AuthProvider(
    id: provider_id,
    label: "GitHub",
    start: fn(keys, return_to) { start(gh, keys, return_to) },
    finish: fn(code) {
      fetch_profile(gh, code) |> result.map_error(problem.Unavailable)
    },
  )
}

fn start(gh: Config, keys: Keyring, return_to: String) -> provider.Start {
  let #(state, nonce) = provider.new_state(keys, provider_id, return_to)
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

/// Trade the callback's `code` for an access token and read the profile.
fn fetch_profile(gh: Config, code: String) -> Result(ExternalProfile, String) {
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
    // GitHub's numeric id is the account; the login can be renamed.
    decode.success(ExternalProfile(
      provider: provider_id,
      subject: int.to_string(id),
      name: case name {
        "" -> login
        n -> n
      },
      email:,
      avatar_url: avatar,
    ))
  }
  use profile <- result.try(
    json.parse(user_body, profile_decoder)
    |> result.replace_error("unexpected GitHub user answer"),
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
  |> send
}

fn send(req: request.Request(String)) -> Result(String, String) {
  case httpc.configure() |> httpc.timeout(15_000) |> httpc.dispatch(req) {
    Ok(resp) if resp.status >= 200 && resp.status < 300 -> Ok(resp.body)
    Ok(resp) -> Error("GitHub answered HTTP " <> int.to_string(resp.status))
    Error(e) -> Error("cannot reach GitHub: " <> string.inspect(e))
  }
}
