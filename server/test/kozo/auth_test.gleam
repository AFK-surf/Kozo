//// GitHub OAuth against a mock GitHub over real HTTP, web sessions and
//// PATs (hash-only storage, scopes, revocation) through the router.

import gleam/bit_array
import gleam/dict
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
import kozo/auth/login
import kozo/auth/problem
import kozo/auth/provider
import kozo/auth/session
import kozo/auth/signing
import kozo/auth/tokens
import kozo/auth/upload
import kozo/auth/users
import kozo/http/router
import kozo/http/transport
import kozo/sim as simulate
import kozo/storage/port
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/support
import kozo/sync/state
import kozo/workspace/access
import kozo/workspace/workspace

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
  resp: Response(transport.Out),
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
  let assert Ok("true") = list.key_find(query, "allow_signup")
  let assert Ok(state) = list.key_find(query, "state")
  let nonce = cookie_value(start, provider.state_cookie)
  let assert Ok(nonce_cookie) =
    list.find(set_cookies(start), string.starts_with(_, provider.state_cookie))
  assert string.contains(nonce_cookie, "HttpOnly")

  let callback = fn(code, state, nonce) {
    simulate.request(
      Get,
      "/auth/github/callback?code="
        <> code
        <> "&state="
        <> uri.percent_encode(state),
    )
    |> with_cookie(provider.state_cookie, nonce)
    |> router.handle(services)
  }

  // Forged or cross-browser callbacks are refused before GitHub is asked,
  // without clearing kozo_oauth (so another tab's sign-in is not cancelled).
  let cross_browser = callback("good", state, "other-nonce")
  assert cross_browser.status == 400
  assert set_cookies(cross_browser) == []
  let forged_state = callback("good", state <> "x", nonce)
  assert forged_state.status == 400
  assert set_cookies(forged_state) == []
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
  assert body_at(me, ["user", "name"], decode.string) == "Lin"
  assert body_at(me, ["user", "email"], decode.string) == "lin@example.com"
  let user_id = body_at(me, ["user", "id"], decode.string)
  assert string.starts_with(user_id, "usr_")
  assert body_at(
      me,
      ["user", "identities"],
      decode.list(decode.at(["provider"], decode.string)),
    )
    == ["github"]
  // No provider account id or handle leaks into the user.
  let me_body = simulate.read_body(me)
  assert !string.contains(me_body, "github_id")
  assert !string.contains(me_body, "\"login\"")
  assert !string.contains(me_body, "subject")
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
  let me_again =
    simulate.request(Get, "/api/v1/auth/me")
    |> with_cookie(session.access_cookie, again.access)
    |> router.handle(services)
  assert body_at(me_again, ["user", "id"], decode.string) == user_id
  let assert Ok(users_dir) = { services.storage }.list(".kozo/users")
  assert list.map(users_dir, fn(e) { e.path })
    == [".kozo/users/" <> user_id <> ".json"]
  // The account is found through its identity file, named by the hash of
  // the subject.
  let assert Ok(links) = { services.storage }.list(".kozo/identities/github")
  assert list.map(links, fn(e) { e.path })
    == [".kozo/identities/github/" <> id.sha256_hex("4242") <> ".json"]
}

pub fn open_redirects_are_refused_test() {
  let services = support.services()
  list.each(
    ["//evil.example", "https://evil.example", "/\\evil.example"],
    fn(r) {
      let assert Ok(gh) = provider.find(services.providers, "github")
      let s = gh.start(services.keys, r)
      let assert Ok(u) = uri.parse(s.url)
      let assert Some(q) = u.query
      let assert Ok(query) = uri.parse_query(q)
      let assert Ok(state) = list.key_find(query, "state")
      assert provider.check_state(services.keys, "github", state, s.nonce)
        == Ok("/")
        as r
    },
  )
}

