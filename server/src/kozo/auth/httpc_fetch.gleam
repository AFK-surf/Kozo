//// The native server's outbound HTTP for sign-in providers: OTP `httpc`
//// (`inets` + `ssl`), which the Workers build does not carry; it uses the
//// host's `fetch` through `beamc:http/1` instead (`kozo/worker`).

import gleam/http/request
import gleam/http/response
import gleam/httpc
import gleam/result
import gleam/string

pub fn fetch(
  req: request.Request(String),
) -> Result(response.Response(String), String) {
  // `gleam_httpc` knows two of `httpc`'s errors and panics on the others,
  // such as a connection that closes before the answer.
  rescue(fn() {
    httpc.configure() |> httpc.timeout(15_000) |> httpc.dispatch(req)
  })
  |> result.replace_error("the connection failed")
  |> result.try(result.map_error(_, string.inspect))
}

@external(erlang, "kozo_http_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)
