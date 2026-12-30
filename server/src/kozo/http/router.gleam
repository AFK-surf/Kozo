//// HTTP routing.  Business routes exist only as entries of `ops.all()`;
//// everything else is one of the `Infra` routes listed in `infra_routes`,
//// which `route_parity_test` holds to the AGENTS.md §1.4 whitelist.
////
//// The router speaks `kozo/http/transport` only: the native server carries it
//// over `mist` (`kozo/http/mist_adapter`) and the Workers build over the host's
//// `beamc:ingress/1` (`kozo_workers/ingress`), so every route,
//// credential check and operation exists once, here.

import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http.{type Method, Get, Head, Post, Put}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{type AuthContext, type Services, AuthContext}
import kozo/auth/login
import kozo/auth/password
import kozo/auth/problem as auth_problem
import kozo/auth/provider
import kozo/auth/session
import kozo/auth/tokens
import kozo/auth/users
import kozo/doc/service
import kozo/events/hubs
import kozo/events/sse
import kozo/http/transport.{type In, type Reply}
import kozo/http/web
import kozo/mcp
import kozo/media/http as media_http
import kozo/openapi
import kozo/ops.{type Op}
import kozo/share/html
import kozo/share/http as share_http
import kozo/share/share
import kozo/share/store as share_store
import kozo/store/control
import kozo/store/model
import kozo/workspace/access

pub type Infra {
  Healthz
  OpenApi
  Mcp
  /// `GET /auth/{provider}` and its callback, for every sign-in provider.
  SignIn
  SignInCallback
  /// `POST /auth/password`: the instance password (`kozo/auth/password`).
  PasswordSignIn
  Refresh
  Logout
  /// Raw media bytes, streamed both ways.
  AssetUpload
  AssetDownload
  /// Server-sent events of a workspace.
  Events
  /// The public share routes.
  SharePage
  ShareAsset
  /// The web app: its files (`kozo/http/web`), and its page for any other
  /// `GET` path outside the server's own prefixes.
  WebApp
}

