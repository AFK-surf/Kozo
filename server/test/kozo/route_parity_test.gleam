//// AGENTS.md §1.4: no business route may exist outside `ops.gleam`.

import gleam/dict
import gleam/dynamic/decode
import gleam/http.{Delete, Get, Patch, Post, Put}
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string
import kozo/auth/context
import kozo/http/router.{InfraRoute, MethodNotAllowed, NotFound, OpRoute}
import kozo/mcp
import kozo/openapi
import kozo/ops
import kozo/sim as simulate
import kozo/support
import simplifile

/// The only non-business routes the project allows.  Growing this list is an
/// architecture decision, not a way to make the test pass.
const allowed_infra = [
  "GET /healthz", "GET /api/v1/openapi.json", "POST /mcp",
  "PUT /api/v1/mcp/upload",
  // the web app: `GET /`, and any other GET outside the server's prefixes
  // (`router.server_prefixes`) is one of its files or its page
  "GET /",
  // sign-in providers' web flow (`kozo/auth/provider`) and the web session
  "GET /auth/{provider}", "GET /auth/{provider}/callback", "POST /auth/password",
  "POST /auth/refresh", "POST /auth/logout",
  // public share (`/s/{token}` also answers `/s/<token>.md`)
  "GET /s/{token}", "GET /s/{token}/assets/{hash}",
  // raw media bytes, streamed: upload and Range download
  "GET /api/v1/workspaces/{workspace_id}/assets/{hash}",
  "PUT /api/v1/workspaces/{workspace_id}/stages/{upload_id}/parts/{offset}",
  "GET /api/v1/workspaces/{workspace_id}/sync/content/{object_id}/{sha256}",
  "GET /api/v1/workspaces/{workspace_id}/export/snapshots/{export_id}",
  // server-sent events
  "GET /api/v1/workspaces/{workspace_id}/events",
]

pub fn account_creation_has_one_route_and_tool_per_operation_test() {
  let assert MethodNotAllowed([Get]) =
    router.route(Post, segments("/api/v1/workspaces"))
  let assert OpRoute(workspace, _) =
    router.route(Post, segments("/api/v1/sync/workspaces"))
  assert workspace.name == "workspace.create"
  assert ops.tool_name(workspace) == "workspace_create"
  let assert Error(Nil) = ops.find_tool("workspace_create_sync")
  let assert MethodNotAllowed([Get]) =
    router.route(Post, segments("/api/v1/tokens"))
  let assert OpRoute(token, _) =
    router.route(Post, segments("/api/v1/sync/tokens"))
  assert token.name == "token.create"
  assert ops.tool_name(token) == "token_create"
  let assert Error(Nil) = ops.find_tool("token_create_sync")
}

fn segments(path: String) -> List(String) {
  string.split(path, "/") |> list.drop(1)
}

pub fn infra_routes_are_whitelisted_test() {
  use #(method, path, _) <- list.each(router.infra_routes())
  let route = http.method_to_string(method) |> string.uppercase
  assert list.contains(allowed_infra, route <> " " <> path) as path
}

pub fn every_operation_is_routed_under_api_v1_test() {
  use op <- list.each(ops.all())
  assert string.starts_with(op.path, "/api/v1/") as op.name
  let assert OpRoute(found, _) = router.route(op.method, segments(op.path))
    as op.name
  assert found.name == op.name
}

