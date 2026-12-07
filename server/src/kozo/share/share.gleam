//// Public sharing of one document (DESIGN.md D12).
////
//// A share is a random token that points at `{ workspace, path }`.  It is
//// live: every request reads the document as it is now, so there is nothing
//// to republish, and revoking is deleting the record.  Where the records are
//// kept is the control plane's business: this module is handed a `Shares`.

import gleam/bit_array
import gleam/crypto
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/doc/markdown
import kozo/doc/service.{type DocError, type Workspace}
import kozo/media/asset.{type Reply, Bytes, Reply}
import kozo/share/html
import kozo/store/model.{type Share, Share}

/// The record store, as the control plane provides it.
pub type Shares {
  Shares(
    put: fn(Share) -> Result(Nil, String),
    get: fn(String) -> Result(Share, Nil),
    delete: fn(String) -> Result(Nil, String),
    /// Every share of a workspace.
    of_workspace: fn(String) -> List(Share),
  )
}

pub type ShareError {
  Doc(DocError)
  /// No such share in this workspace.
  NotFound
  Store(String)
}

/// 192 random bits, URL-safe: 32 characters of `A-Z a-z 0-9 - _`.
pub fn new_token() -> String {
  crypto.strong_random_bytes(24) |> bit_array.base64_url_encode(False)
}

/// Share the document at `path`.  Sharing it again answers with the share it
/// already has.
pub fn create(
  shares: Shares,
  ws: Workspace,
  workspace_id: String,
  path: String,
  actor: String,
) -> Result(Share, ShareError) {
  use doc <- result.try(service.get(ws, path) |> result.map_error(Doc))
  case
    list.find(shares.of_workspace(workspace_id), fn(s) { s.path == doc.path })
  {
    Ok(existing) -> Ok(existing)
    Error(_) -> {
      let share =
        Share(
          token: new_token(),
          workspace_id:,
          path: doc.path,
          created_by: actor,
          created_at: ws.now_ms(),
        )
      shares.put(share) |> result.map_error(Store) |> result.replace(share)
    }
  }
}

pub fn of_workspace(shares: Shares, workspace_id: String) -> List(Share) {
  shares.of_workspace(workspace_id)
}

/// Stop sharing.  The token must be one of this workspace's.
pub fn revoke(
  shares: Shares,
  workspace_id: String,
  token: String,
) -> Result(Nil, ShareError) {
  case shares.get(token) {
    Ok(share) if share.workspace_id == workspace_id ->
      shares.delete(token) |> result.map_error(Store)
    _ -> Error(NotFound)
  }
}