pub fn unconfigured_or_unknown_providers_are_not_found_test() {
  let services = context.Services(..support.services(), providers: [])
  assert router.handle(simulate.request(Get, "/auth/github"), services).status
    == 404
  assert router.handle(
      simulate.request(Get, "/auth/github/callback?code=good&state=x"),
      services,
    ).status
    == 404
  let services = support.services()
  assert router.handle(simulate.request(Get, "/auth/nope"), services).status
    == 404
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
    control.update(
      services.control,
      old_path,
      model.session_decoder(),
      model.session_to_json,
      fn(error) { error },
      fn(_) {
        Ok(#(
          control.Put(
            model.Session(
              ..old,
              rotated_at: old.rotated_at - session.reuse_grace_ms,
            ),
          ),
          Nil,
        ))
      },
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
    simulate.request(Post, "/api/v1/sync/tokens")
    |> cred
    |> simulate.json_body(body)
    |> router.handle(services)
  }
  let from_session = with_cookie(_, session.access_cookie, pair.access)
  let token_body = fn(name, scopes) {
    json.object([
      #("name", json.string(name)),
      #("scopes", json.array(scopes, json.string)),
      #("operation_id", json.string(id.new("test_op"))),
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
    simulate.request(Post, "/api/v1/sync/workspaces")
    |> bearer(read_pat)
    |> simulate.json_body(
      json.object([
        #("name", json.string("x")),
        #("creation_id", json.string("x")),
      ]),
    )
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
  let assert Ok(lin_access) = session.check_access(services.keys, pair.access)
  let assert Ok(lin) = users.get(services.control, lin_access.user_id)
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
    simulate.request(Post, "/api/v1/sync/workspaces")
    |> with_cookie(session.access_cookie, pair.access)
    |> request.set_header("sec-fetch-site", "cross-site")
    |> simulate.json_body(
      json.object([
        #("name", json.string("x")),
        #("creation_id", json.string("x")),
      ]),
    )
    |> router.handle(services)
  assert r.status == 403
}

// ---------------------------------------------------------------- providers

/// A second sign-in provider made only of the `AuthProvider` interface: its
/// "IdP" signs whoever the code names in, with subjects that are not
/// GitHub-like (`lin@example.com|idp-1`).
fn demo_provider(answers_as: String) -> provider.AuthProvider {
  provider.AuthProvider(
    id: "oidc_demo",
    label: "Demo OIDC",
    start: fn(keys, return_to) {
      let #(state, nonce) = provider.new_state(keys, "oidc_demo", return_to)
      provider.Start(
        url: "https://idp.example/authorize?state=" <> uri.percent_encode(state),
        nonce:,
      )
    },
    finish: fn(code) {
      case code {
        "bad" -> Error(problem.Invalid("the IdP refused the code"))
        _ ->
          Ok(provider.ExternalProfile(
            provider: answers_as,
            subject: code <> "|idp-1",
            name: "Lin",
            email: "lin@example.com",
            avatar_url: "",
          ))
      }
    },
  )
}

fn with_demo(services: context.Services, answers_as: String) {
  context.Services(
    ..services,
    providers: list.append(services.providers, [demo_provider(answers_as)]),
  )
}

/// Start a sign-in at `/auth/{id}`: `#(state, nonce)`.
fn start_at(services, id: String) -> #(String, String) {
  let start = router.handle(simulate.request(Get, "/auth/" <> id), services)
  assert start.status == 303
  let assert Ok(u) = uri.parse(header(start, "location"))
  let assert Some(q) = u.query
  let assert Ok(query) = uri.parse_query(q)
  let assert Ok(state) = list.key_find(query, "state")
  #(state, cookie_value(start, provider.state_cookie))
}

fn callback_at(services, id: String, code: String, state: String, nonce) {
  simulate.request(
    Get,
    "/auth/"
      <> id
      <> "/callback?code="
      <> uri.percent_encode(code)
      <> "&state="
      <> uri.percent_encode(state),
  )
  |> with_cookie(provider.state_cookie, nonce)
  |> router.handle(services)
}

fn me_of(services, resp: Response(transport.Out)) {
  simulate.request(Get, "/api/v1/auth/me")
  |> with_cookie(
    session.access_cookie,
    cookie_value(resp, session.access_cookie),
  )
  |> router.handle(services)
}

pub fn providers_are_listed_test() {
  let list_providers = fn(services) {
    let resp =
      router.handle(simulate.request(Get, "/api/v1/auth/providers"), services)
    assert resp.status == 200
    body_at(
      resp,
      ["providers"],
      decode.list({
        use id <- decode.field("id", decode.string)
        use label <- decode.field("label", decode.string)
        use kind <- decode.field("kind", decode.string)
        assert kind == "oauth"
        use url <- decode.field("login_url", decode.string)
        decode.success(#(id, label, url))
      }),
    )
  }
  let services = support.services()
  // Anonymous: the sign-in page needs it before anyone signs in.
  assert list_providers(services) == [#("github", "GitHub", "/auth/github")]
  assert list_providers(with_demo(services, "oidc_demo"))
    == [
      #("github", "GitHub", "/auth/github"),
      #("oidc_demo", "Demo OIDC", "/auth/oidc_demo"),
    ]
  assert list_providers(context.Services(..services, providers: [])) == []
}

pub fn a_second_provider_needs_no_core_change_test() {
  let services = with_demo(support.services(), "oidc_demo")
  let #(state, nonce) = start_at(services, "oidc_demo")
  assert callback_at(services, "oidc_demo", "bad", state, nonce).status == 400
  let done = callback_at(services, "oidc_demo", "lin", state, nonce)
  assert done.status == 303
  let me = me_of(services, done)
  assert me.status == 200
  let user_id = body_at(me, ["user", "id"], decode.string)
  assert string.starts_with(user_id, "usr_")
  assert body_at(
      me,
      ["user", "identities"],
      decode.list(decode.at(["provider"], decode.string)),
    )
    == ["oidc_demo"]
  // Its subject has characters no file name may have; the file is its hash.
  let assert Ok(links) = { services.storage }.list(".kozo/identities/oidc_demo")
  assert list.map(links, fn(e) { e.path })
    == [".kozo/identities/oidc_demo/" <> id.sha256_hex("lin|idp-1") <> ".json"]
  // Signing in again is the same user.
  let #(state, nonce) = start_at(services, "oidc_demo")
  let again = callback_at(services, "oidc_demo", "lin", state, nonce)
  assert body_at(me_of(services, again), ["user", "id"], decode.string)
    == user_id
  // The same person through GitHub is another account: nothing links them
  // by name or email.
  let gh = support.sign_in(services, 4242, "Lin")
  let gh_me =
    simulate.request(Get, "/api/v1/auth/me")
    |> with_cookie(session.access_cookie, gh.access)
    |> router.handle(services)
  assert body_at(gh_me, ["user", "id"], decode.string) != user_id
}

pub fn a_state_only_works_at_its_own_provider_test() {
  let #(gh_url, mock) = start_mock(profile)
  let services = with_demo(support.services_with(gh_url), "oidc_demo")
  // A GitHub state delivered to the demo provider's callback, and back.
  let #(gh_state, gh_nonce) = start_at(services, "github")
  let #(demo_state, demo_nonce) = start_at(services, "oidc_demo")
  assert callback_at(services, "oidc_demo", "lin", gh_state, gh_nonce).status
    == 400
  assert callback_at(services, "github", "good", demo_state, demo_nonce).status
    == 400
  assert mock_requests(mock) == []
  // Each works where it was started.
  assert callback_at(services, "github", "good", gh_state, gh_nonce).status
    == 303
  assert callback_at(services, "oidc_demo", "lin", demo_state, demo_nonce).status
    == 303
  // And the check itself names the provider.
  assert provider.check_state(services.keys, "github", demo_state, demo_nonce)
    == Error("this sign-in was started with another provider")
}

pub fn a_provider_cannot_sign_in_another_providers_accounts_test() {
  // A demo provider that claims to answer for GitHub accounts.
  let services = with_demo(support.services(), "github")
  let #(state, nonce) = start_at(services, "oidc_demo")
  assert callback_at(services, "oidc_demo", "4242", state, nonce).status == 400
  assert result_paths({ services.storage }.list(".kozo/identities/github"))
    == []
}

fn result_paths(
  r: Result(List(port.Entry), port.StorageError),
) -> List(String) {
  case r {
    Ok(entries) -> list.map(entries, fn(e) { e.path })
    Error(_) -> []
  }
}

pub fn names_are_not_unique_test() {
  let services = support.services()
  let lin_a = support.ctx(services, support.sign_in(services, 1, "Lin"))
  let lin_b = support.ctx(services, support.sign_in(services, 2, "Lin"))
  let assert Some(a) = lin_a.user
  let assert Some(b) = lin_b.user
  assert a.id != b.id
  assert a.name == "Lin" && b.name == "Lin"
  // Both are members of one workspace, told apart by id.
  let assert Ok(ws) =
    workspace.create_sync(lin_a, "Shared", "same-display-name-test")
  let assert Ok(view) = access.resolve(lin_a, ws.id, model.Owner)
  let guard =
    workspace.WriteGuard(
      "test-same-name-invite",
      state.revision(view),
      state.cursor(view),
    )
  let assert Ok(#(_, secret)) =
    workspace.create_invite_guarded(lin_a, ws.id, model.Member, 3600, guard)
  let assert Ok(_) = workspace.accept_invite(lin_b, secret)
  let members =
    simulate.request(Get, "/api/v1/workspaces/" <> ws.id <> "/members")
    |> with_cookie(
      session.access_cookie,
      support.sign_in(services, 1, "Lin").access,
    )
    |> router.handle(services)
  assert members.status == 200
  let body = simulate.read_body(members)
  assert !string.contains(body, "\"login\"")
  assert !string.contains(body, "github_id")
  assert body_at(
      members,
      ["members"],
      decode.list({
        use name <- decode.field("name", decode.string)
        use email <- decode.field("email", decode.string)
        decode.success(#(name, email))
      }),
    )
    |> list.sort(fn(x, y) { string.compare(x.1, y.1) })
    == [#("Lin", "Lin@example.com"), #("Lin", "Lin@example.com")]
}

pub fn sign_in_refreshes_only_given_fields_test() {
  let services = support.services()
  let p =
    provider.ExternalProfile(
      "github",
      "77",
      "Lin",
      "lin@example.com",
      "https://avatars.example.com/77",
    )
  let assert Ok(#(first, _)) = login.sign_in(services, p)
  let assert Ok(#(again, _)) =
    login.sign_in(
      services,
      provider.ExternalProfile(..p, name: "Lin Wu", email: "", avatar_url: ""),
    )
  assert again.id == first.id
  assert again.name == "Lin Wu"
  assert again.email == "lin@example.com"
  assert again.avatar_url == "https://avatars.example.com/77"
  let assert [identity] = again.identities
  assert identity.display == "Lin Wu"
  assert identity.linked_at == first.created_at
}

// ---------------------------------------------------------------- allowlist

pub fn github_parse_allowed_users_test() {
  assert github.parse_allowed_users(None) == None
  assert github.parse_allowed_users(Some(
      " LIN , @Octo-Cat , Lin_Corp , id:4242 , ID: 007 ",
    ))
    == Some([
      github.Login("lin"),
      github.Login("octo-cat"),
      github.Login("lin_corp"),
      github.Id("4242"),
      github.Id("7"),
    ])
  // Blank, punctuation-only, or malformed entries stay Some([]) (fail-closed).
  assert github.parse_allowed_users(Some(" ,  , ")) == Some([])
  assert github.parse_allowed_users(Some("id:abc, @, @@lin, lin wu, id:"))
    == Some([])
  assert github.parse_allowed_users(Some("id:0, id:-1, id:+1, id:00"))
    == Some([])
}

fn start_github(services: context.Services) -> #(String, String, String) {
  let start = router.handle(simulate.request(Get, "/auth/github"), services)
  assert start.status == 303
  let assert Ok(u) = uri.parse(header(start, "location"))
  let assert Some(q) = u.query
  let assert Ok(query) = uri.parse_query(q)
  let assert Ok(state) = list.key_find(query, "state")
  let assert Ok(allow_signup) = list.key_find(query, "allow_signup")
  #(state, cookie_value(start, provider.state_cookie), allow_signup)
}

pub fn github_allowlist_allows_matching_login_and_id_test() {
  // Case-insensitive login matching (both `LIN` and `@Lin`) + allow_signup=false.
  list.each(["LIN", "@Lin", "octocat, @Lin"], fn(raw) {
    let #(gh_url, _mock) = start_mock(profile)
    let services = support.services_with_allowlist(gh_url, Some(raw))
    let #(state, nonce, allow_signup) = start_github(services)
    assert allow_signup == "false" as raw
    let done = callback_at(services, "github", "good", state, nonce)
    assert done.status == 303 as raw
    let me = me_of(services, done)
    assert me.status == 200
    assert body_at(me, ["user", "name"], decode.string) == "Lin"
  })

  // Numeric id matching survives a GitHub login rename.
  let renamed =
    "{\"id\":4242,\"login\":\"lin-renamed\",\"name\":\"Lin\",\"email\":null,\"avatar_url\":\"\"}"
  let #(gh_url, _mock) = start_mock(renamed)
  let services = support.services_with_allowlist(gh_url, Some("id:4242"))
  let #(state, nonce, allow_signup) = start_github(services)
  assert allow_signup == "false"
  let done = callback_at(services, "github", "good", state, nonce)
  assert done.status == 303
  assert me_of(services, done).status == 200
}

pub fn github_allowlist_numeric_login_does_not_match_id_rule_test() {
  let numeric_login =
    "{\"id\":4242,\"login\":\"9999\",\"name\":\"Nine\",\"email\":null,\"avatar_url\":\"\"}"
  let #(gh_url, mock) = start_mock(numeric_login)
  let services = support.services_with_allowlist(gh_url, Some("id:9999"))
  let #(state, nonce, allow_signup) = start_github(services)
  assert allow_signup == "false"
  let denied = callback_at(services, "github", "good", state, nonce)
  assert denied.status == 403
  assert !list.any(mock_requests(mock), fn(r) { r.1 == "/api/user/emails" })
  assert result_paths({ services.storage }.list(".kozo/users")) == []

  // Matching by Login("9999") works.
  let #(gh_url2, _mock2) = start_mock(numeric_login)
  let services2 = support.services_with_allowlist(gh_url2, Some("9999"))
  let #(state2, nonce2, _) = start_github(services2)
  assert callback_at(services2, "github", "good", state2, nonce2).status == 303
}

pub fn github_allowlist_denies_unlisted_and_fail_closed_test() {
  let assert_denied = fn(raw: String) {
    let #(gh_url, mock) = start_mock(profile)
    let services = support.services_with_allowlist(gh_url, Some(raw))
    let #(state, nonce, allow_signup) = start_github(services)
    assert allow_signup == "false" as raw
    let denied = callback_at(services, "github", "good", state, nonce)
    assert denied.status == 403 as raw

    // Does not call /user/emails for a rejected user.
    assert list.any(mock_requests(mock), fn(r) { r.1 == "/api/user" })
    assert !list.any(mock_requests(mock), fn(r) { r.1 == "/api/user/emails" })

    // Clears kozo_oauth nonce cookie and sets no session cookies.
    let cookies = set_cookies(denied)
    let assert Ok(state_clear) =
      list.find(cookies, string.starts_with(_, provider.state_cookie <> "="))
    assert string.contains(state_clear, "Max-Age=0")
    assert cookie_value(denied, provider.state_cookie) == ""
    assert !list.any(cookies, string.starts_with(
      _,
      session.access_cookie <> "=",
    ))
    assert !list.any(cookies, string.starts_with(
      _,
      session.refresh_cookie <> "=",
    ))

    // Does not leak allowlist entries in the response body.
    let body = simulate.read_body(denied)
    assert !string.contains(body, "octocat")

    // Zero user, identity, or workspace created in storage.
    assert result_paths({ services.storage }.list(".kozo/users")) == []
    assert result_paths({ services.storage }.list(".kozo/identities/github"))
      == []
    assert result_paths({ services.storage }.list(".kozo/workspaces")) == []
  }

  // Unlisted user.
  assert_denied("octocat, id:9999")
  // Fail-closed: non-empty blank/invalid allowlist denies everyone.
  assert_denied(" , ")
  assert_denied("id:abc, id:0, id:-1, id:+1")
}

pub fn token_issuance_replay_returns_only_the_original_metadata_test() {
  let services = support.services()
  let owner = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, owner)
  let assert Ok(issued) =
    tokens.create_once(ctx, "fixture", [model.ScopeRead], None, "request1")
  let assert Error(problem.Conflict(_)) =
    tokens.create_once(ctx, "fixture", [model.ScopeRead], None, "request1")
  assert tokens.status(ctx, "request1") == Ok(issued.token)
  let assert Error(problem.Conflict(_)) =
    tokens.create_once(ctx, "different", [model.ScopeRead], None, "request1")
  let other = support.sign_in(services, 2, "kai")
  let assert Error(problem.Missing(_)) =
    tokens.status(support.ctx(services, other), "request1")
  let assert Ok(Nil) = tokens.revoke(ctx, issued.token.id)
  let assert Ok(revoked) = tokens.status(ctx, "request1")
  assert revoked.revoked
  let assert Error(problem.Unauthenticated(_)) =
    tokens.authenticate(ctx, issued.secret)
}

pub fn a_logged_out_family_fails_revalidation_on_existing_context_test() {
  let services = support.services()
  let owner = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, owner)
  assert context.revalidate(ctx) == Ok(Nil)
  let assert Ok(Some(_)) = session.sign_out(services.control, owner.refresh)
  let assert Error(problem.Unauthenticated(_)) = context.revalidate(ctx)
}

pub fn upload_ticket_redeem_requires_a_current_session_test() {
  let services = support.services()
  let pair = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, pair)
  let assert Ok(issued) = upload.issue(ctx, "doc.create", dict.new())
  let url_field = {
    use url <- decode.field("url", decode.string)
    decode.success(url)
  }
  let assert Ok(url) = json.parse(json.to_string(issued), url_field)
  let assert Ok(#(_, token)) = string.split_once(url, "?ticket=")
  let assert Ok(ticket) = upload.verify(services, token)
  let assert Ok(_) = upload.redeem(services, ticket)

  let assert Ok(Some(_)) = session.sign_out(services.control, pair.refresh)
  let assert Ok(ticket) = upload.verify(services, token)
  let assert Error(problem.Unauthenticated(_)) = upload.redeem(services, ticket)
}

pub fn oauth_return_path_accepts_only_same_site_paths_test() {
  list.each(
    ["//other.example", "/\t/path", "/\r\nheader", "/a\\b", "/\u{7f}"],
    fn(path) {
      assert provider.safe_return(path) == "/"
    },
  )
  let path = "/w/ws/doc?invite=abc"
  assert provider.safe_return(path) == path
}

/// Fixed bytes from the existing kid.payload.HMAC format, independent of
/// the signer used to create new sessions.
pub fn signing_wire_compatibility_test() {
  let assert Ok(ring) =
    json.parse(
      "{\"kid\":\"fixture\",\"key\":\"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\"}",
      signing.key_decoder(),
    )
  let token =
    "fixture.aGVsbG8g5LiW55WM.V_H_P7VXijcObv2lDD19kY6SmOYNjPvssLN7CkrWxmA"
  assert signing.sign(ring, "hello 世界") == token
  assert signing.verify(ring, token) == Ok("hello 世界")
  assert signing.verify(ring, token <> "=") == Error(Nil)
}
