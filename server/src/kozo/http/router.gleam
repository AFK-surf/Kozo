//// HTTP routing.  Business routes exist only as entries of `ops.all()`;
//// everything else is one of the `Infra` routes listed in `infra_routes`,
//// which `route_parity_test` holds to the AGENTS.md §1.4 whitelist.

import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http.{type Method, Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{type AuthContext, type Services, AuthContext}
import kozo/auth/github
import kozo/auth/session
import kozo/auth/tokens
import kozo/auth/users
import kozo/mcp
import kozo/openapi
import kozo/ops.{type Op}
import kozo/store/control
import wisp.{type Request, type Response}

pub type Infra {
  Healthz
  OpenApi
  Mcp
  GitHubLogin
  GitHubCallback
  Refresh
  Logout
}

pub type Route {
  OpRoute(op: Op, path_args: List(#(String, String)))
  InfraRoute(Infra)
  MethodNotAllowed(allowed: List(Method))
  NotFound
}

pub fn infra_routes() -> List(#(Method, String, Infra)) {
  [
    #(Get, "/healthz", Healthz),
    #(Get, "/api/v1/openapi.json", OpenApi),
    #(Post, "/mcp", Mcp),
    #(Get, "/auth/github", GitHubLogin),
    #(Get, "/auth/github/callback", GitHubCallback),
    #(Post, "/auth/refresh", Refresh),
    #(Post, "/auth/logout", Logout),
  ]
}

/// The only place a request path is turned into behaviour.
pub fn route(method: Method, segments: List(String)) -> Route {
  let infra =
    list.filter_map(infra_routes(), fn(r) {
      let #(m, path, kind) = r
      match(path, segments) |> result.map(fn(_) { #(m, InfraRoute(kind)) })
    })
  let business =
    list.filter_map(ops.all(), fn(op) {
      match(op.path, segments)
      |> result.map(fn(args) { #(op.method, OpRoute(op, args)) })
    })
  let candidates = list.append(infra, business)
  case list.key_find(candidates, method), candidates {
    Ok(found), _ -> found
    Error(_), [] -> NotFound
    Error(_), _ -> MethodNotAllowed(list.map(candidates, fn(c) { c.0 }))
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

pub fn handle(req: Request, services: Services) -> Response {
  use <- wisp.rescue_crashes
  case route(req.method, wisp.path_segments(req)) {
    InfraRoute(Healthz) -> wisp.ok() |> wisp.string_body("ok")
    InfraRoute(OpenApi) -> respond(200, openapi.document())
    InfraRoute(Mcp) -> {
      use ctx <- authenticated(req, services)
      use body <- wisp.require_string_body(req)
      case mcp.handle(body, ctx) {
        #(status, Some(answer)) -> respond(status, answer)
        #(status, None) -> wisp.response(status)
      }
    }
    InfraRoute(GitHubLogin) -> github_login(req, services)
    InfraRoute(GitHubCallback) -> github_callback(req, services)
    InfraRoute(Refresh) -> refresh(req, services)
    InfraRoute(Logout) -> logout(req, services)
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

fn presented(req: Request) -> Presented {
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

fn cookie_of(req: Request, name: String) -> Result(String, Nil) {
  list.key_find(request.get_cookies(req), name)
}

/// The caller's `AuthContext`.  A bearer token that is not valid is refused
/// outright (401) rather than treated as anonymous; an expired access
/// cookie is anonymous (the browser refreshes it).  Cookie-authenticated
/// writes from another site are refused (on top of `SameSite=Lax`).
fn authenticated(
  req: Request,
  services: Services,
  next: fn(AuthContext) -> Response,
) -> Response {
  let anonymous = context.anonymous(services)
  case presented(req) {
    Nothing -> next(anonymous)
    Bearer(secret) ->
      case tokens.authenticate(anonymous, secret) {
        Ok(#(user, token)) ->
          next(
            AuthContext(
              ..anonymous,
              user: Some(user),
              via: context.PersonalToken(token),
              token_scopes: token.scopes,
            ),
          )
        Error(_) ->
          problem(401, "unauthenticated", "unknown, expired or revoked token")
          |> response.set_header("www-authenticate", "Bearer")
      }
    AccessCookie(token) ->
      case
        req.method != Get
        && request.get_header(req, "sec-fetch-site") == Ok("cross-site")
      {
        True -> problem(403, "forbidden", "cross-site request refused")
        False ->
          case session.check_access(services.keys, token) {
            Error(_) -> next(anonymous)
            Ok(access) ->
              case users.get(services.control, access.user_id) {
                Ok(user) ->
                  next(
                    AuthContext(
                      ..anonymous,
                      user: Some(user),
                      via: context.WebSession(access.sid),
                      token_scopes: context.all_scopes,
                    ),
                  )
                Error(_) -> next(anonymous)
              }
          }
      }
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

fn github_login(req: Request, services: Services) -> Response {
  case services.github.client_id {
    "" -> problem(503, "unavailable", "GitHub sign-in is not configured")
    _ -> {
      let return_to =
        list.key_find(wisp.get_query(req), "return_to") |> result.unwrap("/")
      let start = github.start(services.github, services.keys, return_to)
      wisp.redirect(start.url)
      |> response.set_header(
        "set-cookie",
        cookie(github.state_cookie, start.nonce, "/auth", 600),
      )
    }
  }
}

fn github_callback(req: Request, services: Services) -> Response {
  let query = wisp.get_query(req)
  let nonce = cookie_of(req, github.state_cookie) |> result.unwrap("")
  let outcome = {
    use code <- result.try(
      list.key_find(query, "code")
      |> result.replace_error("GitHub sent no code"),
    )
    use state <- result.try(
      list.key_find(query, "state")
      |> result.replace_error("GitHub sent no state"),
    )
    use return_to <- result.try(github.check_state(services.keys, state, nonce))
    use profile <- result.try(github.fetch_profile(services.github, code))
    use #(_, pair) <- result.map(
      github.sign_in(services, profile)
      |> result.map_error(fn(p) { ops.failure_status(ops.from_problem(p)).2 }),
    )
    #(return_to, pair)
  }
  case outcome {
    Error(reason) ->
      wisp.html_response(
        "<!doctype html><title>Sign-in failed</title><p>Sign-in failed: "
          <> wisp.escape_html(reason)
          <> "</p><p><a href=\"/auth/github\">Try again</a></p>",
        400,
      )
    Ok(#(return_to, pair)) ->
      wisp.redirect(return_to)
      |> with_pair(services, pair)
      |> response.prepend_header(
        "set-cookie",
        cookie(github.state_cookie, "", "/auth", 0),
      )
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
            ops.failure_status(ops.from_problem(context.storage_problem(e)))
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

fn run_op(
  req: Request,
  ctx: AuthContext,
  op: Op,
  path_args: List(#(String, String)),
) -> Response {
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
          problem(status, code, message)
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
