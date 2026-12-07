//// HTTP routing.  Business routes exist only as entries of `ops.all()`;
//// everything else is one of the `Infra` routes listed in `infra_routes`,
//// which `route_parity_test` holds to the AGENTS.md §1.4 whitelist.

import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http.{type Method, Get, Post}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/mcp
import kozo/openapi
import kozo/ops.{type Op}
import wisp.{type Request, type Response}

pub type Infra {
  Healthz
  OpenApi
  Mcp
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

pub fn handle(req: Request) -> Response {
  use <- wisp.rescue_crashes
  case route(req.method, wisp.path_segments(req)) {
    InfraRoute(Healthz) -> wisp.ok() |> wisp.string_body("ok")
    InfraRoute(OpenApi) -> respond(200, openapi.document())
    InfraRoute(Mcp) -> {
      use body <- wisp.require_string_body(req)
      case mcp.handle(body) {
        #(status, Some(answer)) -> respond(status, answer)
        #(status, None) -> wisp.response(status)
      }
    }
    OpRoute(op, path_args) -> run_op(req, op, path_args)
    MethodNotAllowed(allowed) -> wisp.method_not_allowed(allowed)
    NotFound -> problem(404, "not_found", "no such route")
  }
}

fn run_op(
  req: Request,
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
      case op.run(args) {
        Ok(value) -> respond(200, value)
        Error(ops.InvalidArgument(message)) ->
          problem(400, "invalid_argument", message)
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
