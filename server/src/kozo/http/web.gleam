//// The web app and its fonts: the files of kozo's priv directory, which the
//// native build carries inside the executable (`beamc --embed`), so the
//// server needs no web directory beside it.  A path that is not a file of the
//// build is a page of the app, answered with its `index.html`.

import gleam/bytes_tree
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/string
import kozo/http/transport.{type In, type Reply}

/// The stylesheet of the self-hosted fonts (also linked by public shares).
pub const fonts_css = "/fonts/kozo-fonts.css"

/// A file of the web build.
pub type Asset {
  Asset(
    content_type: String,
    etag: String,
    cache_control: String,
    bytes: BitArray,
  )
}

/// The file served at `path` (`/`, `/index.html`, `/kozo_web.wasm`,
/// `/fonts/kozo-fonts.css`, ...).
pub fn lookup(path: String) -> Result(Asset, Nil) {
  case path {
    "/" -> lookup_asset("/index.html")
    _ -> lookup_asset(path)
  }
  |> result_to_asset
}

fn result_to_asset(
  found: Result(#(String, String, String, BitArray), Nil),
) -> Result(Asset, Nil) {
  case found {
    Ok(#(content_type, etag, cache_control, bytes)) ->
      Ok(Asset(content_type:, etag:, cache_control:, bytes:))
    Error(Nil) -> Error(Nil)
  }
}

@external(erlang, "kozo_ffi", "web_asset")
fn lookup_asset(
  path: String,
) -> Result(#(String, String, String, BitArray), Nil)

/// What a `GET` of `path` answers: the file, else (for a path that does not
/// name a file) the app's page, which reads its route from the location.
pub fn serve(req: In, path: String) -> Reply {
  case lookup(path) {
    Ok(asset) -> respond(req, asset)
    Error(Nil) ->
      case names_a_file(path) {
        True -> not_found()
        False ->
          case lookup("/index.html") {
            Ok(index) -> respond(req, index)
            Error(Nil) -> not_found()
          }
      }
  }
}

/// Fonts and files with an extension the build makes are never app pages:
/// a missing one is a 404, not the page.
fn names_a_file(path: String) -> Bool {
  string.starts_with(path, "/fonts/")
  || list.any(
    [
      ".js", ".mjs", ".wasm", ".css", ".woff2", ".map", ".ico", ".png", ".svg",
      ".json",
    ],
    string.ends_with(path, _),
  )
}

fn not_found() -> Reply {
  response.new(404)
  |> response.set_header("content-type", "text/plain")
  |> response.set_body(transport.Bytes(bytes_tree.from_string("Not found")))
}

fn respond(req: In, asset: Asset) -> Reply {
  let not_modified = case request.get_header(req, "if-none-match") {
    Ok(tags) ->
      string.split(tags, ",")
      |> list.map(string.trim)
      |> list.any(fn(tag) { tag == asset.etag || tag == "*" })
    Error(Nil) -> False
  }
  let resp = case not_modified {
    True ->
      response.new(304) |> response.set_body(transport.Bytes(bytes_tree.new()))
    False ->
      response.new(200)
      |> response.set_header("content-type", asset.content_type)
      |> response.set_body(
        transport.Bytes(bytes_tree.from_bit_array(asset.bytes)),
      )
  }
  resp
  |> response.set_header("etag", asset.etag)
  |> response.set_header("cache-control", asset.cache_control)
  |> response.set_header("x-content-type-options", "nosniff")
  |> response.set_header("referrer-policy", "no-referrer")
  |> response.set_header("x-frame-options", "DENY")
  |> response.set_header("content-security-policy", "frame-ancestors 'none'")
}