pub type Route {
  OpRoute(op: Op, path_args: List(#(String, String)))
  InfraRoute(kind: Infra, path_args: List(#(String, String)))
  MethodNotAllowed(allowed: List(Method))
  NotFound
}

pub fn infra_routes() -> List(#(Method, String, Infra)) {
  [
    #(Get, "/healthz", Healthz),
    #(Get, "/api/v1/openapi.json", OpenApi),
    #(Post, "/mcp", Mcp),
    #(Get, "/auth/{provider}", SignIn),
    #(Get, "/auth/{provider}/callback", SignInCallback),
    #(Post, "/auth/password", PasswordSignIn),
    #(Post, "/auth/refresh", Refresh),
    #(Post, "/auth/logout", Logout),
    #(Put, "/api/v1/workspaces/{workspace_id}/assets", AssetUpload),
    #(Get, "/api/v1/workspaces/{workspace_id}/assets/{hash}", AssetDownload),
    #(Get, "/api/v1/workspaces/{workspace_id}/events", Events),
    #(Get, "/s/{token}", SharePage),
    #(Get, "/s/{token}/assets/{hash}", ShareAsset),
    // Any other `GET` outside `server_prefixes` is the web app's too
    // (`web_app`): its files, else its page.
    #(Get, "/", WebApp),
  ]
}

/// First path segments that belong to the server: never a page of the web app.
pub const server_prefixes = ["api", "auth", "mcp", "s", "healthz"]

/// The only place a request path is turned into behaviour.
pub fn route(method: Method, segments: List(String)) -> Route {
  let infra =
    list.filter_map(infra_routes(), fn(r) {
      let #(m, path, kind) = r
      match(path, segments)
      |> result.map(fn(args) { #(m, InfraRoute(kind, args)) })
    })
  let business =
    list.filter_map(ops.all(), fn(op) {
      match(op.path, segments)
      |> result.map(fn(args) { #(op.method, OpRoute(op, args)) })
    })
  let candidates = list.append(infra, business)
  case list.key_find(candidates, method), candidates {
    Ok(found), _ -> found
    Error(_), [] -> web_app(method, segments)
    Error(_), _ -> MethodNotAllowed(list.map(candidates, fn(c) { c.0 }))
  }
}

/// A `GET` outside `server_prefixes` is the web app's, with the whole path.
fn web_app(method: Method, segments: List(String)) -> Route {
  case method, segments {
    Get, [first, ..] ->
      case list.contains(server_prefixes, first) {
        True -> NotFound
        False ->
          InfraRoute(WebApp, [#("path", "/" <> string.join(segments, "/"))])
      }
    Get, [] -> InfraRoute(WebApp, [#("path", "/")])
    _, _ -> NotFound
  }
}

/// Match request segments against a `/a/{b}/c` template.
fn match(
  template: String,
  segments: List(String),
) -> Result(List(#(String, String)), Nil) {
  let wanted = string.split(template, "/") |> list.drop(1)
  use pairs <- result.try(list.strict_zip(wanted, segments))
  list.try_map(pairs, fn(pair) {
    let #(want, got) = pair
    case string.starts_with(want, "{") && string.ends_with(want, "}") {
      True ->
        Ok(Some(#(want |> string.drop_start(1) |> string.drop_end(1), got)))
      False if want == got -> Ok(None)
      False -> Error(Nil)
    }
  })
  |> result.map(option.values)
}

/// The request path as segments: the one place a path is read.
fn segments(req: request.Request(body)) -> List(String) {
  request.path_segments(req)
}

fn arg(args: List(#(String, String)), name: String) -> String {
  list.key_find(args, name) |> result.unwrap("")
}

/// A workspace the caller may use with `scope`, for the streamed routes: the
/// same credentials and the same roles as the operations.
fn streaming(
  req: In,
  services: Services,
  args: List(#(String, String)),
  scope: model.Scope,
  next: fn(service.Workspace) -> Reply,
) -> Reply {
  let ws_id = arg(args, "workspace_id")
  let allowed = {
    use ctx <- result.try(identify(req, services))
    use _ <- result.try(
      context.check(ctx, context.Authenticated(scope))
      |> result.map_error(refusal),
    )
    access.storage(ctx, ws_id, model.Member) |> result.map_error(refusal)
  }
  case allowed {
    Ok(storage) ->
      next(service.workspace(ws_id, storage, fn(_) { Nil }, fn(_) { Ok(Nil) }))
    Error(Refusal(status:, code:, message:, headers:)) ->
      list.fold(
        headers,
        media_http.problem(status, code, message),
        fn(resp, header) { response.set_header(resp, header.0, header.1) },
      )
  }
}

fn refusal(problem: auth_problem.Problem) -> Refusal {
  let #(status, code, message) = ops.failure_status(ops.from_problem(problem))
  Refusal(status:, code:, message:, headers: [])
}

/// A public share: no credentials, the token is the capability.
fn shared(req: In, services: Services, found: share.Route) -> Reply {
  share_http.handle(
    req,
    share_store.shares(services.control),
    fn(ws_id) {
      // A deleted workspace keeps its files but shares nothing.
      use _ <- result.map(
        access.read(services.control, ws_id)
        |> result.map_error(fn(e) {
          case e {
            auth_problem.Missing(_) -> share.NotFound
            other -> share.Store(string.inspect(other))
          }
        }),
      )
      service.workspace(
        ws_id,
        context.workspace_storage(services.storage, ws_id),
        fn(_) { Nil },
        fn(_) { Ok(Nil) },
      )
    },
    // The share page uses the same self-hosted fonts as the app.
    share.Site(origin: services.public_url, fonts_href: web.fonts_css),
    found,
  )
}

/// Answer a request.  Media, events and shares stream (`transport.Pieces`,
/// `transport.Events`), so that nothing large is ever held whole; everything
/// else is an ordinary request and response.  Transports wrap this in
/// `transport.rescue`, which answers a crash with 500.
pub fn handle(req: In, services: Services) -> Reply {
  case req.method {
    Head -> without_body(dispatch(request.set_method(req, Get), services))
    _ -> dispatch(req, services)
  }
}

/// A `HEAD`: what the `GET` answers, its status and headers and the length of
/// its body, without the body.  What the `GET` reads to answer is read the
/// same (a small file whole, a range); only a file sent in `Pieces` is never
/// read, and an event stream never opened, as both happen only as a transport
/// sends them.  A 204 or 304 has no length.
fn without_body(reply: Reply) -> Reply {
  let reply = case reply.status, reply.body {
    204, _ | 304, _ -> reply
    _, transport.Bytes(tree) -> length(reply, bytes_tree.byte_size(tree))
    _, transport.Pieces(size:, ..) -> length(reply, size)
    _, transport.Events(..) -> reply
  }
  response.set_body(reply, transport.Bytes(bytes_tree.new()))
}

fn length(reply: Reply, size: Int) -> Reply {
  response.set_header(reply, "content-length", int.to_string(size))
}

fn dispatch(req: In, services: Services) -> Reply {
  case route(req.method, segments(req)) {
    InfraRoute(AssetUpload, args) -> {
      use ws <- streaming(req, services, args, model.ScopeWrite)
      media_http.upload(req, ws.storage, services.max_asset_bytes)
    }
    InfraRoute(AssetDownload, args) -> {
      use ws <- streaming(req, services, args, model.ScopeRead)
      media_http.download(req, ws.storage, arg(args, "hash"))
    }
    InfraRoute(Events, args) -> {
      use _ <- streaming(req, services, args, model.ScopeRead)
      case hubs.listen(services.events, arg(args, "workspace_id")) {
        Ok(hub) -> sse.stream(req, hub, sse.default_keepalive_ms)
        Error(_) ->
          media_http.problem(503, "unavailable", "events are not available")
      }
    }
    InfraRoute(SharePage, args) ->
      shared(
        req,
        services,
        share.page_route(arg(args, "token"), share_http.accept(req)),
      )
    InfraRoute(ShareAsset, args) ->
      shared(req, services, share.Asset(arg(args, "token"), arg(args, "hash")))
    InfraRoute(Healthz, _) -> text(200, "ok")
    InfraRoute(OpenApi, _) -> respond(200, openapi.document())
    InfraRoute(Mcp, _) -> {
      use ctx <- authenticated(req, services)
      use body <- string_body(req, transport.default_max_body_bytes)
      case mcp.handle(body, ctx) {
        #(status, Some(answer)) -> respond(status, answer)
        #(status, None) -> empty(status)
      }
    }
    InfraRoute(SignIn, args) -> sign_in_start(req, services, args)
    InfraRoute(SignInCallback, args) -> sign_in_callback(req, services, args)
    InfraRoute(PasswordSignIn, _) -> password_sign_in(req, services)
    InfraRoute(Refresh, _) -> refresh(req, services)
    InfraRoute(Logout, _) -> logout(req, services)
    InfraRoute(WebApp, args) -> web.serve(req, arg(args, "path"))
    OpRoute(op, path_args) -> {
      use ctx <- authenticated(req, services)
      run_op(req, ctx, op, path_args, services.max_op_body_bytes)
    }
    MethodNotAllowed(allowed) -> method_not_allowed(allowed)
    NotFound -> problem(404, "not_found", "no such route")
  }
}

// ---------------------------------------------------------------- credentials

type Presented {
  Bearer(String)
  AccessCookie(String)
  Nothing
}

fn presented(req: request.Request(body)) -> Presented {
  case request.get_header(req, "authorization") {
    Ok(value) ->
      case string.split_once(value, " ") {
        Ok(#(scheme, secret)) ->
          case string.lowercase(scheme) {
            "bearer" -> Bearer(string.trim(secret))
            _ -> Bearer("")
          }
        Error(_) -> Bearer("")
      }
    Error(_) ->
      case cookie_of(req, session.access_cookie) {
        Ok(token) -> AccessCookie(token)
        Error(_) -> Nothing
      }
  }
}

fn cookie_of(req: request.Request(body), name: String) -> Result(String, Nil) {
  list.key_find(request.get_cookies(req), name)
}

/// A request turned away before any operation ran.
type Refusal {
  Refusal(
    status: Int,
    code: String,
    message: String,
    headers: List(#(String, String)),
  )
}

/// The caller's `AuthContext`.  A bearer token that is not valid is refused
/// outright (401) rather than treated as anonymous; an expired access
/// cookie is anonymous (the browser refreshes it).  Cookie-authenticated
/// writes from another site are refused (on top of `SameSite=Lax`).
fn identify(
  req: request.Request(body),
  services: Services,
) -> Result(AuthContext, Refusal) {
  let anonymous = context.anonymous(services)
  case presented(req) {
    Nothing -> Ok(anonymous)
    Bearer(secret) ->
      case tokens.authenticate(anonymous, secret) {
        Ok(#(user, token)) ->
          Ok(
            AuthContext(
              ..anonymous,
              user: Some(user),
              via: context.PersonalToken(token),
              token_scopes: token.scopes,
            ),
          )
        Error(auth_problem.Unauthenticated(message)) ->
          Error(
            Refusal(401, "unauthenticated", message, [
              #("www-authenticate", "Bearer"),
            ]),
          )
        // The storage could not say: the token may well be good.
        Error(e) -> Error(refusal(e))
      }
    AccessCookie(token) ->
      case
        req.method != Get
        && request.get_header(req, "sec-fetch-site") == Ok("cross-site")
      {
        True ->
          Error(Refusal(403, "forbidden", "cross-site request refused", []))
        False ->
          case session.check_access(services.keys, token) {
            Error(_) -> Ok(anonymous)
            Ok(access) ->
              case users.get(services.control, access.user_id) {
                Ok(user) ->
                  Ok(
                    AuthContext(
                      ..anonymous,
                      user: Some(user),
                      via: context.WebSession(access.sid),
                      token_scopes: context.all_scopes,
                    ),
                  )
                Error(auth_problem.Missing(_)) -> Ok(anonymous)
                Error(e) -> Error(refusal(e))
              }
          }
      }
  }
}

fn authenticated(
  req: In,
  services: Services,
  next: fn(AuthContext) -> Reply,
) -> Reply {
  case identify(req, services) {
    Ok(ctx) -> next(ctx)
    Error(Refusal(status:, code:, message:, headers:)) ->
      list.fold(headers, problem(status, code, message), fn(resp, header) {
        response.set_header(resp, header.0, header.1)
      })
  }
}

// ---------------------------------------------------------------- web sign-in

fn cookie(name: String, value: String, path: String, max_age_s: Int) -> String {
  name
  <> "="
  <> value
  <> "; Path="
  <> path
  <> "; HttpOnly; Secure; SameSite=Lax; Max-Age="
  <> int.to_string(max_age_s)
}

/// The two `Set-Cookie` headers of a new pair.
fn with_pair(resp: Reply, services: Services, pair: session.Pair) -> Reply {
  resp
  |> response.prepend_header(
    "set-cookie",
    cookie(
      session.access_cookie,
      pair.access,
      "/",
      services.access_ttl_ms / 1000,
    ),
  )
  |> response.prepend_header(
    "set-cookie",
    cookie(
      session.refresh_cookie,
      pair.refresh,
      "/auth",
      services.refresh_ttl_ms / 1000,
    ),
  )
}

fn clear_pair(resp: Reply) -> Reply {
  resp
  |> response.prepend_header(
    "set-cookie",
    cookie(session.access_cookie, "", "/", 0),
  )
  |> response.prepend_header(
    "set-cookie",
    cookie(session.refresh_cookie, "", "/auth", 0),
  )
}

fn lifetimes(services: Services) -> session.Lifetimes {
  session.Lifetimes(services.access_ttl_ms, services.refresh_ttl_ms)
}

/// The enabled provider a `/auth/{provider}` route names.
fn provider_of(
  services: Services,
  args: List(#(String, String)),
) -> Result(provider.AuthProvider, Nil) {
  list.key_find(args, "provider")
  |> result.try(provider.find(services.providers, _))
}

fn sign_in_start(
  req: In,
  services: Services,
  args: List(#(String, String)),
) -> Reply {
  case provider_of(services, args) {
    Error(_) -> problem(404, "not_found", "no such sign-in provider")
    Ok(p) -> {
      let return_to =
        list.key_find(query(req), "return_to") |> result.unwrap("/")
      let start = p.start(services.keys, return_to)
      redirect(start.url)
      |> response.set_header(
        "set-cookie",
        cookie(provider.state_cookie, start.nonce, "/auth", 600),
      )
    }
  }
}

fn sign_in_callback(
  req: In,
  services: Services,
  args: List(#(String, String)),
) -> Reply {
  case provider_of(services, args) {
    Error(_) -> problem(404, "not_found", "no such sign-in provider")
    Ok(p) -> finish_sign_in(req, services, p)
  }
}

fn finish_sign_in(
  req: In,
  services: Services,
  p: provider.AuthProvider,
) -> Reply {
  let query = query(req)
  let nonce = cookie_of(req, provider.state_cookie) |> result.unwrap("")
  let fail_html = fn(status: Int, reason: String) {
    html_response(
      "<!doctype html><title>Sign-in failed</title><p>Sign-in failed: "
        <> html.escape(reason)
        <> "</p><p><a href=\""
        <> provider.login_url(p)
        <> "\">Try again</a></p>",
      status,
    )
  }
  let verified = {
    use code <- result.try(
      list.key_find(query, "code")
      |> result.replace_error(p.label <> " sent no code"),
    )
    use state <- result.try(
      list.key_find(query, "state")
      |> result.replace_error(p.label <> " sent no state"),
    )
    use return_to <- result.map(provider.check_state(
      services.keys,
      p.id,
      state,
      nonce,
    ))
    #(code, return_to)
  }
  case verified {
    // Missing, forged, or cross-browser state: do not clear kozo_oauth so a
    // stray callback cannot cancel an in-flight sign-in in another tab.
    Error(reason) -> fail_html(400, reason)
    Ok(#(code, return_to)) -> {
      let outcome = {
        use profile <- result.try(p.finish(code))
        // A provider only speaks for its own accounts.
        use <- bool.guard(
          profile.provider != p.id,
          Error(auth_problem.Invalid(
            p.label <> " answered for another provider",
          )),
        )
        use #(_, pair) <- result.map(login.sign_in(services, profile))
        pair
      }
      case outcome {
        Error(err) -> {
          case err {
            auth_problem.Forbidden(msg) ->
              control.audit(
                services.control,
                tokens.event("auth.denied", "", [
                  #("provider", json.string(p.id)),
                  #("reason", json.string(msg)),
                ]),
              )
            _ -> Nil
          }
          let #(status, _, reason) = ops.failure_status(ops.from_problem(err))
          fail_html(status, reason)
          |> response.prepend_header(
            "set-cookie",
            cookie(provider.state_cookie, "", "/auth", 0),
          )
        }
        Ok(pair) ->
          redirect(return_to)
          |> with_pair(services, pair)
          |> response.prepend_header(
            "set-cookie",
            cookie(provider.state_cookie, "", "/auth", 0),
          )
      }
    }
  }
}

/// Sign in with the instance password: `{"password": "..."}` answers the
/// user, as `auth.me` does, and a new cookie pair.
fn password_sign_in(req: In, services: Services) -> Reply {
  let fail = fn(e) {
    let #(status, code, message) = ops.failure_status(ops.from_problem(e))
    problem(status, code, message)
  }
  case services.password {
    None -> problem(404, "not_found", "password sign-in is not enabled")
    Some(p) ->
      case request.get_header(req, "sec-fetch-site") {
        Ok("cross-site") ->
          problem(403, "forbidden", "cross-site request refused")
        _ -> {
          use body <- string_body(req, transport.default_max_body_bytes)
          case json.parse(body, decode.at(["password"], decode.string)) {
            Error(_) | Ok("") ->
              problem(400, "invalid_json", "send {\"password\": \"...\"}")
            Ok(given) ->
              case password.check(p, given) {
                Error(e) -> fail(auth_problem.storage_problem(e))
                Ok(False) -> problem(401, "unauthenticated", "invalid password")
                Ok(True) ->
                  case login.sign_in(services, password.profile) {
                    Error(e) -> fail(e)
                    Ok(#(user, pair)) ->
                      respond(
                        200,
                        json.object([#("user", users.user_json(user))]),
                      )
                      |> with_pair(services, pair)
                  }
              }
          }
        }
      }
  }
}

/// Trade the refresh cookie for a new pair (rotation).  Reuse of a replaced
/// refresh token revokes its whole sign-in.
fn refresh(req: In, services: Services) -> Reply {
  case cookie_of(req, session.refresh_cookie) {
    Error(_) -> problem(401, "unauthenticated", "no refresh token")
    Ok(secret) ->
      case
        session.refresh(
          services.control,
          services.keys,
          secret,
          lifetimes(services),
        )
      {
        Ok(pair) ->
          respond(200, json.object([#("ok", json.bool(True))]))
          |> with_pair(services, pair)
        Error(session.StorageFailed(e)) -> {
          let #(status, code, message) =
            ops.failure_status(
              ops.from_problem(auth_problem.storage_problem(e)),
            )
          problem(status, code, message)
        }
        // Keep the cookies: a concurrent refresh already replaced them.
        Error(session.Superseded) ->
          problem(409, "conflict", "refresh token already rotated; retry")
        Error(session.Reused) ->
          problem(
            401,
            "unauthenticated",
            "refresh token reused; signed out everywhere it was used",
          )
          |> clear_pair
        Error(session.Rejected(reason)) ->
          problem(401, "unauthenticated", "refresh token " <> reason)
          |> clear_pair
      }
  }
}

fn logout(req: In, services: Services) -> Reply {
  let user = case cookie_of(req, session.refresh_cookie) {
    Ok(secret) -> session.sign_out(services.control, secret)
    Error(_) -> Ok(None)
  }
  let done = fn() {
    respond(200, json.object([#("ok", json.bool(True))])) |> clear_pair
  }
  case user {
    Ok(Some(user_id)) -> {
      control.audit(services.control, tokens.event("auth.logout", user_id, []))
      done()
    }
    Ok(None) -> done()
    // Still signed in, and told so: with its cookies the browser can ask
    // again.
    Error(e) -> {
      let #(status, code, message) =
        ops.failure_status(ops.from_problem(auth_problem.storage_problem(e)))
      problem(status, code, message)
    }
  }
}

// ---------------------------------------------------------------- operations

fn run_op(
  req: In,
  ctx: AuthContext,
  op: Op,
  path_args: List(#(String, String)),
  max_body_bytes: Int,
) -> Reply {
  // A document may be 16 MiB, and an imported archive arrives as base64
  // (`KOZO_MAX_OP_BODY_BYTES`, default 64 MiB; less on Workers).
  use body <- string_body(req, max_body_bytes)
  let body_args = case body {
    "" -> Ok(dict.new())
    _ -> json.parse(body, decode.dict(decode.string, decode.dynamic))
  }
  case body_args {
    Error(_) -> problem(400, "invalid_json", "the body is not a JSON object")
    Ok(args) -> {
      // Path arguments win, so a body can never redirect an operation.
      let args =
        list.append(query(req), path_args)
        |> list.fold(args, fn(acc, kv) {
          dict.insert(acc, kv.0, dynamic.string(kv.1))
        })
      case ops.execute(op, ctx, args) {
        Ok(value) -> respond(200, value)
        Error(failure) -> {
          let #(status, code, message) = ops.failure_status(failure)
          case ops.failure_details(failure) {
            None -> problem(status, code, message)
            Some(details) ->
              respond(
                status,
                json.object([
                  #("code", json.string(code)),
                  #("message", json.string(message)),
                  #("details", details),
                ]),
              )
          }
        }
      }
    }
  }
}

fn respond(status: Int, body: Json) -> Reply {
  response.new(status)
  |> response.set_header("content-type", "application/json; charset=utf-8")
  |> response.set_body(
    transport.Bytes(bytes_tree.from_string(json.to_string(body))),
  )
}

fn problem(status: Int, code: String, message: String) -> Reply {
  respond(
    status,
    json.object([
      #("code", json.string(code)),
      #("message", json.string(message)),
    ]),
  )
}

// ---------------------------------------------------------------- plumbing
// What `wisp` used to give the router, with the same answers.

fn query(req: request.Request(body)) -> List(#(String, String)) {
  request.get_query(req) |> result.unwrap([])
}

/// The body read whole as text: 413 over `max` bytes (or unreadable), 400
/// when it is not UTF-8.
fn string_body(req: In, max: Int, next: fn(String) -> Reply) -> Reply {
  case transport.read_all(req.body, max) {
    Error(transport.Unreadable) -> text(413, "Content too large")
    Ok(bytes) ->
      case bit_array.to_string(bytes) {
        Ok(body) -> next(body)
        Error(Nil) -> text(400, "Bad request: Invalid UTF-8")
      }
  }
}

fn text(status: Int, body: String) -> Reply {
  response.new(status)
  |> response.set_header("content-type", "text/plain")
  |> response.set_body(transport.Bytes(bytes_tree.from_string(body)))
}

fn empty(status: Int) -> Reply {
  response.new(status) |> response.set_body(transport.Bytes(bytes_tree.new()))
}

fn html_response(body: String, status: Int) -> Reply {
  response.new(status)
  |> response.set_header("content-type", "text/html; charset=utf-8")
  |> response.set_body(transport.Bytes(bytes_tree.from_string(body)))
}

/// 303 See Other.
fn redirect(url: String) -> Reply {
  text(303, "You are being redirected: " <> url)
  |> response.set_header("location", url)
}

fn method_not_allowed(allowed: List(Method)) -> Reply {
  // A route with GET takes HEAD too (`handle`).
  let allowed = case list.contains(allowed, Get) {
    True -> [Head, ..allowed]
    False -> allowed
  }
  let allow =
    allowed
    |> list.map(http.method_to_string)
    |> list.sort(string.compare)
    |> string.join(", ")
    |> string.uppercase
  response.new(405)
  |> response.set_header("allow", allow)
  |> response.set_body(
    transport.Bytes(bytes_tree.from_string("Method not allowed")),
  )
}
