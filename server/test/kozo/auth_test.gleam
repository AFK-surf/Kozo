//// GitHub OAuth against a mock GitHub over real HTTP, web sessions and
//// PATs (hash-only storage, scopes, revocation) through the router.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Post}
import gleam/http/request
import gleam/http/response.{type Response}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/uri
import kozo/auth/context
import kozo/auth/github
import kozo/auth/session
import kozo/auth/signing
import kozo/auth/users
import kozo/http/router
import kozo/storage/port
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/support
import wisp
import wisp/simulate

type Mock

@external(erlang, "kozo_github_mock", "start")
fn start_mock(user_json: String) -> #(String, Mock)

@external(erlang, "kozo_github_mock", "requests")
fn mock_requests(mock: Mock) -> List(#(String, String, String))

fn header(resp: Response(a), name: String) -> String {
  let assert Ok(v) = list.key_find(resp.headers, name) as name
  v
}

fn set_cookies(resp: Response(a)) -> List(String) {
  list.filter_map(resp.headers, fn(h) {
    case h.0 == "set-cookie" {
      True -> Ok(h.1)
      False -> Error(Nil)
    }
  })
}

/// The value a `Set-Cookie` header gives `name`.
fn cookie_value(resp: Response(a), name: String) -> String {
  let assert Ok(c) =
    list.find(set_cookies(resp), string.starts_with(_, name <> "="))
    as name
  let assert Ok(#(pair, _)) = string.split_once(c, ";")
  string.drop_start(pair, string.length(name) + 1)
}

fn with_cookie(req, name: String, value: String) {
  request.set_header(req, "cookie", name <> "=" <> value)
}

fn bearer(req, secret: String) {
  request.set_header(req, "authorization", "Bearer " <> secret)
}

fn body_at(
  resp: Response(wisp.Body),
  path: List(String),
  d: decode.Decoder(a),
) {
  let assert Ok(v) = json.parse(simulate.read_body(resp), decode.at(path, d))
    as simulate.read_body(resp)
  v
}

const profile =
  "{\"id\":4242,\"login\":\"lin\",\"name\":\"Lin\",\"email\":null,\"avatar_url\":\"https://avatars.example.com/u/4242\"}"

pub fn github_oauth_web_flow_test() {
  let #(gh_url, mock) = start_mock(profile)
  let services = support.services_with(gh_url)

  // 1. Start: a redirect to GitHub with a signed state, and a nonce cookie.
  let start =
    router.handle(
      simulate.request(Get, "/auth/github?return_to=/w/notes"),
      services,
    )
  assert start.status == 303
  let location = header(start, "location")
  assert string.starts_with(location, gh_url <> "/login/oauth/authorize?")
  let assert Ok(u) = uri.parse(location)
  let assert Some(q) = u.query
  let assert Ok(query) = uri.parse_query(q)
  let assert Ok("cid") = list.key_find(query, "client_id")
  let assert Ok("https://kozo.test/auth/github/callback") =
    list.key_find(query, "redirect_uri")
  let assert Ok(state) = list.key_find(query, "state")
  let nonce = cookie_value(start, github.state_cookie)
  let assert Ok(nonce_cookie) =
    list.find(set_cookies(start), string.starts_with(_, github.state_cookie))
  assert string.contains(nonce_cookie, "HttpOnly")

  let callback = fn(code, state, nonce) {
    simulate.request(
      Get,
      "/auth/github/callback?code="
        <> code
        <> "&state="
        <> uri.percent_encode(state),
    )
    |> with_cookie(github.state_cookie, nonce)
    |> router.handle(services)
  }

  // Forged or cross-browser callbacks are refused before GitHub is asked.
  assert callback("good", state, "other-nonce").status == 400
  assert callback("good", state <> "x", nonce).status == 400
  assert callback("good", "e30.AAAA", nonce).status == 400
  assert mock_requests(mock) == []
  // A code GitHub rejects.
  assert callback("bad", state, nonce).status == 400

  // 2. Callback: an access + refresh cookie pair, back to where the user
  // started.
  let done = callback("good", state, nonce)
  assert done.status == 303
  assert header(done, "location") == "/w/notes"
  let access = cookie_value(done, session.access_cookie)
  let assert Ok(c) =
    list.find(set_cookies(done), string.starts_with(_, session.access_cookie))
  assert string.contains(c, "HttpOnly")
  assert string.contains(c, "Secure")
  assert string.contains(c, "SameSite=Lax")
  assert string.contains(c, "Path=/;")
  let assert Ok(r) =
    list.find(set_cookies(done), string.starts_with(_, session.refresh_cookie))
  assert string.contains(r, "Path=/auth;")
  assert string.contains(r, "HttpOnly")
  // The token request carried the client secret and the code.
  let assert Ok(#(_, _, form)) =
    list.find(mock_requests(mock), fn(r) { r.1 == "/login/oauth/access_token" })
  assert string.contains(form, "client_secret=csecret")

  // 3. The session works; the email came from /user/emails (primary).
  let me =
    simulate.request(Get, "/api/v1/auth/me")
    |> with_cookie(session.access_cookie, access)
    |> router.handle(services)
  assert me.status == 200
  assert body_at(me, ["user", "login"], decode.string) == "lin"
  assert body_at(me, ["user", "email"], decode.string) == "lin@example.com"
  assert body_at(me, ["user", "github_id"], decode.int) == 4242
  assert body_at(me, ["token_kind"], decode.string) == "session"

  // First sign-in made a default workspace, owned by the user.
  let list_ws = fn(access) {
    simulate.request(Get, "/api/v1/workspaces")
    |> with_cookie(session.access_cookie, access)
    |> router.handle(services)
    |> body_at(["workspaces"], decode.list(decode.at(["role"], decode.string)))
  }
  assert list_ws(access) == ["owner"]

  // Signing in again is the same user, with no second workspace.
  let again = support.sign_in(services, 4242, "lin")
  assert list_ws(again.access) == ["owner"]
  let assert Ok(users_dir) = { services.storage }.list(".kozo/users")
  assert list.map(users_dir, fn(e) { e.path }) == [".kozo/users/4242.json"]
}

pub fn open_redirects_are_refused_test() {
  let services = support.services()
  list.each(
    ["//evil.example", "https://evil.example", "/\\evil.example"],
    fn(r) {
      let s = github.start(services.github, services.keys, r)
      let assert Ok(u) = uri.parse(s.url)
      let assert Some(q) = u.query
      let assert Ok(query) = uri.parse_query(q)
      let assert Ok(state) = list.key_find(query, "state")
      assert github.check_state(services.keys, state, s.nonce) == Ok("/") as r
    },
  )
}

pub fn unconfigured_github_is_unavailable_test() {
  let s = support.services()
  let services =
    context.Services(..s, github: context.GitHub(..s.github, client_id: ""))
  assert router.handle(simulate.request(Get, "/auth/github"), services).status
    == 503
}

pub fn web_sessions_test() {
  let services = support.services()
  let me = fn(services, access) {
    simulate.request(Get, "/api/v1/auth/me")
    |> with_cookie(session.access_cookie, access)
    |> router.handle(services)
  }
  let refresh = fn(services, secret) {
    simulate.request(Post, "/auth/refresh")
    |> with_cookie(session.refresh_cookie, secret)
    |> router.handle(services)
  }
  let pair = support.sign_in(services, 7, "lin")
  assert me(services, pair.access).status == 200

  // Forged and expired access tokens are refused.
  assert me(services, pair.access <> "x").status == 401
  assert me(services, "a.b.c").status == 401
  let short = context.Services(..services, access_ttl_ms: -1000)
  let expired = support.sign_in(short, 7, "lin")
  assert me(services, expired.access).status == 401

  // Refresh rotates: a new pair, the new access token works.
  let r1 = refresh(services, pair.refresh)
  assert r1.status == 200
  let access2 = cookie_value(r1, session.access_cookie)
  let refresh2 = cookie_value(r1, session.refresh_cookie)
  assert refresh2 != pair.refresh
  assert me(services, access2).status == 200
  // Only hashes are stored.
  let assert Ok(files) = { services.storage }.list(".kozo/sessions")
  assert list.length(files) == 3
  let assert Ok(_) =
    { services.storage }.read_all(model.session_path(id.sha256_hex(refresh2)))
  assert { services.storage }.read_all(".kozo/sessions/" <> refresh2 <> ".json")
    == Error(port.NotFound)

  // A concurrent refresh (two tabs) presents the old token moments after
  // rotation: refused with the cookies kept, nothing revoked.
  let twin = refresh(services, pair.refresh)
  assert twin.status == 409
  assert set_cookies(twin) == []
  let r2 = refresh(services, refresh2)
  assert r2.status == 200
  let refresh3 = cookie_value(r2, session.refresh_cookie)
  // Replaying a replaced token later means it leaked: the whole sign-in is
  // revoked, the newest refresh token included.
  let old_path = model.session_path(id.sha256_hex(pair.refresh))
  let assert Ok(Some(old)) =
    control.read(services.control, old_path, model.session_decoder())
  let assert Ok(Nil) =
    control.write(
      services.control,
      old_path,
      model.session_to_json(
        model.Session(
          ..old,
          rotated_at: old.rotated_at - session.reuse_grace_ms,
        ),
      ),
    )
  let replay = refresh(services, pair.refresh)
  assert replay.status == 401
  assert cookie_value(replay, session.refresh_cookie) == ""
  assert refresh(services, refresh3).status == 401
  // Other sign-ins are untouched.
  assert refresh(services, expired.refresh).status == 200

  // Sign-out revokes the refresh token and clears both cookies.
  let p3 = support.sign_in(services, 7, "lin")
  let out =
    simulate.request(Post, "/auth/logout")
    |> with_cookie(session.refresh_cookie, p3.refresh)
    |> router.handle(services)
  assert out.status == 200
  assert cookie_value(out, session.access_cookie) == ""
  assert cookie_value(out, session.refresh_cookie) == ""
  assert refresh(services, p3.refresh).status == 401
  assert refresh(services, "kozo_rt_unknown").status == 401
  assert refresh(services, "").status == 401

  // A restarted server (nothing but the storage) honours both tokens: the
  // signing key was created in the storage on first start and read back.
  let p4 = support.sign_in(services, 7, "lin")
  let restarted = support.services_on(services.storage, "http://127.0.0.1:9")
  assert signing.kid(restarted.keys) == signing.kid(services.keys)
  assert me(restarted, p4.access).status == 200
  assert refresh(restarted, p4.refresh).status == 200
}

pub fn signing_key_is_created_once_test() {
  let services = support.services()
  let assert Ok(text) = { services.storage }.read_all(signing.key_path)
  let again = support.services_on(services.storage, "http://127.0.0.1:9")
  assert { again.storage }.read_all(signing.key_path) == Ok(text)
  assert signing.kid(again.keys) == signing.kid(services.keys)
  // A token signed with a key this instance never had is refused.
  let other = support.services()
  let foreign = support.sign_in(other, 1, "lin")
  assert session.check_access(services.keys, foreign.access) == Error(Nil)
}

pub fn personal_access_tokens_test() {
  let services = support.services()
  let pair = support.sign_in(services, 7, "lin")
  let create = fn(cred, body) {
    simulate.request(Post, "/api/v1/tokens")
    |> cred
    |> simulate.json_body(body)
    |> router.handle(services)
  }
  let from_session = with_cookie(_, session.access_cookie, pair.access)
  let token_body = fn(name, scopes) {
    json.object([
      #("name", json.string(name)),
      #("scopes", json.array(scopes, json.string)),
    ])
  }

  // Issued from the web session; the secret is shown once.
  let r = create(from_session, token_body("agent", ["read"]))
  assert r.status == 200
  let read_pat = body_at(r, ["secret"], decode.string)
  let read_id = body_at(r, ["token", "id"], decode.string)
  assert string.starts_with(read_pat, "kozo_pat_")
  assert string.starts_with(
    read_pat,
    body_at(r, ["token", "prefix"], decode.string),
  )

  // Only the hash is stored.
  let assert Ok(stored) =
    { services.storage }.read_all(model.token_path(id.sha256_hex(read_pat)))
  let assert Ok(stored) = bit_array.to_string(stored)
  assert !string.contains(stored, read_pat)
  assert string.contains(stored, id.sha256_hex(read_pat))

  // The PAT authenticates as a bearer token, with its scopes only.
  let me =
    simulate.request(Get, "/api/v1/auth/me")
    |> bearer(read_pat)
    |> router.handle(services)
  assert me.status == 200
  assert body_at(me, ["scopes"], decode.list(decode.string)) == ["read"]
  let write =
    simulate.request(Post, "/api/v1/workspaces")
    |> bearer(read_pat)
    |> simulate.json_body(json.object([#("name", json.string("x"))]))
    |> router.handle(services)
  assert write.status == 403
  // A PAT is not a cookie.
  let as_cookie =
    simulate.request(Get, "/api/v1/auth/me")
    |> with_cookie(session.access_cookie, read_pat)
    |> router.handle(services)
  assert as_cookie.status == 401
  // A PAT without `admin` cannot mint tokens; an admin PAT cannot exceed
  // its own scopes.
  assert create(bearer(_, read_pat), token_body("more", ["read"])).status == 403
  let admin_pat =
    create(from_session, token_body("ops", ["read", "admin"]))
    |> body_at(["secret"], decode.string)
  assert create(bearer(_, admin_pat), token_body("w", ["write"])).status == 403
  assert create(bearer(_, admin_pat), token_body("r", ["read"])).status == 200
  // Bad input.
  assert create(from_session, token_body("x", ["root"])).status == 400
  assert create(from_session, token_body("", ["read"])).status == 400
  // Unknown bearer tokens are refused outright.
  let bogus =
    simulate.request(Get, "/api/v1/system/health")
    |> bearer("kozo_pat_nope")
    |> router.handle(services)
  assert bogus.status == 401
  // Anonymous callers can reach public operations only.
  assert router.handle(simulate.request(Get, "/api/v1/system/health"), services).status
    == 200
  assert router.handle(simulate.request(Get, "/api/v1/auth/me"), services).status
    == 401

  // token.list shows no secrets; revoke works at once.
  let listed =
    simulate.request(Get, "/api/v1/tokens")
    |> from_session
    |> router.handle(services)
  assert !string.contains(simulate.read_body(listed), read_pat)
  assert list.length(body_at(listed, ["tokens"], decode.list(decode.dynamic)))
    == 3
  let revoke =
    simulate.request(Delete, "/api/v1/tokens/" <> read_id)
    |> from_session
    |> router.handle(services)
  assert revoke.status == 200
  let after =
    simulate.request(Get, "/api/v1/auth/me")
    |> bearer(read_pat)
    |> router.handle(services)
  assert after.status == 401
  assert list.length(
      simulate.request(Get, "/api/v1/tokens")
      |> from_session
      |> router.handle(services)
      |> body_at(["tokens"], decode.list(decode.dynamic)),
    )
    == 2
  // Another user's token ids are not theirs to revoke.
  let other = support.sign_in(services, 8, "kai")
  let assert Ok(lin) = users.get(services.control, model.user_id(7))
  let assert [admin_hash, ..] = lin.token_hashes
  assert simulate.request(
      Delete,
      "/api/v1/tokens/" <> model.token_id(admin_hash),
    )
    |> with_cookie(session.access_cookie, other.access)
    |> router.handle(services)
    |> fn(r) { r.status }
    == 404
  let _ = None
  let _ = control.new
}

pub fn cross_site_cookie_writes_are_refused_test() {
  let services = support.services()
  let pair = support.sign_in(services, 9, "lin")
  let r =
    simulate.request(Post, "/api/v1/workspaces")
    |> with_cookie(session.access_cookie, pair.access)
    |> request.set_header("sec-fetch-site", "cross-site")
    |> simulate.json_body(json.object([#("name", json.string("x"))]))
    |> router.handle(services)
  assert r.status == 403
}
