//// Requests for `router.handle` without a server, and their answers read
//// back (what `wisp/simulate` gave the tests before the router became
//// transport-neutral).

import gleam/bit_array
import gleam/bytes_tree
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json.{type Json}
import gleam/option.{None, Some}
import gleam/string
import kozo/http/transport.{type In, type Reply}

pub const default_host = "kozo.example.com"

pub fn request(method: http.Method, path: String) -> In {
  let #(path, query) = case string.split_once(path, "?") {
    Ok(#(path, query)) -> #(path, Some(query))
    _ -> #(path, None)
  }
  request.Request(
    method:,
    headers: [#("host", default_host)],
    body: transport.no_body(),
    scheme: http.Https,
    host: default_host,
    port: None,
    path:,
    query:,
  )
}

pub fn header(req: In, name: String, value: String) -> In {
  request.set_header(req, name, value)
}

pub fn string_body(req: In, text: String) -> In {
  req
  |> request.set_body(body_of(<<text:utf8>>))
  |> request.set_header("content-type", "text/plain")
}

pub fn bit_array_body(req: In, bytes: BitArray) -> In {
  req
  |> request.set_body(body_of(bytes))
  |> request.set_header("content-type", "application/octet-stream")
}

pub fn json_body(req: In, data: Json) -> In {
  req
  |> request.set_body(body_of(<<json.to_string(data):utf8>>))
  |> request.set_header("content-type", "application/json")
}

/// The body as bytes: a stored file is read whole, an event stream is empty.
pub fn read_body_bits(resp: Reply) -> BitArray {
  case resp.body {
    transport.Bytes(tree) -> bytes_tree.to_bit_array(tree)
    transport.Pieces(size:, read:) -> {
      let assert Ok(bytes) = read(0, size) as int.to_string(size)
      bytes
    }
    transport.Events(..) -> <<>>
  }
}

pub fn read_body(resp: Reply) -> String {
  let assert Ok(text) = bit_array.to_string(read_body_bits(resp))
  text
}

/// A body that is these bytes.
fn body_of(bytes: BitArray) -> transport.Reader {
  fn(_) {
    case bytes {
      <<>> -> Ok(transport.Done)
      _ -> Ok(transport.Chunk(bytes, transport.no_body()))
    }
  }
}