pub fn operations_are_unambiguous_test() {
  let names = list.map(ops.all(), fn(op) { op.name })
  let tools = list.map(ops.tools(), ops.tool_name)
  let routes = list.map(ops.all(), fn(op) { #(op.method, op.path) })
  assert list.unique(names) == names
  assert list.unique(tools) == tools
  assert list.unique(routes) == routes
}

/// Path parameters in the template and in `params` are the same set.
pub fn path_parameters_are_declared_test() {
  use op <- list.each(ops.all())
  let in_path =
    segments(op.path)
    |> list.filter(string.starts_with(_, "{"))
    |> list.map(fn(s) { s |> string.drop_start(1) |> string.drop_end(1) })
  let declared =
    list.filter(op.params, fn(p) { p.location == ops.Path })
    |> list.map(fn(p) { p.name })
  assert list.sort(in_path, string.compare)
    == list.sort(declared, string.compare)
    as op.name
}

/// Only `route` may turn a path into behaviour, so a handler elsewhere that
/// reads the path is a route the tests above cannot see.
pub fn only_the_router_reads_request_paths_test() {
  let assert Ok(files) = simplifile.get_files("src")
  let offenders =
    list.filter(files, fn(file) {
      let assert Ok(text) = simplifile.read(file)
      file != "src/kozo/http/router.gleam"
      && list.any(
        ["path_segments", "req.path", "request.path"],
        string.contains(text, _),
      )
    })
  assert offenders == []
  let assert Ok(text) = simplifile.read("src/kozo/http/router.gleam")
  assert list.length(string.split(text, "path_segments")) == 2
}

pub fn unknown_routes_and_methods_test() {
  list.each([Get, Post, Put, Patch, Delete], fn(method) {
    let assert NotFound = router.route(method, ["api", "v1", "nope"])
  })
  list.each([Post, Put, Patch, Delete], fn(method) {
    let assert NotFound = router.route(method, ["system", "health"])
  })
  // A GET outside the server's prefixes is a page of the web app.
  let assert InfraRoute(router.WebApp, _) =
    router.route(Get, ["system", "health"])
  let assert MethodNotAllowed([Get]) =
    router.route(Delete, ["api", "v1", "system", "health"])
  let assert InfraRoute(router.Healthz, _) = router.route(Get, ["healthz"])
}

pub fn openapi_lists_exactly_the_operations_test() {
  let assert Ok(paths) =
    json.parse(
      json.to_string(openapi.document()),
      decode.at(
        ["paths"],
        decode.dict(
          decode.string,
          decode.dict(decode.string, decode.at(["operationId"], decode.string)),
        ),
      ),
    )
  let ids = list.flat_map(dict.values(paths), dict.values)
  assert list.sort(ids, string.compare)
    == list.sort(list.map(ops.all(), fn(op) { op.name }), string.compare)
}

pub fn mcp_initialize_and_call_test() {
  let assert #(200, Some(answer)) =
    mcp.handle(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}",
      anon(),
    )
  assert json.parse(
      json.to_string(answer),
      decode.at(["result", "protocolVersion"], decode.string),
    )
    == Ok("2025-06-18")
  assert mcp.handle(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
      anon(),
    ).0
    == 202
  assert mcp.handle("{", anon()).0 == 400
}

pub fn snapshot_declares_document_history_mode_test() {
  let assert OpRoute(snapshot, _) =
    router.route(Post, segments("/api/v1/workspaces/ws_example/sync/snapshot"))
  let params = ops.params_schema(snapshot.params) |> json.to_string
  let assert Ok(["object_id", "generation"]) =
    json.parse(
      params,
      decode.at(
        ["properties", "history", "required"],
        decode.list(decode.string),
      ),
    )
  let assert Ok("integer") =
    json.parse(
      params,
      decode.at(
        ["properties", "history", "properties", "before", "type"],
        decode.string,
      ),
    )
  let assert Ok([_, history]) =
    json.parse(
      json.to_string(snapshot.returns),
      decode.at(["oneOf"], decode.list(decode.dynamic)),
    )
  let assert Ok("document_history") =
    decode.run(
      history,
      decode.at(["properties", "kind", "const"], decode.string),
    )
}

/// The same operation through REST and through MCP gives the same answer.
pub fn rest_and_mcp_agree_test() {
  let services = support.services()
  let rest =
    router.handle(simulate.request(Get, "/api/v1/system/health"), services)
  assert rest.status == 200
  let call =
    simulate.request(Post, "/mcp")
    |> simulate.string_body(
      "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/call\",\"params\":{\"name\":\"system_health\"}}",
    )
  let response = router.handle(call, services)
  assert response.status == 200
  let health = decode.dict(decode.string, decode.string)
  let assert Ok(from_rest) = json.parse(simulate.read_body(rest), health)
  assert json.parse(
      simulate.read_body(response),
      decode.at(["result", "structuredContent"], health),
    )
    == Ok(from_rest)
}

fn anon() -> context.AuthContext {
  let services = support.services()
  context.anonymous(services)
}

/// On Workers, Static Assets answer every path the Worker is not asked to run
/// first (workers/wrangler.toml `run_worker_first`), the web app's page for an
/// unknown one: every server route must be under one of those patterns, or it
/// would silently become the app's page there.
pub fn workers_run_every_server_route_first_test() {
  let assert Ok(toml) = simplifile.read("../workers/wrangler.toml")
  let lists =
    string.split(toml, "\n")
    |> list.filter(fn(line) { string.starts_with(line, "run_worker_first = [") })
    |> list.map(fn(line) {
      let assert Ok(#(_, rest)) = string.split_once(line, "[")
      let assert Ok(#(items, _)) = string.split_once(rest, "]")
      string.split(items, ",")
      |> list.map(fn(item) { string.trim(item) |> string.replace("\"", "") })
    })
  // [assets] and [env.test.assets]
  assert list.length(lists) == 2
  let covered = fn(patterns: List(String), path: String) {
    list.any(patterns, fn(pattern) {
      case string.ends_with(pattern, "/*") {
        True -> string.starts_with(path, string.drop_end(pattern, 1))
        False -> path == pattern
      }
    })
  }
  let paths =
    list.filter_map(router.infra_routes(), fn(r) {
      case r.2 {
        router.WebApp -> Error(Nil)
        _ -> Ok(r.1)
      }
    })
    |> list.append(list.map(ops.all(), fn(op) { op.path }))
  use patterns <- list.each(lists)
  use path <- list.each(paths)
  assert covered(patterns, path) as path
}

pub fn mcp_projects_metadata_and_keeps_rest_bodies_test() {
  let assert InfraRoute(router.McpUpload, []) =
    router.route(Put, segments("/api/v1/mcp/upload"))
  let assert MethodNotAllowed([Put]) =
    router.route(Post, segments("/api/v1/mcp/upload"))
  use op <- list.each(ops.all())
  let name = ops.tool_name(op)
  let names = fn(op: ops.Op) { list.map(op.params, fn(p) { p.name }) }
  case name {
    "doc_create" | "doc_write" | "import_markdown" | "sync_push" -> {
      let assert Error(Nil) = ops.find_tool(name)
      let assert Ok(tool) = ops.find_tool(name <> "_upload")
      assert op.policy == tool.policy
      let field = case name {
        "sync_push" -> "operations"
        _ -> "content"
      }
      assert list.contains(names(op), field)
      assert names(tool)
        == list.filter(names(op), fn(p) { p != field && p != "cancel" })
      case name {
        "sync_push" -> {
          let assert Ok(cancel) = ops.find_tool("sync_cancel")
          assert names(cancel) == names(tool)
        }
        _ -> Nil
      }
    }
    _ -> {
      let assert Ok(tool) = ops.find_tool(name)
      assert names(tool) == names(op)
    }
  }
}

pub fn mcp_single_request_contract_test() {
  let ctx = anon()
  assert mcp.handle("[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}]", ctx).0
    == 400
  let assert #(200, Some(reply)) =
    mcp.handle(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}",
      ctx,
    )
  assert json.parse(
      json.to_string(reply),
      decode.at(["result", "protocolVersion"], decode.string),
    )
    == Ok("2025-11-25")
  let assert #(200, Some(reply)) =
    mcp.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", ctx)
  let assert Ok(schemas) =
    json.parse(
      json.to_string(reply),
      decode.at(
        ["result", "tools"],
        decode.list(decode.at(["outputSchema"], decode.dynamic)),
      ),
    )
  assert list.length(schemas) == list.length(ops.tools())
}
