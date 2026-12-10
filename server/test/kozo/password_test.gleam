//// Password sign-in (`POST /auth/password`): when it is on, where the
//// password comes from, and the session it starts.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/http/request
import gleam/http/response.{type Response}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/app
import kozo/auth/context
import kozo/auth/password
import kozo/auth/session
import kozo/config
import kozo/http/router
import kozo/http/transport
import kozo/sim as simulate
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/support

fn start(
  storage: Storage,
  github: Bool,
  env: Option(String),
) -> context.Services {
  let assert Ok(services) =
    app.services(
      storage,
      config.Config(
        ..config.load(),
        public_url: "https://kozo.test",
        github_client_id: case github {
          True -> "cid"
          False -> ""
        },
        github_client_secret: "csecret",
        password: env,
      ),
    )
  services
}

fn fresh_storage() -> Storage {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  storage
}

fn sign_in(services, body: String) -> Response(transport.Out) {
  simulate.request(Post, "/auth/password")
  |> simulate.string_body(body)
  |> request.set_header("content-type", "application/json")
  |> router.handle(services)
}

fn with_password(services, given: String) -> Response(transport.Out) {
  sign_in(
    services,
    json.to_string(json.object([#("password", json.string(given))])),
  )
}

fn cookie_value(resp: Response(a), name: String) -> String {
  let assert Ok(#(_, c)) =
    list.find(resp.headers, fn(h) {
      h.0 == "set-cookie" && string.starts_with(h.1, name <> "=")
    })
    as name
  let assert Ok(#(pair, _)) = string.split_once(c, ";")
  string.drop_start(pair, string.length(name) + 1)
}

fn providers(services) -> List(#(String, String, String)) {
  let resp =
    router.handle(simulate.request(Get, "/api/v1/auth/providers"), services)
  assert resp.status == 200
  let assert Ok(found) =
    json.parse(
      simulate.read_body(resp),
      decode.at(
        ["providers"],
        decode.list({
          use id <- decode.field("id", decode.string)
          use kind <- decode.field("kind", decode.string)
          use url <- decode.field("login_url", decode.string)
          decode.success(#(id, kind, url))
        }),
      ),
    )
  found
}

fn stored(storage: Storage) -> String {
  let assert Ok(bytes) = storage.read_all(password.path)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

pub fn without_other_providers_a_password_file_is_made_test() {
  let storage = fresh_storage()
  let services = start(storage, False, None)
  assert providers(services) == [#("password", "password", "/auth/password")]

  // Plain text: the password and a newline, nothing else.
  let text = stored(storage)
  assert string.ends_with(text, "\n")
  let secret = string.drop_end(text, 1)
  assert string.length(secret) == 24
  assert !string.contains(secret, "{")
  assert !string.contains(secret, "\n")

  assert with_password(services, "wrong").status == 401
  assert with_password(services, secret <> "x").status == 401
  assert sign_in(services, "{}").status == 400
  assert sign_in(services, "not json").status == 400
  assert with_password(services, "").status == 400

  let done = with_password(services, secret)
  assert done.status == 200
  let access = cookie_value(done, session.access_cookie)
  assert cookie_value(done, session.refresh_cookie) != ""
  let me =
    simulate.request(Get, "/api/v1/auth/me")
    |> request.set_header("cookie", session.access_cookie <> "=" <> access)
    |> router.handle(services)
  assert me.status == 200
  let assert Ok(#(user_id, idps)) =
    json.parse(simulate.read_body(me), {
      use id <- decode.subfield(["user", "id"], decode.string)
      use idps <- decode.subfield(
        ["user", "identities"],
        decode.list(decode.at(["provider"], decode.string)),
      )
      decode.success(#(id, idps))
    })
  assert string.starts_with(user_id, "usr_")
  assert idps == ["password"]
  // The answer is the user, as `auth.me` gives it.
  let assert Ok(answered) =
    json.parse(
      simulate.read_body(done),
      decode.at(["user", "id"], decode.string),
    )
  assert answered == user_id

  // Started again: the file is kept, and is the same account.
  let again = start(storage, False, None)
  assert stored(storage) == text
  let second = with_password(again, secret)
  assert second.status == 200
  let assert Ok(same) =
    json.parse(
      simulate.read_body(second),
      decode.at(["user", "id"], decode.string),
    )
  assert same == user_id

  // An operator may change the file (CRLF and all); no restart needed.
  let assert Ok(_) = storage.write_atomic(password.path, <<"new pass\r\n">>)
  assert with_password(again, secret).status == 401
  assert with_password(again, "new pass").status == 200
}

pub fn kozo_password_is_used_as_it_is_test() {
  let storage = fresh_storage()
  let services = start(storage, False, Some("from env"))
  assert with_password(services, "from env").status == 200
  assert with_password(services, "from").status == 401
  assert storage.read_all(password.path) == Error(port.NotFound)

  // With GitHub too, both are offered.
  let both = start(fresh_storage(), True, Some("from env"))
  assert providers(both)
    == [
      #("github", "oauth", "/auth/github"),
      #("password", "password", "/auth/password"),
    ]
  assert with_password(both, "from env").status == 200
}

pub fn another_provider_turns_the_default_off_test() {
  let storage = fresh_storage()
  let services = start(storage, True, None)
  assert providers(services) == [#("github", "oauth", "/auth/github")]
  assert with_password(services, "anything").status == 404
  assert storage.read_all(password.path) == Error(port.NotFound)
}

pub fn cross_site_sign_in_is_refused_test() {
  let services = start(fresh_storage(), False, Some("pw"))
  let resp =
    simulate.request(Post, "/auth/password")
    |> simulate.string_body("{\"password\":\"pw\"}")
    |> request.set_header("sec-fetch-site", "cross-site")
    |> router.handle(services)
  assert resp.status == 403
  assert !list.any(resp.headers, fn(h) { h.0 == "set-cookie" })
}