/// The `moved` callback of a workspace: shares of each `from` now point at
/// its `to`, so a link survives a rename (or its folder's move).  The
/// workspace's shares are read once, however many documents moved.
pub fn follow_moves(
  shares: Shares,
  workspace_id: String,
) -> fn(List(#(String, String))) -> Nil {
  fn(moves) {
    case moves {
      [] -> Nil
      _ -> {
        let to = dict.from_list(moves)
        shares.of_workspace(workspace_id)
        |> list.each(fn(s) {
          case dict.get(to, s.path) {
            Ok(dest) -> shares.put(Share(..s, path: dest))
            Error(_) -> Ok(Nil)
          }
        })
      }
    }
  }
}

// --- the public routes -------------------------------------------------------

pub type Site {
  Site(
    /// `https://kozo.example`: for absolute URLs in link previews.
    origin: String,
    /// A stylesheet with the self-hosted `@font-face` rules, if any.
    fonts_href: Option(String),
  )
}

pub type Route {
  /// `/s/<token>`
  Page(token: String)
  /// `/s/<token>.md`, or `/s/<token>` with `Accept: text/markdown`
  Markdown(token: String)
  /// `/s/<token>/assets/<sha256>` (an extension may follow the hash)
  Asset(token: String, name: String)
}

/// What `/s/<name>` asks for: the Markdown when the name ends in `.md` or
/// the client asks for Markdown and not for HTML, else the page.
pub fn page_route(name: String, accept: Option(String)) -> Route {
  let wants_markdown = case accept {
    Some(value) -> {
      let lower = string.lowercase(value)
      string.contains(lower, "text/markdown")
      && !string.contains(lower, "text/html")
    }
    None -> False
  }
  case string.ends_with(name, ".md"), wants_markdown {
    True, _ -> Markdown(string.drop_end(name, 3))
    False, True -> Markdown(name)
    False, False -> Page(name)
  }
}

const html_headers = [
  #("content-type", "text/html; charset=utf-8"),
  // No script, no frames, nothing loaded but images, media, fonts and styles.
  #(
    "content-security-policy",
    "default-src 'none'; img-src 'self' https: http: data:; media-src 'self' https: http:; style-src 'unsafe-inline' 'self'; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  ),
]

/// The URL holds the token: it must not travel in a Referer, be indexed, or
/// be kept by a shared cache.
const private_headers = [
  #("referrer-policy", "no-referrer"),
  #("x-robots-tag", "noindex"),
  #("x-content-type-options", "nosniff"),
  #("cache-control", "private, no-cache"),
  #("vary", "Accept"),
]

/// Answer a public request.  `open` gives the workspace of a share.  An
/// unknown token, a revoked share, a missing document and an asset the
/// document does not use are all the same `404`.
pub fn respond(
  shares: Shares,
  open: fn(String) -> Result(Workspace, Nil),
  site: Site,
  route: Route,
  range range: Option(String),
  if_none_match if_none_match: Option(String),
) -> Reply {
  let found = {
    use share <- result.try(shares.get(route.token))
    use ws <- result.try(open(share.workspace_id))
    use doc <- result.map(
      service.get(ws, share.path) |> result.replace_error(Nil),
    )
    #(ws, doc)
  }
  case found, route {
    Error(_), _ -> not_found()
    Ok(#(ws, doc)), Asset(token: _, name:) -> {
      let hash = case string.split_once(name, ".") {
        Ok(#(hash, _)) -> hash
        Error(_) -> name
      }
      // Only what the document mentions now, under the extension it mentions.
      case list.key_find(doc.assets, hash) {
        Ok(ext) if name == hash || name == hash <> "." <> ext ->
          asset.serve(ws.storage, hash:, ext:, range:, if_none_match:)
        _ -> not_found()
      }
    }
    Ok(#(_, doc)), Markdown(_) ->
      conditional(if_none_match, "\"" <> doc.rev <> "\"", fn() {
        #([#("content-type", "text/markdown; charset=utf-8")], doc.content)
      })
    Ok(#(ws, doc)), Page(token) -> {
      let parsed = markdown.parse(doc.content)
      let font = option.unwrap(doc.font, markdown.Sans)
      // The page changes with the document and with how it is typeset.
      let etag = "\"" <> doc.rev <> "-" <> markdown.font_name(font) <> "\""
      conditional(if_none_match, etag, fn() {
        let page =
          html.Page(
            title: doc.title,
            font:,
            asset_base: "/s/" <> token <> "/assets/",
            markdown_href: "/s/" <> token <> ".md",
            origin: site.origin,
            href: "/s/" <> token,
            fonts_href: site.fonts_href,
            size_of: sizes(ws, parsed, doc.assets),
          )
        #(html_headers, html.page(parsed, page))
      })
    }
  }
}

/// Pixel sizes of the images the document shows as blocks, read from the
/// start of each file.
fn sizes(
  ws: Workspace,
  doc: markdown.Document,
  assets: List(#(String, String)),
) -> fn(String) -> Option(#(Int, Int)) {
  let shown =
    list.flat_map(doc.blocks, fn(b) {
      case b.block {
        markdown.Image(_, src) -> markdown.asset_refs(src)
        _ -> []
      }
    })
    |> list.unique
    |> list.take(64)
  let known =
    list.filter_map(shown, fn(ref) {
      use ext <- result.try(list.key_find(assets, ref.0))
      case asset.describe(ws.storage, ref.0, ext) {
        Ok(asset.Asset(width: Some(w), height: Some(h), ..)) ->
          Ok(#(ref.0, #(w, h)))
        _ -> Error(Nil)
      }
    })
  fn(hash) { list.key_find(known, hash) |> option.from_result }
}

fn conditional(
  if_none_match: Option(String),
  etag: String,
  make: fn() -> #(List(#(String, String)), String),
) -> Reply {
  let has_it = case if_none_match {
    Some(tags) ->
      string.split(tags, ",")
      |> list.map(string.trim)
      |> list.any(fn(tag) { tag == etag || tag == "W/" <> etag })
    None -> False
  }
  case has_it {
    True -> Reply(304, [#("etag", etag), ..private_headers], Bytes(<<>>))
    False -> {
      let #(headers, body) = make()
      Reply(
        200,
        list.flatten([headers, [#("etag", etag)], private_headers]),
        Bytes(<<body:utf8>>),
      )
    }
  }
}

fn not_found() -> Reply {
  Reply(
    404,
    [
      #("content-type", "text/html; charset=utf-8"),
      #(
        "content-security-policy",
        "default-src 'none'; style-src 'unsafe-inline'",
      ),
      #("cache-control", "no-store"),
      #("x-robots-tag", "noindex"),
      #("x-content-type-options", "nosniff"),
    ],
    Bytes(<<
      "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\n<title>Not found</title>\n<style>:root{color-scheme:light dark}body{margin:0;min-height:100vh;display:grid;place-items:center;background:#faf8f3;color:#8d867b;font:16px/1.6 system-ui,sans-serif}@media (prefers-color-scheme:dark){body{background:#1a1917;color:#857e73}}</style>\n</head>\n<body><p>This page does not exist, or is no longer shared.</p></body>\n</html>\n":utf8,
    >>),
  )
}
