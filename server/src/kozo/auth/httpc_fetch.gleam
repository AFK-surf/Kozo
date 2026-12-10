//// The native server's outbound HTTP for sign-in providers: OTP `httpc`
//// (`inets` + `ssl`), which the Workers build does not carry; it uses the
//// host's `fetch` through `beamc:http/1` instead (`kozo/worker`).

import gleam/http/request
import gleam/http/response
import gleam/httpc
import gleam/string

pub fn fetch(
  req: request.Request(String),
) -> Result(response.Response(String), String) {
  httpc.configure()
  |> httpc.timeout(15_000)
  |> httpc.dispatch(req)
  |> result_map_error
}

fn result_map_error(
  r: Result(response.Response(String), httpc.HttpError),
) -> Result(response.Response(String), String) {
  case r {
    Ok(resp) -> Ok(resp)
    Error(e) -> Error(string.inspect(e))
  }
}
