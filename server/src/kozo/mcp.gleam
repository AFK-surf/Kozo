//// `POST /mcp`: Model Context Protocol over Streamable HTTP (JSON-RPC 2.0,
//// one JSON response per request).  Each tool is one operation of
//// `kozo/ops`.

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/context.{type AuthContext}
import kozo/ops
import kozo/version
import mcp_protocol as mcp

// Kozo accepts a single message and never executes a notification.
// The shared batch dispatcher also omits outputSchema from tools/list.

type Message {
  Message(id: Option(Json), method: String, params: Dynamic)
}

/// Answer one message: the HTTP status and the JSON body, if any.
pub fn handle(body: String, ctx: AuthContext) -> #(Int, Option(Json)) {
  case json.parse(body, message_decoder()) {
    Ok(Message(id: None, ..)) -> #(202, None)
    Ok(Message(id: Some(id), method:, params:)) ->
      case call(method, params, ctx) {
        Ok(result) -> #(200, Some(reply(id, "result", result)))
        Error(#(code, text)) -> #(200, Some(failure(id, code, text)))
      }
    Error(json.UnableToDecode(_)) -> #(
      400,
      Some(failure(json.null(), mcp.invalid_request_code, "invalid request")),
    )
    Error(_) -> #(
      400,
      Some(failure(json.null(), mcp.parse_error_code, "parse error")),
    )
  }
}

fn message_decoder() -> decode.Decoder(Message) {
  let id =
    decode.one_of(decode.map(decode.int, json.int), [
      decode.map(decode.string, json.string),
    ])
  use id <- decode.optional_field("id", None, decode.map(id, Some))
  use method <- decode.field("method", decode.string)
  use params <- decode.optional_field(
    "params",
    dynamic.properties([]),
    decode.dynamic,
  )
  decode.success(Message(id:, method:, params:))
}

fn call(
  method: String,
  params: Dynamic,
  ctx: AuthContext,
) -> Result(Json, #(Int, String)) {
  case method {
    "initialize" -> Ok(initialize(params))
    "ping" -> Ok(json.object([]))
    "tools/list" -> Ok(json.object([#("tools", json.array(ops.tools(), tool))]))
    "tools/call" -> call_tool(params, ctx)
    _ -> Error(#(mcp.method_not_found_code, "method not found: " <> method))
  }
}

fn initialize(params: Dynamic) -> Json {
  // Only the current version and its June predecessor are advertised here.
  let requested = case
    decode.run(params, decode.at(["protocolVersion"], decode.string))
  {
    Ok(v) if v == mcp.protocol_version || v == "2025-06-18" -> Some(v)
    _ -> None
  }
  json.object([
    #("protocolVersion", json.string(mcp.negotiate_version(requested))),
    #("capabilities", json.object([#("tools", json.object([]))])),
    #(
      "serverInfo",
      json.object([
        #("name", json.string("kozo")),
        #("version", json.string(version.current())),
      ]),
    ),
  ])
}

fn tool(op: ops.Op) -> Json {
  json.object([
    #("name", json.string(ops.tool_name(op))),
    #("title", json.string(op.name)),
    #("description", json.string(op.summary)),
    #("inputSchema", ops.params_schema(op.params)),
    #("outputSchema", op.returns),
  ])
}

fn call_tool(
  params: Dynamic,
  ctx: AuthContext,
) -> Result(Json, #(Int, String)) {
  let decoder = {
    use name <- decode.field("name", decode.string)
    use args <- decode.optional_field(
      "arguments",
      dict.new(),
      decode.dict(decode.string, decode.dynamic),
    )
    decode.success(#(name, args))
  }
  use #(name, args) <- result.try(
    decode.run(params, decoder)
    |> result.replace_error(#(
      mcp.invalid_params_code,
      "invalid tools/call params",
    )),
  )
  use op <- result.map(
    ops.find_tool(name)
    |> result.replace_error(#(mcp.invalid_params_code, "unknown tool: " <> name)),
  )
  let result = case ops.execute(op, ctx, args) {
    Ok(value) -> mcp.json_result(value, False)
    Error(failure) -> {
      let #(_, code, message) = ops.failure_status(failure)
      let details = case ops.failure_details(failure) {
        Some(details) -> "\n" <> json.to_string(details)
        None -> ""
      }
      mcp.ToolResult(
        ..mcp.error_result(code <> ": " <> message <> details),
        structured_content: Some(ops.failure_json(failure)),
      )
    }
  }
  let content =
    json.array(result.content, fn(content) {
      let mcp.TextContent(text) = content
      json.object([
        #("type", json.string("text")),
        #("text", json.string(text)),
      ])
    })
  let fields = [#("isError", json.bool(result.is_error))]
  let fields = case result.structured_content {
    Some(value) -> [#("structuredContent", value), ..fields]
    None -> fields
  }
  json.object([#("content", content), ..fields])
}

fn reply(id: Json, key: String, value: Json) -> Json {
  json.object([#("jsonrpc", json.string("2.0")), #("id", id), #(key, value)])
}

fn failure(id: Json, code: Int, message: String) -> Json {
  reply(
    id,
    "error",
    json.object([
      #("code", json.int(code)),
      #("message", json.string(message)),
    ]),
  )
}
