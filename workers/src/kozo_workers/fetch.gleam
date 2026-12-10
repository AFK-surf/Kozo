//// Outbound HTTP on Workers (the GitHub sign-in): the host's `fetch` through
//// `beamc:http/1` (`beamc_wasm_http`), in place of OTP `httpc`.

import gleam/bit_array
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/option.{None, Some}
import gleam/string

@external(erlang, "kozo_ingress_ffi", "fetch")
fn fetch_ffi(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: String,
  timeout_ms: Int,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

pub fn fetch(
  req: request.Request(String),
) -> Result(response.Response(String), String) {
  let url =
    http.scheme_to_string(req.scheme)
    <> "://"
    <> req.host
    <> case req.port {
      Some(port) -> ":" <> int.to_string(port)
      None -> ""
    }
    <> req.path
    <> case req.query {
      Some(q) -> "?" <> q
      None -> ""
    }
  case
    fetch_ffi(
      string.uppercase(http.method_to_string(req.method)),
      url,
      req.headers,
      req.body,
      15_000,
    )
  {
    Ok(#(status, headers, body)) ->
      case bit_array.to_string(body) {
        Ok(text) -> Ok(response.Response(status:, headers:, body: text))
        Error(Nil) -> Error("the answer is not UTF-8")
      }
    Error(reason) -> Error(reason)
  }
}
