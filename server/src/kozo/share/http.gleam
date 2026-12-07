//// The public share routes on the HTTP server.

import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import kozo/doc/service.{type Workspace}
import kozo/media/http as media_http
import kozo/share/share.{type Route, type Shares, type Site}
import mist.{type Connection, type ResponseData}

/// What a request for a share route says besides its path.  The router
/// decides the route (`share.route`) with this.
pub fn accept(req: Request(body)) {
  media_http.header(req, "accept")
}

/// Answer a request the router found to be `route`.
pub fn handle(
  req: Request(Connection),
  shares: Shares,
  open: fn(String) -> Result(Workspace, Nil),
  site: Site,
  route: Route,
) -> Response(ResponseData) {
  share.respond(
    shares,
    open,
    site,
    route,
    range: media_http.header(req, "range"),
    if_none_match: media_http.header(req, "if-none-match"),
  )
  |> media_http.send(req, _)
}
