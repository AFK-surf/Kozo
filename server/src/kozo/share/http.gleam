//// The public share routes on the HTTP server.

import gleam/http/request.{type Request}
import kozo/auth/problem.{type Problem}
import kozo/doc/service.{type Workspace}
import kozo/http/transport.{type In, type Reply}
import kozo/media/http as media_http
import kozo/share/share.{
  type Resolved, type Route, type ShareError, type Shares, type Site,
}

/// What a request for a share route says besides its path.  The router
/// decides the route with this.
pub fn accept(req: Request(body)) {
  media_http.header(req, "accept")
}

/// Answer a request the router found to be `route`.
pub fn handle(
  req: In,
  shares: Shares,
  open: fn(String) -> Result(Workspace, ShareError),
  site: Site,
  route: Route,
) -> Reply {
  share.respond(
    shares,
    open,
    site,
    route,
    range: media_http.header(req, "range"),
    if_none_match: media_http.header(req, "if-none-match"),
  )
  |> media_http.send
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
    range: media_http.header(req, "range"),
    if_none_match: media_http.header(req, "if-none-match"),
  )
  |> media_http.send
}
