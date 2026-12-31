//// The public share routes on the HTTP server.

import gleam/http/request.{type Request}
import gleam/option
import kozo/auth/problem.{type Problem}
import kozo/http/transport.{type In, type Reply}
import kozo/media/stream
import kozo/share/share.{type Resolved, type Route, type Site}

pub fn accept(req: Request(body)) -> option.Option(String) {
  header(req, "accept")
}

pub fn handle_resolved(
  req: In,
  resolve: fn(String) -> Result(Resolved, Problem),
  site: Site,
  route: Route,
) -> Reply {
  share.respond_resolved(
    resolve,
    site,
    route,
    range: header(req, "range"),
    if_none_match: header(req, "if-none-match"),
  )
  |> stream.send
}

fn header(req: Request(body), name: String) -> option.Option(String) {
  request.get_header(req, name) |> option.from_result
}
