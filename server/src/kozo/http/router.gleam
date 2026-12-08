//// HTTP routing.  Business routes exist only as entries of `ops.all()`;
//// everything else is one of the `Infra` routes listed in `infra_routes`,
//// which `route_parity_test` holds to the AGENTS.md §1.4 whitelist.

import gleam/bool
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http.{type Method, Get, Post, Put}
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
import kozo/http/web
import kozo/mcp
import kozo/media/asset
import kozo/media/http as media_http
import kozo/openapi
import kozo/ops.{type Op}
import kozo/share/http as share_http
import kozo/share/share
import kozo/share/store as share_store
import kozo/store/control
import kozo/store/model
import kozo/workspace/access
import mist
import wisp.{type Request, type Response}
import wisp/wisp_mist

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

/// The server's entry point.  Media, events and shares are answered on the
/// connection itself, so that nothing large is ever held whole; everything
/// else is an ordinary request and response.
pub fn serve(
  req: request.Request(mist.Connection),
  services: Services,
  secret_key_base: String,
) -> response.Response(mist.ResponseData) {
  case route(req.method, segments(req)) {
    InfraRoute(AssetUpload, args) -> {
      use ws <- streaming(req, services, args, model.ScopeWrite)
      media_http.upload(req, ws.storage, asset.max_bytes)
    }
    InfraRoute(AssetDownload, args) -> {
      use ws <- streaming(req, services, args, model.ScopeRead)
      media_http.download(req, ws.storage, arg(args, "hash"))
    }
    InfraRoute(Events, args) -> {
      use _ <- streaming(req, services, args, model.ScopeRead)
      case hubs.of(services.events, arg(args, "workspace_id")) {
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
    _ -> wisp_mist.handler(handle(_, services), secret_key_base)(req)
  }
}

fn arg(args: List(#(String, String)), name: String) -> String {
  list.key_find(args, name) |> result.unwrap("")
}

/// A workspace the caller may use with `scope`, for the streamed routes: the
/// same credentials and the same roles as the operations.
fn streaming(
  req: request.Request(mist.Connection),
  services: Services,
  args: List(#(String, String)),
  scope: model.Scope,
  next: fn(service.Workspace) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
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
      next(service.workspace(ws_id, storage, fn(_) { Nil }, fn(_) { Nil }))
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
fn shared(
  req: request.Request(mist.Connection),
  services: Services,
  found: share.Route,
) -> response.Response(mist.ResponseData) {
  share_http.handle(
    req,
    share_store.shares(services.control),
    fn(ws_id) {
      // A deleted workspace keeps its files but shares nothing.
      use _ <- result.map(
        access.read(services.control, ws_id) |> result.replace_error(Nil),
      )
      service.workspace(
        ws_id,
        context.workspace_storage(services.storage, ws_id),
        fn(_) { Nil },
        fn(_) { Nil },
      )
    },
    // The share page uses the same self-hosted fonts as the app.
    share.Site(origin: services.public_url, fonts_href: Some(web.fonts_css)),
    found,
  )
}

pub fn handle(req: Request, services: Services) -> Response {
  use <- wisp.rescue_crashes
  case route(req.method, segments(req)) {
    InfraRoute(Healthz, _) -> wisp.ok() |> wisp.string_body("ok")
    InfraRoute(OpenApi, _) -> respond(200, openapi.document())
    InfraRoute(Mcp, _) -> {
      use ctx <- authenticated(req, services)
      use body <- wisp.require_string_body(req)
      case mcp.handle(body, ctx) {
        #(status, Some(answer)) -> respond(status, answer)
        #(status, None) -> wisp.response(status)
      }
    }
    InfraRoute(SignIn, args) -> sign_in_start(req, services, args)
    InfraRoute(SignInCallback, args) -> sign_in_callback(req, services, args)
    InfraRoute(PasswordSignIn, _) -> password_sign_in(req, services)
    InfraRoute(Refresh, _) -> refresh(req, services)
    InfraRoute(Logout, _) -> logout(req, services)
    InfraRoute(WebApp, args) -> web.serve(req, arg(args, "path"))
    // Streamed routes need the connection: only `serve` answers them.
    InfraRoute(AssetUpload, _)
    | InfraRoute(AssetDownload, _)
    | InfraRoute(Events, _)
    | InfraRoute(SharePage, _)
    | InfraRoute(ShareAsset, _) ->
      problem(
        501,
        "not_streamed",
        "this route is only served over a connection",
      )
    OpRoute(op, path_args) -> {
      use ctx <- authenticated(req, services)
      run_op(req, ctx, op, path_args)
    }
    MethodNotAllowed(allowed) -> wisp.method_not_allowed(allowed)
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
        Error(_) ->
          Error(
            Refusal(
              401,
              "unauthenticated",
              "unknown, expired or revoked token",
              [#("www-authenticate", "Bearer")],
            ),
          )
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
                Error(_) -> Ok(anonymous)
              }
          }
      }
  }
}

fn authenticated(
  req: Request,
  services: Services,
  next: fn(AuthContext) -> Response,
) -> Response {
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
fn with_pair(
  resp: Response,
  services: Services,
  pair: session.Pair,
) -> Response {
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

fn clear_pair(resp: Response) -> Response {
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
  req: Request,
  services: Services,
  args: List(#(String, String)),
) -> Response {
  case provider_of(services, args) {
    Error(_) -> problem(404, "not_found", "no such sign-in provider")
    Ok(p) -> {
      let return_to =
        list.key_find(wisp.get_query(req), "return_to") |> result.unwrap("/")
      let start = p.start(services.keys, return_to)
      wisp.redirect(start.url)
      |> response.set_header(
        "set-cookie",
        cookie(provider.state_cookie, start.nonce, "/auth", 600),
      )
    }
  }
}

fn sign_in_callback(
  req: Request,
  services: Services,
  args: List(#(String, String)),
) -> Response {
  case provider_of(services, args) {
    Error(_) -> problem(404, "not_found", "no such sign-in provider")
    Ok(p) -> finish_sign_in(req, services, p)
  }
}

fn finish_sign_in(
  req: Request,
  services: Services,
  p: provider.AuthProvider,
) -> Response {
  let query = wisp.get_query(req)
  let nonce = cookie_of(req, provider.state_cookie) |> result.unwrap("")
  let fail_html = fn(status: Int, reason: String) {
    wisp.html_response(
      "<!doctype html><title>Sign-in failed</title><p>Sign-in failed: "
        <> wisp.escape_html(reason)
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
          wisp.redirect(return_to)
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
fn password_sign_in(req: Request, services: Services) -> Response {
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
          use body <- wisp.require_string_body(req)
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
fn refresh(req: Request, services: Services) -> Response {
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

fn logout(req: Request, services: Services) -> Response {
  let user = case cookie_of(req, session.refresh_cookie) {
    Ok(secret) -> session.sign_out(services.control, secret)
    Error(_) -> Ok(None)
  }
  case user {
    Ok(Some(user_id)) ->
      control.audit(services.control, tokens.event("auth.logout", user_id, []))
    _ -> Nil
  }
  respond(200, json.object([#("ok", json.bool(True))])) |> clear_pair
}

// ---------------------------------------------------------------- operations

const max_op_body_bytes = 67_108_864

fn run_op(
  req: Request,
  ctx: AuthContext,
  op: Op,
  path_args: List(#(String, String)),
) -> Response {
  // A document may be 16 MiB, and an imported archive arrives as base64.
  let req = wisp.set_max_body_size(req, max_op_body_bytes)
  use body <- wisp.require_string_body(req)
  let body_args = case body {
    "" -> Ok(dict.new())
    _ -> json.parse(body, decode.dict(decode.string, decode.dynamic))
  }
  case body_args {
    Error(_) -> problem(400, "invalid_json", "the body is not a JSON object")
    Ok(args) -> {
      // Path arguments win, so a body can never redirect an operation.
      let args =
        list.append(wisp.get_query(req), path_args)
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

fn respond(status: Int, body: Json) -> Response {
  wisp.json_response(json.to_string(body), status)
}

fn problem(status: Int, code: String, message: String) -> Response {
  respond(
    status,
    json.object([
      #("code", json.string(code)),
      #("message", json.string(message)),
    ]),
  )
}
