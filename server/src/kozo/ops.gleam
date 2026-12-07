//// Every user-facing capability, declared once (AGENTS.md §1.4).
////
//// REST routing, the OpenAPI 3.1 document and the MCP tools are all
//// projections of `all()`, and each of them executes the operation's own
//// `run`.  Adding a capability means adding one entry here.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/http.{type Method, Get}
import gleam/json.{type Json}
import gleam/list
import gleam/string
import kozo/version

pub type Type {
  Str
  Int
  Bool
  StrList
}

pub type Location {
  /// A `{name}` segment of `Op.path`.
  Path
  Query
  Body
}

pub type Param {
  Param(
    name: String,
    location: Location,
    schema: Type,
    required: Bool,
    description: String,
  )
}

pub type Failure {
  InvalidArgument(message: String)
}

/// Decoded arguments by parameter name, whichever transport they came from.
pub type Args =
  Dict(String, Dynamic)

pub type Op {
  Op(
    /// Stable dotted name, the OpenAPI `operationId`.
    name: String,
    method: Method,
    /// Under `/api/v1/`, with `{name}` path parameters.
    path: String,
    summary: String,
    params: List(Param),
    /// JSON Schema of a successful answer.
    returns: Json,
    run: fn(Args) -> Result(Json, Failure),
  )
}

pub fn all() -> List(Op) {
  [
    Op(
      name: "system.health",
      method: Get,
      path: "/api/v1/system/health",
      summary: "Report that the server is up, and its version.",
      params: [],
      returns: object_schema([
        #("status", type_schema(Str)),
        #("version", type_schema(Str)),
      ]),
      run: fn(_) {
        Ok(
          json.object([
            #("status", json.string("ok")),
            #("version", json.string(version.current)),
          ]),
        )
      },
    ),
  ]
}

/// MCP clients commonly restrict tool names to `[A-Za-z0-9_-]`, so the dots
/// of the operation name become underscores.
pub fn tool_name(op: Op) -> String {
  string.replace(op.name, ".", "_")
}

pub fn find_tool(name: String) -> Result(Op, Nil) {
  list.find(all(), fn(op) { tool_name(op) == name })
}

pub fn type_schema(t: Type) -> Json {
  let typed = fn(name) { json.object([#("type", json.string(name))]) }
  case t {
    Str -> typed("string")
    Int -> typed("integer")
    Bool -> typed("boolean")
    StrList ->
      json.object([
        #("type", json.string("array")),
        #("items", typed("string")),
      ])
  }
}

/// An object whose properties are all required.
fn object_schema(properties: List(#(String, Json))) -> Json {
  json.object([
    #("type", json.string("object")),
    #("properties", json.object(properties)),
    #("required", json.array(properties, fn(p) { json.string(p.0) })),
  ])
}

/// The JSON Schema of an object holding `params`.
pub fn params_schema(params: List(Param)) -> Json {
  json.object([
    #("type", json.string("object")),
    #(
      "properties",
      json.object(list.map(params, fn(p) { #(p.name, type_schema(p.schema)) })),
    ),
    #(
      "required",
      params
        |> list.filter(fn(p) { p.required })
        |> json.array(fn(p) { json.string(p.name) }),
    ),
    #("additionalProperties", json.bool(False)),
  ])
}
