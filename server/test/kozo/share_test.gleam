//// Public shares: the records, the page, the raw Markdown and the assets.

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/auth/context
import kozo/auth/problem
import kozo/doc/published
import kozo/doc/service.{type Workspace}
import kozo/http/mist_adapter
import kozo/http/transport
import kozo/media/asset.{Bytes, Reply}
import kozo/media/stage
import kozo/media_fixtures as fx
import kozo/mem_storage.{type Tree}
import kozo/share/html
import kozo/share/http as share_http
import kozo/share/share.{type Shares, Site}
import kozo/share/store
import kozo/storage/port
import kozo/store/control
import kozo/store/model.{Share}
import kozo/store/share_locator
import kozo/store/workspace_record
import kozo/support
import kozo/sync/engine
import kozo/sync/model as sync
import kozo/sync/state
import kozo/workspace/access
import kozo/workspace/workspace as spaces
import mist

/// The real record store, on a control plane kept in memory.
fn mem_shares() -> Shares {
  let #(_, storage) = mem_storage.new()
  store.shares(control.new(storage))
}

type World {
  World(tree: Tree, ws: Workspace, shares: Shares)
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

fn world() -> World {
  let #(tree, storage) = mem_storage.new()
  let shares = mem_shares()
  let ws =
    service.workspace(
      "share-" <> int.to_string(unique()),
      storage,
      fn(_) { Nil },
      share.follow_moves(shares, "ws_1"),
    )
  World(tree:, ws:, shares:)
}

const site =
  Site(origin: "https://kozo.example", fonts_href: "/fonts/kozo-fonts.css")

fn get(w: World, path: String, accept: option.Option(String)) -> asset.Reply {
  let segments = string.split(path, "/") |> list.filter(fn(s) { s != "" })
  case route(segments, accept) {
    Ok(route) ->
      share.respond(
        w.shares,
        fn(id) {
          case id {
            "ws_1" -> Ok(w.ws)
            _ -> Error(share.NotFound)
          }
        },
        site,
        route,
        range: None,
        if_none_match: None,
      )
    // Not a share route at all: the router answers 404.
    Error(_) -> Reply(404, [], Bytes(<<>>))
  }
}

/// As the router maps paths to share routes.
fn route(
  segments: List(String),
  accept: option.Option(String),
) -> Result(share.Route, Nil) {
  case segments {
    ["s", name] -> Ok(share.page_route(name, accept))
    ["s", token, "assets", name] -> Ok(share.Asset(token, name))
    _ -> Error(Nil)
  }
}

fn text(reply: asset.Reply) -> String {
  let assert Bytes(bytes) = reply.body
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

fn header(reply: asset.Reply, name: String) -> Result(String, Nil) {
  list.key_find(reply.headers, name)
}

// --- records ---------------------------------------------------------------------

pub fn a_share_is_a_token_for_a_path_test() {
  let w = world()
  mem_storage.plant(w.tree, "Notes/Paper.md", "# Paper\n")
  let assert Ok(made) =
    share.create(w.shares, w.ws, "ws_1", "Notes/Paper.md", "u1")
  assert made.workspace_id == "ws_1" && made.path == "Notes/Paper.md"
  assert made.created_by == "u1"
  assert string.length(made.token) == 32
  assert list.all(string.to_graphemes(made.token), string.contains(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
    _,
  ))
  assert share.new_token() != share.new_token()
  // Sharing again is the same share; sharing nothing is an error.
  assert share.create(w.shares, w.ws, "ws_1", "Notes/Paper.md", "u2")
    == Ok(made)
  let assert Error(share.Doc(service.NotFound)) =
    share.create(w.shares, w.ws, "ws_1", "Notes/Nope.md", "u1")
  assert share.of_workspace(w.shares, "ws_1") == Ok([made])
  assert share.of_workspace(w.shares, "ws_2") == Ok([])
  // Sharing wrote nothing into the document.
  assert w.ws.storage.read_all("Notes/Paper.md") == Ok(<<"# Paper\n":utf8>>)

  // A move is followed: the same token serves the document at its new path.
  let assert Ok(service.Moved(_, to)) =
    service.move(w.ws, "Notes/Paper.md", "archive/Ink", "u1")
  assert to == "archive/ink.md"
  assert w.shares.get(made.token) == Ok(Share(..made, path: "archive/ink.md"))
  assert get(w, "/s/" <> made.token, None).status == 200

  // Another workspace cannot revoke it; its own can, and then it is gone.
  assert share.revoke(w.shares, "ws_2", made.token) == Error(share.NotFound)
  assert share.revoke(w.shares, "ws_1", made.token) == Ok(Nil)
  assert share.revoke(w.shares, "ws_1", made.token) == Error(share.NotFound)
  assert get(w, "/s/" <> made.token, None).status == 404
  assert get(w, "/s/" <> made.token <> ".md", None).status == 404
}

pub fn routes_test() {
  assert route(["s", "tok"], None) == Ok(share.Page("tok"))
  assert route(["s", "tok.md"], None) == Ok(share.Markdown("tok"))
  assert route(["s", "tok"], Some("text/markdown")) == Ok(share.Markdown("tok"))
  assert route(["s", "tok"], Some("text/markdown, text/plain;q=0.5"))
    == Ok(share.Markdown("tok"))
  // A browser that lists both wants the page.
  assert route(["s", "tok"], Some("text/html,text/markdown;q=0.9,*/*;q=0.8"))
    == Ok(share.Page("tok"))
  assert route(["s", "tok", "assets", "abc"], None)
    == Ok(share.Asset("tok", "abc"))
  assert route(["s"], None) == Error(Nil)
  assert route(["s", "tok", "other"], None) == Error(Nil)
  assert route(["api", "v1"], None) == Error(Nil)
}

// --- the page --------------------------------------------------------------------

pub fn the_page_is_typeset_static_html_test() {
  let w = world()
  let png = fx.decode(fx.png_37x21)
  let assert Ok(image) = asset.put(w.ws.storage, png)
  let movie = <<24:size(32), "ftypisom":utf8, 512:size(32), "isomiso2":utf8>>
  let assert Ok(clip) = asset.put(w.ws.storage, movie)
  let source =
    "---\nfont: serif\ntags: [a]\n---\n\n# 纸与墨\n\n一段**中文**与 *English* 混排，`code` 和[链接](https://example.com/a?b=1&c=2)。\n\n"
    <> asset.markdown(image, "封面")
    <> "\n\n"
    <> asset.markdown(clip, "")
    <> "\n\n- one\n    - nested\n- [x] done\n\n3. three\n4. four\n\n> quoted\n\n```gleam\nlet x = 1 < 2\n```\n\n---\n\n| a | b |\n|---|---|\n"
  mem_storage.plant(w.tree, "paper.md", source)
  let assert Ok(made) = share.create(w.shares, w.ws, "ws_1", "paper.md", "u")
  let token = made.token

  let reply = get(w, "/s/" <> token, Some("text/html"))
  assert reply.status == 200
  assert header(reply, "content-type") == Ok("text/html; charset=utf-8")
  assert header(reply, "referrer-policy") == Ok("no-referrer")
  assert header(reply, "x-robots-tag") == Ok("noindex")
  assert header(reply, "cache-control") == Ok("private, no-cache")
  let assert Ok(csp) = header(reply, "content-security-policy")
  assert string.starts_with(csp, "default-src 'none';")
  assert !string.contains(csp, "script-src")
  let page = text(reply)
  let has = string.contains(page, _)

  assert string.starts_with(page, "<!doctype html>\n")
  assert has("<title>纸与墨</title>")
  assert has("<link rel=\"icon\" type=\"image/svg+xml\" href=\"/favicon.svg\">")
  // The serif preset, the 680px measure, 1.8 line height, light and dark.
  // mbface8: the serif face of the self-hosted fonts the page links.
  assert has(":root{--font:mbface8,\"Source Serif 4\",\"Noto Serif SC\"")
  assert has("max-width:680px") && has("line-height:1.8")
  assert has("@media (prefers-color-scheme:dark)")
  assert has("<link rel=\"stylesheet\" href=\"/fonts/kozo-fonts.css\">")
  // Link previews.
  assert has("<meta property=\"og:title\" content=\"纸与墨\">")
  assert has(
    "<meta property=\"og:description\" content=\"一段中文与 English 混排，code 和链接。",
  )
  assert has(
    "<meta property=\"og:url\" content=\"https://kozo.example/s/"
    <> token
    <> "\">",
  )
  assert has(
    "<meta property=\"og:image\" content=\"https://kozo.example/s/"
    <> token
    <> "/assets/"
    <> image.hash
    <> "\">",
  )
  // The blocks.
  assert has("<h1>纸与墨</h1>")
  assert list.length(string.split(page, "<h1>")) == 2
  assert has(
    "<p>一段<strong>中文</strong>与 <em>English</em> 混排，<code>code</code> 和<a href=\"https://example.com/a?b=1&amp;c=2\" rel=\"noopener noreferrer nofollow\">链接</a>。</p>",
  )
  assert has(
    "<figure><img src=\"/s/"
    <> token
    <> "/assets/"
    <> image.hash
    <> "\" alt=\"封面\" width=\"37\" height=\"21\" loading=\"lazy\" decoding=\"async\"><figcaption>封面</figcaption></figure>",
  )
  assert has(
    "<figure><video controls preload=\"metadata\" playsinline src=\"/s/"
    <> token
    <> "/assets/"
    <> clip.hash
    <> "\"></video></figure>",
  )
  assert has(
    "<ul>\n<li>one\n<ul>\n<li>nested</li>\n</ul>\n</li>\n<li class=\"task\"><input type=\"checkbox\" disabled checked> done</li>\n</ul>\n",
  )
  assert has("<ol start=\"3\">\n<li>three</li>\n<li>four</li>\n</ol>\n")
  assert has("<blockquote>\n<p>quoted</p>\n</blockquote>")
  assert has(
    "<pre><code class=\"language-gleam\">let x = 1 &lt; 2\n</code></pre>",
  )
  assert has("<hr>")
  assert has("<pre class=\"raw\">| a | b |\n|---|---|</pre>")
  assert has(
    "<footer><a href=\"/s/" <> token <> ".md\">Raw Markdown</a></footer>",
  )
  assert !has("<script") && !has("font: serif")

  // A document without a heading of its own gets its title as one, in the
  // default font.
  mem_storage.plant(w.tree, "Plain Note.md", "just text\n")
  let assert Ok(plain) =
    share.create(w.shares, w.ws, "ws_1", "Plain Note.md", "u")
  let page = text(get(w, "/s/" <> plain.token, None))
  // Named by its own first words: they are its title, not set again above it.
  assert string.contains(page, "<title>just text</title>")
  assert string.contains(page, "<main>\n<p>just text</p>")
  assert !string.contains(page, "<h1>")
  assert string.contains(page, ":root{--font:mbface1,\"Inter\",\"PingFang SC\"")
  assert string.contains(
    page,
    "<meta name=\"twitter:card\" content=\"summary\">",
  )

  // Conditional requests.
  let assert Ok(etag) = header(reply, "etag")
  let assert Ok(route) = route(["s", token], None)
  let again =
    share.respond(
      w.shares,
      fn(_) { Ok(w.ws) },
      site,
      route,
      range: None,
      if_none_match: Some(etag),
    )
  assert again.status == 304 && again.body == Bytes(<<>>)
  // Live: an edit shows at once, under a new etag.
  let assert Ok(doc) = service.get(w.ws, "paper.md")
  let assert Ok(_) =
    service.write(
      w.ws,
      path: doc.path,
      content: string.replace(doc.content, "quoted", "changed"),
      base_rev: Some(doc.rev),
      actor: "u",
    )
  let now = get(w, "/s/" <> token, None)
  assert string.contains(text(now), "<p>changed</p>")
  assert header(now, "etag") != Ok(etag)
}

pub fn nothing_in_a_document_becomes_markup_or_script_test() {
  let w = world()
  let source =
    "---\ntitle: \"</title><script>alert(1)</script>\"\n---\n\n"
    <> "Text <script>alert(2)</script> & <img src=x onerror=alert(3)> \"quoted\" 'single'.\n\n"
    <> "[click](javascript:alert(4)) [data](data:text/html,<script>alert(5)</script>) [vb](VBScript:msgbox) [js2](JaVaScRiPt:alert(6)) [tab](java\tscript:alert(7))\n\n"
    <> "[ok](https://example.com/\"onmouseover=\"alert(8)) [rel](../other.md) [frag](#top)\n\n"
    <> "![x\" onerror=\"alert(9)](https://example.com/i.png) ![](javascript:alert(10)) ![local](../../etc/passwd) ![data](data:image/svg+xml,<svg/onload=alert(11)>)\n\n"
    <> "<https://example.com/?q=<b>> <javascript:alert(12)>\n\n"
    <> "`<script>alert(13)</script>` **<b>bold</b>** *<i>*\n\n"
    <> "- item <script>alert(14)</script>\n\n"
    <> "> quote <script>alert(15)</script>\n\n"
    <> "## heading <script>alert(16)</script>\n\n"
    <> "```\"><script>alert(17)</script>\n</code></pre><script>alert(18)</script>\n```\n\n"
    <> "<div onclick=\"alert(19)\">\n<script>alert(20)</script>\n</div>\n\n"
    <> "<!-- --><script>alert(21)</script>\n"
  mem_storage.plant(w.tree, "xss.md", source)
  let assert Ok(made) = share.create(w.shares, w.ws, "ws_1", "xss.md", "u")
  let page = text(get(w, "/s/" <> made.token, None))
  let has = string.contains(page, _)

  // Not one tag or attribute from the document.
  assert !has("<script")
  assert !has("<img src=x") && !has("<div") && !has("<b>") && !has("<i>")
  assert !has("onerror=\"") && !has("onmouseover=\"") && !has("onclick=\"")
  assert !has("javascript:alert(4)\"") && !has("href=\"javascript")
  assert !has("href=\"JaVaScRiPt")
    && !has("href=\"VBScript")
    && !has("href=\"data:")
  assert !has("href=\"java") && !has("src=\"javascript") && !has("src=\"data:")
  assert !has("href=\"../other.md\"") && !has("src=\"../../etc/passwd\"")
  // What it says is there as text.
  assert has(
    "<title>&lt;/title&gt;&lt;script&gt;alert(1)&lt;/script&gt;</title>",
  )
  assert has(
    "Text &lt;script&gt;alert(2)&lt;/script&gt; &amp; &lt;img src=x onerror=alert(3)&gt; &quot;quoted&quot; &#39;single&#39;.",
  )
  assert has("<code>&lt;script&gt;alert(13)&lt;/script&gt;</code>")
  assert has("<strong>&lt;b&gt;bold&lt;/b&gt;</strong>")
  assert has("<li>item &lt;script&gt;alert(14)&lt;/script&gt;</li>")
  assert has("<p>quote &lt;script&gt;alert(15)&lt;/script&gt;</p>")
  assert has("<h2>heading &lt;script&gt;alert(16)&lt;/script&gt;</h2>")
  assert has("&lt;/code&gt;&lt;/pre&gt;&lt;script&gt;alert(18)&lt;/script&gt;")
  assert has("<pre class=\"raw\">&lt;div onclick=&quot;alert(19)&quot;&gt;")
  // The allowed link keeps its quote as an entity inside the attribute.
  assert has("<a href=\"https://example.com/&quot;onmouseover=&quot;alert(8)\"")
  assert has("<a href=\"#top\"")
  assert has("alt=\"x&quot; onerror=&quot;alert(9)\"")
  // Every `<` in the body is one of ours.
  let assert Ok(#(_, body)) = string.split_once(page, "<main>")
  let tags =
    string.split(body, "<")
    |> list.drop(1)
    |> list.map(fn(part) {
      let name = string.split(part, ">") |> list.first
      let assert Ok(name) = name
      let assert Ok(word) = string.split(name, " ") |> list.first
      string.replace(word, "/", "")
    })
    |> list.unique
    |> list.sort(string.compare)
  assert tags
    == [
      "a", "blockquote", "body", "code", "em", "footer", "h1", "h2", "html",
      "img", "li", "main", "p", "pre", "strong", "ul",
    ]
}

pub fn inline_marks_test() {
  let inline = html.inline(_, "/s/t/assets/")
  assert inline("a **b** *c* _d_ __e__ ~~f~~")
    == "a <strong>b</strong> <em>c</em> <em>d</em> <strong>e</strong> <del>f</del>"
  assert inline("snake_case_name and 2 * 3 * 4 and a*b")
    == "snake_case_name and 2 * 3 * 4 and a*b"
  assert inline("*a **b** c*") == "<em>a <strong>b</strong> c</em>"
  assert inline("``a ` b`` and `` ` ``")
    == "<code>a ` b</code> and <code>`</code>"
  assert inline("\\*not\\* \\<b\\> \\\\") == "*not* &lt;b&gt; \\"
  assert inline("line  \nbreak\\\nagain\nsoft")
    == "line<br>\nbreak<br>\nagain\nsoft"
  assert inline(
      "[a [b] c](https://e.com/x_(y)) [![i](https://e.com/i.png)](https://e.com)",
    )
    == "<a href=\"https://e.com/x_(y)\" rel=\"noopener noreferrer nofollow\">a [b] c</a> <a href=\"https://e.com\" rel=\"noopener noreferrer nofollow\"><img src=\"https://e.com/i.png\" alt=\"i\" loading=\"lazy\" decoding=\"async\"></a>"
  assert inline(
      "[t](https://e.com \"title\") <https://e.com/a> [no link] [x](y",
    )
    == "<a href=\"https://e.com\" rel=\"noopener noreferrer nofollow\">t</a> <a href=\"https://e.com/a\" rel=\"noopener noreferrer nofollow\">https://e.com/a</a> [no link] [x](y"
  assert inline("unclosed **bold and `code") == "unclosed **bold and `code"
  assert html.plain("a **b** [c](https://e.com) ![d](x.png) `e`") == "a b c d e"
  assert html.safe_href("https://e.com") == Ok("https://e.com")
  assert html.safe_href("MAILTO:lin@example.com")
    == Ok("MAILTO:lin@example.com")
  use bad <- list.each([
    "javascript:x",
    " https://e.com",
    "//e.com",
    "x.md",
    "",
    "https://e.com/a b",
    "ftp://e.com",
  ])
  assert html.safe_href(bad) == Error(Nil)
}

// --- Markdown and assets ---------------------------------------------------------

pub fn the_markdown_route_is_the_file_test() {
  let w = world()
  let source = "---\nfont: mono\n---\n\n# 原文\n\n<script>x</script>\n"
  mem_storage.plant(w.tree, "raw.md", source)
  let assert Ok(made) = share.create(w.shares, w.ws, "ws_1", "raw.md", "u")
  let reply = get(w, "/s/" <> made.token <> ".md", None)
  assert reply.status == 200 && text(reply) == source
  assert header(reply, "content-type") == Ok("text/markdown; charset=utf-8")
  assert header(reply, "x-content-type-options") == Ok("nosniff")
  assert header(reply, "etag")
    == Ok("\"" <> service.rev_of(<<source:utf8>>) <> "\"")
  let negotiated = get(w, "/s/" <> made.token, Some("text/markdown"))
  assert text(negotiated) == source
    && header(negotiated, "vary") == Ok("Accept")
  assert get(w, "/s/unknown-token.md", None).status == 404
  assert get(w, "/s/unknown-token", None).status == 404
}

pub fn only_assets_the_document_uses_are_served_test() {
  let w = world()
  let png = fx.decode(fx.png_37x21)
  let assert Ok(used) = asset.put(w.ws.storage, png)
  let assert Ok(secret) = asset.put(w.ws.storage, fx.decode(fx.gif_5x9))
  let assert Ok(other_docs) =
    asset.put(w.ws.storage, fx.decode(fx.jpeg_301x127))
  mem_storage.plant(w.tree, "shared.md", asset.markdown(used, "") <> "\n")
  mem_storage.plant(
    w.tree,
    "private.md",
    asset.markdown(other_docs, "") <> "\n",
  )
  let assert Ok(made) = share.create(w.shares, w.ws, "ws_1", "shared.md", "u")
  let base = "/s/" <> made.token <> "/assets/"

  let reply = get(w, base <> used.hash, None)
  assert reply.status == 200 && reply.body == Bytes(png)
  assert header(reply, "content-type") == Ok("image/png")
  assert header(reply, "cache-control")
    == Ok("public, max-age=31536000, immutable")
  assert header(reply, "etag") == Ok("\"" <> used.hash <> "\"")
  assert get(w, base <> used.hash <> ".png", None).status == 200
  // Range passes through.
  let assert Ok(route) = route(["s", made.token, "assets", used.hash], None)
  let part =
    share.respond(
      w.shares,
      fn(_) { Ok(w.ws) },
      site,
      route,
      range: Some("bytes=1-3"),
      if_none_match: None,
    )
  assert part.status == 206 && part.body == Bytes(<<"PNG":utf8>>)
  assert header(part, "content-range") == Ok("bytes 1-3/113")

  // In the workspace but not in this document: 404, whatever is tried.
  list.each(
    [
      secret.hash,
      secret.hash <> ".gif",
      other_docs.hash,
      used.hash <> ".gif",
      used.hash <> ".png/../" <> secret.hash,
      "../../shared.md",
      "..%2f..%2fshared.md",
      string.repeat("0", 64),
      "",
    ],
    fn(name) {
      assert get(w, base <> name, None).status == 404
    },
  )
  // An unknown token never reaches storage; a removed reference stops at once.
  assert get(w, "/s/nope/assets/" <> used.hash, None).status == 404
  let assert Ok(_) =
    service.write(
      w.ws,
      "shared.md",
      "no image any more\n",
      Some(service.rev_of(<<asset.markdown(used, ""):utf8, "\n":utf8>>)),
      "u",
    )
  assert get(w, base <> used.hash, None).status == 404
}

/// Through the server: negotiation by header, and other paths left alone.
pub fn the_routes_over_http_test() {
  let w = world()
  mem_storage.plant(w.tree, "live.md", "# Live\n\nbody\n")
  let assert Ok(made) = share.create(w.shares, w.ws, "ws_1", "live.md", "u")
  let port_inbox = process.new_subject()
  let assert Ok(_) =
    mist.new(
      mist_adapter.handler(fn(req) {
        case route(request.path_segments(req), share_http.accept(req)) {
          Ok(route) ->
            share_http.handle(req, w.shares, fn(_) { Ok(w.ws) }, site, route)
          Error(_) ->
            response.new(418)
            |> response.set_body(transport.Bytes(bytes_tree.new()))
        }
      }),
    )
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(port_inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(port_inbox, 2000)
  let base = "http://127.0.0.1:" <> int.to_string(port)
  let #(status, headers, body) =
    call(http.Get, base <> "/s/" <> made.token, [], <<>>)
  assert status == 200
  assert list.key_find(headers, "content-type")
    == Ok("text/html; charset=utf-8")
  let assert Ok(page) = bit_array.to_string(body)
  assert string.contains(page, "<h1>Live</h1>\n<p>body</p>")
  let #(_, headers, body) =
    call(
      http.Get,
      base <> "/s/" <> made.token,
      [#("accept", "text/markdown")],
      <<>>,
    )
  assert body == <<"# Live\n\nbody\n":utf8>>
  assert list.key_find(headers, "content-type")
    == Ok("text/markdown; charset=utf-8")
  let #(status, _, body) =
    call(http.Get, base <> "/s/" <> made.token <> ".md", [], <<>>)
  assert status == 200 && body == <<"# Live\n\nbody\n":utf8>>
  let #(status, _, _) = call(http.Get, base <> "/s/wrong", [], <<>>)
  assert status == 404
  let #(status, _, _) = call(http.Get, base <> "/api/v1/x", [], <<>>)
  assert status == 418
}

@external(erlang, "kozo_media_test_ffi", "http")
fn call(
  method: http.Method,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> #(Int, List(#(String, String)), BitArray)

pub fn a_prepared_share_locator_cannot_authorize_a_public_document_test() {
  let #(_, storage) = mem_storage.new()
  let c = control.new(storage)
  let shares = store.shares(c)
  let candidate = Share(share.new_token(), "ws_1", "private.md", "usr_1", 0)
  assert share_locator.reserve_ordinary(c, candidate) == Ok(Nil)
  assert shares.get(candidate.token) == Error(share.NotFound)
  let published = Share(..candidate, token: share.new_token())
  assert shares.add(published) == Ok(published)
  assert shares.get(published.token) == Ok(published)
  assert shares.remove(published.workspace_id, published.token) == Ok(Nil)
  let assert Error(_) = store.locator(c, published.token)
  let assert Error(_) = shares.add(Share(..published, path: "replacement.md"))
  assert shares.get(published.token) == Error(share.NotFound)
}

pub fn synchronized_share_reservation_binds_the_actual_token_to_its_operation_test() {
  let #(_, storage) = mem_storage.new()
  let c = control.new(storage)
  let target = sync.Target("doc_1", 1)
  let nonce = share.new_token()
  let assert Ok(token) =
    share_locator.reserve_sync(
      c,
      "namespace",
      "ws_1",
      "usr_1",
      target,
      "op_1",
      nonce,
    )
  assert token != nonce
  assert share_locator.reserve_sync(
      c,
      "namespace",
      "ws_1",
      "usr_1",
      target,
      "op_1",
      nonce,
    )
    == Ok(token)
  let old =
    share_locator.sync_token(
      "namespace",
      "ws_1",
      "usr_1",
      target,
      "op_2",
      nonce,
    )
  let assert Ok(Nil) =
    share_locator.reserve_ordinary(c, Share(old, "ws_1", "old.md", "usr_1", 0))
  let assert Error(_) =
    share_locator.reserve_sync(
      c,
      "namespace",
      "ws_1",
      "usr_1",
      target,
      "op_2",
      nonce,
    )
}

pub fn a_synchronized_share_stays_with_its_object_when_the_path_is_reused_test() {
  let services = support.services()
  let ctx = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) = spaces.create_sync(ctx, "Shares", "new-shared-space")
  let root = services.storage
  let assert Ok(actor) = context.sync_actor(ctx)
  let current = fn() {
    let assert Ok(view) = state.current(root, ws.id, actor, model.Member)
    view
  }
  let submit = fn(key, view, operation) {
    let operations = [operation]
    engine.push(
      root,
      ws.id,
      actor,
      sync.Batch(
        sync.Idempotent(key),
        engine.digest(operations),
        state.cursor(view),
        0,
        operations,
      ),
    )
  }
  let first = current()
  let members = state.members_rev(first)
  let png = fx.decode(fx.png_37x21)
  let hash = stage.digest(png)
  let size = bit_array.byte_size(png)
  let upload = "0123456789abcdef0123456789abcdef"
  let visible = sync.Audience(members, 0)
  let assert Ok(scope) = stage.make(root, ws.id, actor.user_id)
  let authorize = fn(audience: stage.Audience) {
    state.check_audience(current(), audience.members_rev, audience.target)
  }
  let assert Ok(_) =
    stage.start(
      scope,
      upload,
      stage.Plan(stage.Asset, hash, size, stage.Audience(members, None)),
      size,
      authorize,
    )
  let reader = fn(_) { Ok(transport.Chunk(png, transport.no_body())) }
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader, authorize)
  let assert Ok(_) = stage.seal(scope, upload, authorize)
  let assert Ok(sync.Receipt(decision: sync.Accepted(_), ..)) =
    submit(
      "publish-original-asset",
      first,
      sync.Operation(
        "asset-publish-1",
        [],
        sync.PublishAsset(upload, hash, "png", None, visible),
      ),
    )
  let content = "# Original\n\n![Image](" <> asset.path_of(hash, "png") <> ")"
  let target = sync.Target("doc_original", 1)
  let parent = sync.Target("", 0)
  let assert Ok(sync.Receipt(decision: sync.Accepted(_), ..)) =
    submit(
      "create-original",
      current(),
      sync.Operation(
        "doc-create-1",
        [],
        sync.CreateDocument(
          target.id,
          parent,
          "paper.md",
          sync.Inline(<<content:utf8>>),
          visible,
        ),
      ),
    )
  let before_share = current()
  let assert Ok(original) = state.object(before_share, target.id)
  let nonce = share.new_token()
  let opening =
    sync.Operation(
      "share-original",
      [],
      sync.OpenShare(
        target,
        nonce,
        original.content_rev,
        sync.Audience(members, original.share_rev),
      ),
    )
  let assert Ok(sync.Receipt(
    decision: sync.Accepted([sync.Outcome(token: Some(token), ..)]),
    ..,
  )) = submit("open-link", before_share, opening)
  assert token != nonce
  let assert Ok(sync.Receipt(decision: sync.Rejected(_), ..)) =
    submit(
      "private-offline-edit",
      before_share,
      sync.Operation(
        "private-edit-1",
        [],
        sync.Write(
          target,
          original.content_rev,
          sync.Inline(<<"This private draft must never be shared">>),
          sync.Audience(members, original.share_rev),
        ),
      ),
    )
  let before_move = current()
  let assert Ok(original) = state.object(before_move, target.id)
  let assert Ok(sync.Receipt(decision: sync.Accepted(_), ..)) =
    submit(
      "move-original",
      before_move,
      sync.Operation(
        "doc-move-1",
        [],
        sync.Move(
          target,
          original.location_rev,
          parent,
          "moved.md",
          sync.Audience(members, original.share_rev),
        ),
      ),
    )
  let assert Ok(sync.Receipt(decision: sync.Accepted(_), ..)) =
    submit(
      "replace-path",
      current(),
      sync.Operation(
        "doc-create-2",
        [],
        sync.CreateDocument(
          "doc_replacement",
          parent,
          "paper.md",
          sync.Inline(<<"# Private replacement">>),
          sync.Audience(members, 0),
        ),
      ),
    )
  let resolve = fn(token) {
    store.resolve_public(ctx.store, token, fn(view) {
      let original_storage = context.workspace_storage(root, ws.id)
      Ok(
        service.workspace(
          ws.id,
          published.files(view, original_storage),
          fn(_) { Nil },
          fn(_) { Ok(Nil) },
        ),
      )
    })
  }
  let assert Ok(share.Resolved(doc: shared, ..)) = resolve(token)
  assert shared.path == "moved.md"
  assert shared.content == content
  let route = share.Asset(token, hash <> ".png")
  let reply = share.respond_resolved(resolve, site, route, None, None)
  assert reply.status == 200
  assert header(reply, "cache-control") == Ok("no-store")
  let assert asset.Stored(read:, size: pinned_size) = reply.body
  assert pinned_size == size
  let assert Ok(first_bytes) = bit_array.slice(png, 0, 8)
  assert read(0, 8) == Ok(first_bytes)

  let before_revoke = current()
  let assert Ok(original) = state.object(before_revoke, target.id)
  let assert Ok(sync.Receipt(decision: sync.Accepted(_), ..)) =
    submit(
      "revoke-link",
      before_revoke,
      sync.Operation(
        "share-revoke-1",
        [],
        sync.RevokeShare(token, target, original.share_rev),
      ),
    )
  let assert Ok(sync.Receipt(
    decision: sync.Accepted([sync.Outcome(token: Some(replayed), ..)]),
    ..,
  )) = submit("open-link", before_share, opening)
  assert replayed == token
  let assert Error(problem.Missing(_)) = resolve(token)
  assert read(8, size - 8) == Error(port.NotFound)
  assert share.respond_resolved(resolve, site, route, None, None).status == 404
}

pub fn missing_synchronized_tree_cannot_restore_an_ordinary_share_test() {
  let services = support.services()
  let ctx = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) = spaces.create(ctx, "Ordinary source")
  let storage = context.workspace_storage(services.storage, ws.id)
  let docs = service.workspace(ws.id, storage, fn(_) { Nil }, fn(_) { Ok(Nil) })
  let assert Ok(_) =
    service.write(
      docs,
      path: "paper.md",
      content: "Original ordinary bytes",
      base_rev: None,
      actor: "fixture",
    )
  let assert Ok(link) =
    share.create(store.shares(ctx.store), docs, ws.id, "paper.md", "fixture")
  let resolve = fn() {
    store.resolve_public(ctx.store, link.token, fn(_) {
      panic as "a missing tree cannot be opened"
    })
  }
  let assert Ok(share.Resolved(doc:, ..)) = resolve()
  assert doc.content == "Original ordinary bytes"

  let assert Ok(#(renamed, _)) = spaces.rename(ctx, ws.id, "Approved source")
  let location =
    workspace_record.Location(
      "0123456789abcdef0123456789abcdef",
      workspace_record.Head,
      Some("backup"),
    )
  let assert Error(problem.Conflict(_)) =
    workspace_record.activate(ctx.store, ws.id, Some(ws), location)
  let assert Ok(_) = resolve()

  // Simulate restoring the activation record without restoring its tree.
  let assert Ok(_) =
    workspace_record.activate(ctx.store, ws.id, Some(renamed), location)
  let assert Error(problem.Unavailable(_)) =
    access.resolve(ctx, ws.id, model.Member)
  let assert Error(problem.Unavailable(_)) = resolve()
  assert storage.read_all("paper.md") == Ok(<<"Original ordinary bytes">>)
}
