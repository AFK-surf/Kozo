//// `GET /api/v1/openapi.json`: OpenAPI 3.1 generated from `kozo/ops`.

import gleam/http
import gleam/json.{type Json}
import gleam/list
import kozo/ops.{type Op, type Param}
import kozo/version

pub fn document() -> Json {
  let paths =
    ops.all()
    |> list.map(fn(op) { op.path })
    |> list.unique
    |> list.map(fn(path) {
      let operations =
        ops.all()
        |> list.filter(fn(op) { op.path == path })
        |> list.map(fn(op) { #(method_key(op.method), operation(op)) })
      #(path, json.object(operations))
    })
  json.object([
    #("openapi", json.string("3.1.0")),
    #(
      "info",
      json.object([
        #("title", json.string("Kozo API")),
        #("version", json.string(version.current())),
      ]),
    ),
    #("paths", json.object(paths)),
    #(
      "components",
      json.object([#("schemas", json.object([#("Error", error_schema())]))]),
    ),
  ])
}

fn method_key(method: http.Method) -> String {
  case method {
    http.Get -> "get"
    http.Post -> "post"
    http.Put -> "put"
    http.Patch -> "patch"
    http.Delete -> "delete"
    other -> http.method_to_string(other)
  }
}

fn operation(op: Op) -> Json {
  let #(body, rest) =
    list.partition(op.params, fn(p) { p.location == ops.Body })
  let request_body = case body {
    [] -> []
    _ -> [
      #(
        "requestBody",
        json.object([
          #("required", json.bool(list.any(body, fn(p) { p.required }))),
          #("content", json_content(ops.params_schema(body))),
        ]),
      ),
    ]
  }
  json.object(list.append(
    [
      #("operationId", json.string(op.name)),
      #("summary", json.string(op.summary)),
      #("parameters", json.array(rest, parameter)),
      #(
        "responses",
        json.object([
          #("200", response("Success", op.returns)),
          #("default", error_response()),
        ]),
      ),
    ],
    request_body,
  ))
}

fn parameter(p: Param) -> Json {
  json.object([
    #("name", json.string(p.name)),
    #(
      "in",
      json.string(case p.location {
        ops.Path -> "path"
        _ -> "query"
      }),
    ),
    #("required", json.bool(p.required)),
    #("description", json.string(p.description)),
    #("schema", ops.type_schema(p.schema)),
  ])
}

fn response(description: String, schema: Json) -> Json {
  json.object([
    #("description", json.string(description)),
    #("content", json_content(schema)),
  ])
}

fn json_content(schema: Json) -> Json {
  json.object([
    #("application/json", json.object([#("schema", schema)])),
  ])
}

fn error_response() -> Json {
  json.object([
    #("description", json.string("Error")),
    #("content", json_content(error_ref())),
    #(
      "headers",
      json.object([
        #(
          "Retry-After",
          json.object([
            #(
              "description",
              json.string(
                "When the code is workspace_upgrading, retry after this many seconds.",
              ),
            ),
            #("schema", ops.type_schema(ops.Int)),
          ]),
        ),
      ]),
    ),
  ])
}

fn error_ref() -> Json {
  json.object([#("$ref", json.string("#/components/schemas/Error"))])
}

fn error_schema() -> Json {
  let str = ops.type_schema(ops.Str)
  json.object([
    #("type", json.string("object")),
    #("required", json.array(["code", "message"], json.string)),
    #(
      "properties",
      json.object([
        #("code", str),
        #("message", str),
        #("details", json.object([#("type", json.string("object"))])),
      ]),
    ),
  ])
}
