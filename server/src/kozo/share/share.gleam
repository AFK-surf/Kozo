//// Public sharing renders one published document and its authorized media.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/doc/markdown
import kozo/doc/published
import kozo/doc/service.{type Doc}
import kozo/media/asset.{type Reply, Bytes, Reply}
import kozo/share/html
import kozo/storage/port.{type Storage}

pub type Site {
  Site(
    /// `https://kozo.example`: for absolute URLs in link previews.
    origin: String,
    /// A stylesheet with the self-hosted `@font-face` rules.
    fonts_href: String,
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
  #("vary", "Accept"),
]

/// The document and its fixed media storage. Synchronized shares can bind
/// a media address to a separate check of the current publication.
pub type Resolved {
  Resolved(
    storage: Storage,
    doc: Doc,
    media_authorizer: fn(String, String) ->
      Result(fn() -> Result(Nil, Problem), Problem),
  )
}

/// Render all share formats from a single authorized document and media view.
pub fn respond_resolved(
  resolve: fn(String) -> Result(Resolved, Problem),
  site: Site,
  route: Route,
  range range: Option(String),
  if_none_match if_none_match: Option(String),
) -> Reply {
  case resolve(route.token), route {
    Error(problem.WorkspaceUpgrading), _ -> upgrading(route)
    Error(error), _ -> share_problem(error)
    Ok(Resolved(storage, doc, media_authorizer)), Asset(token: _, name:) -> {
      let hash = case string.split_once(name, ".") {
        Ok(#(hash, _)) -> hash
        Error(_) -> name
      }
      // Only what the document mentions now, under the extension it mentions.
      case list.key_find(doc.assets, hash) {
        Ok(ext) if name == hash || name == hash <> "." <> ext ->
          case media_authorizer(hash, ext) {
            Error(error) -> share_problem(error)
            Ok(check) ->
              case check() {
                Error(error) -> share_problem(error)
                Ok(_) ->
                  asset.serve_published(
                    storage,
                    asset.path_of(hash, ext),
                    hash,
                    ext,
                    range,
                    if_none_match,
                  )
                  |> asset.with_authorized_read(fn() {
                    check() |> result.map_error(published.storage_error)
                  })
              }
          }
        _ -> not_found()
      }
    }
    Ok(Resolved(doc:, ..)), Markdown(_) ->
      conditional(if_none_match, "\"" <> doc.rev <> "\"", fn() {
        #([#("content-type", "text/markdown; charset=utf-8")], doc.content)
      })
    Ok(Resolved(storage:, doc:, media_authorizer:)), Page(token) -> {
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
            size_of: sizes(storage, parsed, doc.assets, media_authorizer),
          )
        #(html_headers, html.page(parsed, page))
      })
    }
  }
}

fn share_problem(error: Problem) -> Reply {
  case error {
    problem.Missing(_) -> not_found()
    _ -> unavailable()
  }
}

/// Pixel sizes of the images the document shows as blocks, read from the
/// start of each file.
fn sizes(
  storage: Storage,
  doc: markdown.Document,
  assets: List(#(String, String)),
  authorize: fn(String, String) -> Result(fn() -> Result(Nil, Problem), Problem),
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
      use check <- result.try(
        authorize(ref.0, ext) |> result.replace_error(Nil),
      )
      use _ <- result.try(check() |> result.replace_error(Nil))
      case asset.describe_at(storage, asset.path_of(ref.0, ext), ref.0, ext) {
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
    True -> Reply(304, page_headers(etag), Bytes(<<>>))
    False -> {
      let #(headers, body) = make()
      Reply(200, list.append(headers, page_headers(etag)), Bytes(<<body:utf8>>))
    }
  }
}

fn page_headers(etag: String) -> List(#(String, String)) {
  [#("etag", etag), #("cache-control", "private, no-cache"), ..private_headers]
}

fn upgrading(route: Route) -> Reply {
  let headers = [
    #("retry-after", "1"),
    #("cache-control", "no-store"),
    ..private_headers
  ]
  case route {
    Page(_) ->
      Reply(
        503,
        list.append(html_headers, headers),
        Bytes(<<
          "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta http-equiv=\"refresh\" content=\"1\"><title>Preparing this document</title><p>This workspace is being upgraded. This page will reload automatically.</p></html>":utf8,
        >>),
      )
    Markdown(_) | Asset(_, _) ->
      Reply(
        503,
        [#("content-type", "application/json"), ..headers],
        Bytes(<<"{\"error\":\"workspace_upgrading\"}":utf8>>),
      )
  }
}

fn unavailable() -> Reply {
  Reply(
    503,
    [
      #("content-type", "text/plain; charset=utf-8"),
      #("cache-control", "no-store"),
      #("retry-after", "5"),
    ],
    Bytes(<<"the storage is not available, try again":utf8>>),
  )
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
