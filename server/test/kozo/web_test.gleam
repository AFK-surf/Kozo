//// The web app served from kozo's priv directory.  `gleam test` has the
//// stand-in server/priv (an index page and an empty font stylesheet); the
//// native build's real assets are checked by scripts/smoke-beamc.sh.

import gleam/http.{Get, Post}
import gleam/list
import gleam/string
import kozo/http/router.{InfraRoute, MethodNotAllowed, NotFound}
import kozo/http/transport
import kozo/http/web
import kozo/sim as simulate
import kozo/support

fn get(path: String) {
  router.handle(simulate.request(Get, path), support.services())
}

fn header(resp: transport.Reply, name: String) -> String {
  let assert Ok(value) = list.key_find(resp.headers, name) as name
  value
}

pub fn web_app_routes_test() {
  let assert InfraRoute(router.WebApp, [#("path", "/")]) = router.route(Get, [])
  let assert InfraRoute(router.WebApp, [#("path", "/fonts/kozo-fonts.css")]) =
    router.route(Get, ["fonts", "kozo-fonts.css"])
  let assert InfraRoute(router.WebApp, [#("path", "/w/notes/a.md")]) =
    router.route(Get, ["w", "notes", "a.md"])
  // The server's own prefixes are never the app's.
  list.each(router.server_prefixes, fn(prefix) {
    let assert NotFound = router.route(Get, [prefix, "x", "y", "z"]) as prefix
  })
  let assert NotFound = router.route(Get, ["api", "v1", "nope"])
  let assert MethodNotAllowed([Post]) = router.route(Get, ["mcp"])
  let assert NotFound = router.route(Post, ["index.html"])
}

pub fn index_and_revalidation_test() {
  let resp = get("/")
  assert resp.status == 200
  assert header(resp, "content-type") == "text/html; charset=utf-8"
  assert header(resp, "cache-control") == "no-cache"
  assert header(resp, "referrer-policy") == "no-referrer"
  assert header(resp, "x-frame-options") == "DENY"
  assert header(resp, "content-security-policy") == "frame-ancestors 'none'"
  assert string.contains(simulate.read_body(resp), "<title>Kozo</title>")
  let etag = header(resp, "etag")
  assert string.starts_with(etag, "\"")
  let again =
    router.handle(
      simulate.request(Get, "/index.html")
        |> simulate.header("if-none-match", "\"other\", " <> etag),
      support.services(),
    )
  assert again.status == 304
  assert header(again, "etag") == etag
  assert simulate.read_body(again) == ""
}

pub fn fonts_are_immutable_test() {
  let resp = get("/fonts/kozo-fonts.css")
  assert resp.status == 200
  assert header(resp, "content-type") == "text/css; charset=utf-8"
  assert header(resp, "cache-control") == "public, max-age=31536000, immutable"
  assert get("/fonts/no-such-face.woff2").status == 404
  assert get("/no-such-script.js").status == 404
  assert get("/no-such-icon.svg").status == 404
  // Favicon is served as SVG and revalidated like other top-level assets.
  let favicon = get("/favicon.svg")
  assert favicon.status == 200
  assert header(favicon, "content-type") == "image/svg+xml"
  assert string.contains(simulate.read_body(favicon), "<svg")
  // Nothing outside the web app's directory is a file of it.
  assert web.lookup("/../gleam.toml") == Error(Nil)
  assert web.lookup("/fonts/../index.html") == Error(Nil)
  assert web.lookup("/fonts") == Error(Nil)
}

pub fn app_pages_fall_back_to_the_index_test() {
  let resp = get("/w/ws_1/notes/paper-and-ink.md")
  assert resp.status == 200
  assert header(resp, "content-type") == "text/html; charset=utf-8"
  // API paths stay JSON problems.
  let api = get("/api/v1/nope")
  assert api.status == 404
  assert string.contains(header(api, "content-type"), "application/json")
}
