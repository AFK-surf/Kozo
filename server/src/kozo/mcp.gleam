//// `POST /mcp`: Model Context Protocol over Streamable HTTP (JSON-RPC 2.0,
//// one JSON response per request).  Each tool is one operation of
//// `kozo/ops`.

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/context.{type AuthContext}
import kozo/ops
import kozo/version

/// Newest first.
const protocol_versions = ["2025-11-25", "2025-06-18"]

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
      Some(failure(json.null(), -32_600, "invalid request")),
    )
    Error(_) -> #(400, Some(failure(json.null(), -32_700, "parse error")))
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
    "tools/list" -> Ok(json.object([#("tools", json.array(ops.all(), tool))]))
    "tools/call" -> call_tool(params, ctx)
    _ -> Error(#(-32_601, "method not found: " <> method))
  }
}

fn initialize(params: Dynamic) -> Json {
  let requested =
    decode.run(params, decode.at(["protocolVersion"], decode.string))
  let latest = list.first(protocol_versions) |> result.unwrap("")
  let agreed = case requested {
    Ok(v) ->
      case list.contains(protocol_versions, v) {
        True -> v
        False -> latest
      }
    Error(_) -> latest
  }
  json.object([
    #("protocolVersion", json.string(agreed)),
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
    |> result.replace_error(#(-32_602, "invalid tools/call params")),
  )
  use op <- result.map(
    ops.find_tool(name)
    |> result.replace_error(#(-32_602, "unknown tool: " <> name)),
  )
  case ops.execute(op, ctx, args) {
    Ok(value) ->
      json.object([
        #("content", text_content(json.to_string(value))),
        #("structuredContent", value),
        #("isError", json.bool(False)),
      ])
    Error(failure) -> {
      let #(_, code, message) = ops.failure_status(failure)
      case ops.failure_details(failure) {
        None ->
          json.object([
            #("content", text_content(code <> ": " <> message)),
            #("isError", json.bool(True)),
          ])
        // What the caller needs to recover (the current file, the edit that
        // did not match), readable and structured.
        Some(details) ->
          json.object([
            #(
              "content",
              text_content(
                code <> ": " <> message <> "\n" <> json.to_string(details),
              ),
            ),
            #(
              "structuredContent",
              json.object([
                #("code", json.string(code)),
                #("message", json.string(message)),
                #("details", details),
              ]),
            ),
            #("isError", json.bool(True)),
          ])
      }
    }
  }
}

fn text_content(text: String) -> Json {
  json.preprocessed_array([
    json.object([
      #("type", json.string("text")),
      #("text", json.string(text)),
    ]),
  ])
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
