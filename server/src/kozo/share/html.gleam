//// A shared document as one static HTML page (DESIGN.md D12): the closed
//// block set and the inline marks, typeset for reading.  No script, and no
//// byte of the document reaches the page unescaped: Markdown is rendered
//// from the block tree, raw HTML in it is shown as text.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/doc/markdown.{type Block, type Document, type Font}

pub type Page {
  Page(
    title: String,
    font: Font,
    /// Where this share's assets are served: `/s/<token>/assets/`.
    asset_base: String,
    /// `/s/<token>.md`.
    markdown_href: String,
    /// The site's origin (`https://kozo.example`), for absolute link previews.
    origin: String,
    /// The page's own path, `/s/<token>`.
    href: String,
    /// A stylesheet of self-hosted `@font-face` rules, when the site has one.
    fonts_href: String,
    /// Pixel size of an asset by hash, to reserve its place before it loads.
    size_of: fn(String) -> Option(#(Int, Int)),
  )
}

/// Escape text for HTML content and for a double- or single-quoted attribute.
pub fn escape(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
  |> string.replace("\"", "&quot;")
  |> string.replace("'", "&#39;")
}

// --- inline ------------------------------------------------------------------

type Mode {
  /// HTML, with assets under this base.
  Html(asset_base: String)
  /// Just the words: for a description.
  Text
}

type Inline {
  Inline(
    mode: Mode,
    depth: Int,
    code: Dict(Int, #(Int, Int)),
    autolinks: Dict(Int, Int),
    marks: Dict(String, Int),
  )
}

@external(erlang, "kozo_inline_ffi", "code_spans")
fn code_spans(text: String, mode: FenceMode) -> Dict(Int, #(Int, Int))

type FenceMode {
  HtmlFence
}

@external(erlang, "kozo_inline_ffi", "autolink_ends")
fn autolink_ends(text: String) -> Dict(Int, Int)

/// Inline Markdown as HTML.
pub fn inline(text: String, asset_base: String) -> String {
  render(text, Html(asset_base), 0)
}

/// Inline Markdown as the words a reader would see.
pub fn plain(text: String) -> String {
  render(text, Text, 0)
}

fn render(text: String, mode: Mode, depth: Int) -> String {
  case depth >= 16 {
    True -> out(text, mode)
    False -> {
      let code = case string.contains(text, "`") {
        True -> code_spans(text, HtmlFence)
        False -> dict.new()
      }
      let autolinks = case string.contains(text, "<") {
        True -> autolink_ends(text)
        False -> dict.new()
      }
      walk(text, "", Inline(mode, depth, code, autolinks, dict.new()), [])
      |> list.reverse
      |> string.concat
    }
  }
}

fn out(text: String, mode: Mode) -> String {
  case mode {
    Html(_) -> escape(text)
    Text -> text
  }
}

fn wrap(tag: String, inner: String, mode: Mode) -> String {
  case mode {
    Html(_) -> "<" <> tag <> ">" <> inner <> "</" <> tag <> ">"
    Text -> inner
  }
}

const punctuation = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"

fn is_word(grapheme: String) -> Bool {
  case string.to_utf_codepoints(grapheme) {
    [cp, ..] -> {
      let n = string.utf_codepoint_to_int(cp)
      { n >= 48 && n <= 57 }
      || { n >= 65 && n <= 90 }
      || { n >= 97 && n <= 122 }
      || n > 127
    }
    [] -> False
  }
}

fn first(text: String) -> String {
  string.first(text) |> result.unwrap("")
}

/// `prev` is the grapheme before `rest`, `""` at the start.
fn walk(
  rest: String,
  prev: String,
  inline: Inline,
  acc: List(String),
) -> List(String) {
  let mode = inline.mode
  case rest {
    "" -> acc
    "\\" <> after ->
      case string.pop_grapheme(after) {
        Ok(#("\n", tail)) -> walk(tail, "\n", inline, [line_break(mode), ..acc])
        Ok(#(c, tail)) ->
          case string.contains(punctuation, c) {
            True -> walk(tail, c, inline, [out(c, mode), ..acc])
            False -> walk(after, "\\", inline, ["\\", ..acc])
          }
        Error(_) -> ["\\", ..acc]
      }
    "`" <> _ ->
      case code_span(rest, inline.code) {
        Ok(#(code, tail)) ->
          walk(tail, "`", inline, [wrap("code", out(code, mode), mode), ..acc])
        Error(_) -> literal(rest, inline, acc)
      }
    "![" <> after ->
      case link_parts(after) {
        Ok(#(alt, dest, tail)) ->
          walk(tail, ")", inline, [
            media(render(alt, Text, inline.depth + 1), dest, mode),
            ..acc
          ])
        Error(_) -> walk(after, "[", inline, ["![", ..acc])
      }
    "[" <> after ->
      case link_parts(after) {
        Ok(#(label, dest, tail)) -> {
          let inner = render(label, mode, inline.depth + 1)
          let html = case mode, safe_href(dest) {
            Html(_), Ok(href) -> link(href, inner)
            _, _ -> inner
          }
          walk(tail, ")", inline, [html, ..acc])
        }
        Error(_) -> literal(rest, inline, acc)
      }
    "<" <> after ->
      case dict.get(inline.autolinks, string.code_unit_size(after)) {
        Ok(length) -> {
          let #(url, tail) = around(after, 0, length, 1)
          let html = case mode {
            Html(_) -> link(url, escape(url))
            Text -> url
          }
          walk(tail, ">", inline, [html, ..acc])
        }
        Error(_) -> literal(rest, inline, acc)
      }
    "**" <> after -> span(after, "**", "strong", False, prev, inline, acc)
    "__" <> after -> span(after, "__", "strong", True, prev, inline, acc)
    "~~" <> after -> span(after, "~~", "del", False, prev, inline, acc)
    "*" <> after -> span(after, "*", "em", False, prev, inline, acc)
    "_" <> after -> span(after, "_", "em", True, prev, inline, acc)
    "  \n" <> after -> walk(after, "\n", inline, [line_break(mode), ..acc])
    _ -> literal(rest, inline, acc)
  }
}

fn link(href: String, inner: String) -> String {
  "<a href=\""
  <> escape(href)
  <> "\" rel=\"noopener noreferrer nofollow\">"
  <> inner
  <> "</a>"
}

@external(erlang, "kozo_inline_ffi", "around")
fn around(text: String, skip: Int, take: Int, close: Int) -> #(String, String)

fn line_break(mode: Mode) -> String {
  case mode {
    Html(_) -> "<br>\n"
    Text -> "\n"
  }
}

@external(erlang, "kozo_inline_ffi", "plain_prefix")
fn plain_prefix(text: String) -> Int

/// Emit the whole literal run. Consume at least one grapheme when a
/// Markdown action failed, then stop before the next possible action.
fn literal(rest: String, inline: Inline, acc: List(String)) -> List(String) {
  case string.pop_grapheme(rest) {
    Ok(#(c, tail)) -> {
      let size = plain_prefix(tail)
      let #(text, tail) = around(rest, 0, string.code_unit_size(c) + size, 0)
      let prev = case tail {
        "_" <> _ -> string.last(text) |> result.unwrap("")
        _ -> ""
      }
      walk(tail, prev, inline, [out(text, inline.mode), ..acc])
    }
    Error(_) -> acc
  }
}

@external(erlang, "kozo_inline_ffi", "mark_offset")
fn mark_offset(text: String, mark: String) -> Result(Int, Nil)

fn span(
  after: String,
  mark: String,
  tag: String,
  word_bound: Bool,
  prev: String,
  inline: Inline,
  acc: List(String),
) -> List(String) {
  let mode = inline.mode
  let size = string.code_unit_size(after)
  // Suffix sizes are positions independent of where the current walk
  // started. Zero records that no closer exists anywhere to the right.
  let #(close, inline) = case dict.get(inline.marks, mark) {
    Ok(close) if close == 0 || close <= size -> #(close, inline)
    _ -> {
      let close = case mark_offset(after, mark) {
        Ok(offset) -> size - offset
        Error(_) -> 0
      }
      #(close, Inline(..inline, marks: dict.insert(inline.marks, mark, close)))
    }
  }
  case close {
    0 -> walk(after, mark, inline, [mark, ..acc])
    _ -> {
      let #(inner, tail) =
        around(after, 0, size - close, string.code_unit_size(mark))
      let ok =
        inner != ""
        && string.trim(inner) == inner
        && !string.contains(inner, "\n\n")
        && { !word_bound || { !is_word(prev) && !is_word(first(tail)) } }
      case ok {
        True ->
          walk(tail, mark, inline, [
            wrap(tag, render(inner, mode, inline.depth + 1), mode),
            ..acc
          ])
        False -> walk(after, mark, inline, [mark, ..acc])
      }
    }
  }
}

fn code_span(
  rest: String,
  spans: Dict(Int, #(Int, Int)),
) -> Result(#(String, String), Nil) {
  use #(ticks, length) <- result.map(dict.get(
    spans,
    string.code_unit_size(rest),
  ))
  let #(code, tail) = around(rest, ticks, length, ticks)
  let padded =
    string.starts_with(code, " ")
    && string.ends_with(code, " ")
    && string.trim(code) != ""
  #(
    case padded {
      True -> code |> string.drop_start(1) |> string.drop_end(1)
      False -> code
    },
    tail,
  )
}

/// After `[`: the label up to its `]`, then `(destination "title")`.
fn link_parts(after: String) -> Result(#(String, String, String), Nil) {
  use #(label, rest) <- result.try(closing(after, after, "[", "]", 0))
  case rest {
    "(" <> rest -> {
      use #(inside, tail) <- result.map(closing(rest, rest, "(", ")", 0))
      let dest = case string.split_once(string.trim(inside), " ") {
        Ok(#(dest, _title)) -> dest
        Error(_) -> string.trim(inside)
      }
      let dest = case
        string.starts_with(dest, "<") && string.ends_with(dest, ">")
      {
        True -> dest |> string.drop_start(1) |> string.drop_end(1)
        False -> dest
      }
      #(label, dest, tail)
    }
    _ -> Error(Nil)
  }
}

/// The text up to the `close` that matches, and what follows it.
fn closing(
  source: String,
  text: String,
  open: String,
  close: String,
  depth: Int,
) -> Result(#(String, String), Nil) {
  use _ <- result.try(case depth >= 16 {
    True -> Error(Nil)
    False -> Ok(Nil)
  })
  let #(_, text) = around(text, delimiter_prefix(text, open, close), 0, 0)
  use #(c, rest) <- result.try(string.pop_grapheme(text))
  case c == close, c == open, c {
    True, _, _ if depth == 0 ->
      Ok(around(
        source,
        0,
        string.code_unit_size(source) - string.code_unit_size(text),
        1,
      ))
    True, _, _ -> closing(source, rest, open, close, depth - 1)
    _, True, _ -> closing(source, rest, open, close, depth + 1)
    _, _, "\\" ->
      case string.pop_grapheme(rest) {
        Ok(#(_, rest)) -> closing(source, rest, open, close, depth)
        Error(_) -> Error(Nil)
      }
    _, _, _ -> closing(source, rest, open, close, depth)
  }
}

@external(erlang, "kozo_inline_ffi", "delimiter_prefix")
fn delimiter_prefix(text: String, open: String, close: String) -> Int

/// A destination a reader may be sent to: http(s), mailto, or a fragment.
/// Everything else (`javascript:`, `data:`, relative paths into nowhere) is
/// not a link.
pub fn safe_href(dest: String) -> Result(String, Nil) {
  let lower = string.lowercase(dest)
  let clean =
    dest != ""
    && list.all(string.to_utf_codepoints(dest), fn(cp) {
      let n = string.utf_codepoint_to_int(cp)
      n > 32 && n != 127
    })
  let allowed =
    string.starts_with(lower, "https://")
    || string.starts_with(lower, "http://")
    || string.starts_with(lower, "mailto:")
    || string.starts_with(lower, "#")
  case clean && allowed {
    True -> Ok(dest)
    False -> Error(Nil)
  }
}

/// Where an image or video destination is loaded from: a content-addressed
/// asset of this share, or an http(s) URL.
fn media_src(
  dest: String,
  asset_base: String,
) -> Result(#(String, String), Nil) {
  case markdown.asset_refs(dest) {
    [#(hash, ext)] ->
      case
        dest
        == "assets/" <> string.slice(hash, 0, 2) <> "/" <> hash <> "." <> ext
      {
        True -> Ok(#(asset_base <> hash, hash))
        False -> Error(Nil)
      }
    _ -> {
      let lower = string.lowercase(dest)
      case
        safe_href(dest),
        string.starts_with(lower, "http://")
        || string.starts_with(lower, "https://")
      {
        Ok(href), True -> Ok(#(href, ""))
        _, _ -> Error(Nil)
      }
    }
  }
}

/// An inline image or video; what cannot be loaded shows its alt text.
fn media(alt: String, dest: String, mode: Mode) -> String {
  case mode {
    Text -> alt
    Html(asset_base) ->
      case media_src(dest, asset_base), markdown.is_playable_media(dest) {
        Ok(#(src, _)), True -> video_tag(src, alt)
        Ok(#(src, _)), False ->
          "<img src=\""
          <> escape(src)
          <> "\" alt=\""
          <> escape(alt)
          <> "\" loading=\"lazy\" decoding=\"async\">"
        Error(_), _ -> escape(alt)
      }
  }
}

fn video_tag(src: String, label: String) -> String {
  let aria = case label {
    "" -> ""
    _ -> " aria-label=\"" <> escape(label) <> "\""
  }
  "<video controls preload=\"metadata\" playsinline src=\""
  <> escape(src)
  <> "\""
  <> aria
  <> "></video>"
}

// --- blocks ------------------------------------------------------------------

fn is_item(block: Block) -> Bool {
  case block {
    markdown.BulletItem(..)
    | markdown.OrderedItem(..)
    | markdown.CheckItem(..) -> True
    _ -> False
  }
}

fn indent_of(block: Block) -> Int {
  case block {
    markdown.BulletItem(indent:, ..)
    | markdown.OrderedItem(indent:, ..)
    | markdown.CheckItem(indent:, ..) -> indent
    _ -> 0
  }
}

fn is_ordered(block: Block) -> Bool {
  case block {
    markdown.OrderedItem(..) -> True
    _ -> False
  }
}

/// The document body as HTML.
pub fn body(doc: Document, page: Page) -> String {
  blocks(list.map(doc.blocks, fn(b) { #(b.block, b.raw) }), page, "")
}

fn blocks(rest: List(#(Block, String)), page: Page, acc: String) -> String {
  case rest {
    [] -> acc
    [#(block, _), ..] ->
      case is_item(block) {
        True -> {
          let #(items, rest) = list.split_while(rest, fn(b) { is_item(b.0) })
          let html = lists(list.map(items, fn(b) { b.0 }), page, "")
          blocks(rest, page, acc <> html)
        }
        False -> {
          let assert [#(block, raw), ..rest] = rest
          blocks(rest, page, acc <> block_html(block, raw, page))
        }
      }
  }
}

/// A run of list items as one or more lists.
fn lists(items: List(Block), page: Page, acc: String) -> String {
  case items {
    [] -> acc
    [first, ..] -> {
      let #(html, rest) = one_list(items, indent_of(first), page)
      lists(rest, page, acc <> html)
    }
  }
}

/// The list that starts with the first item, at `depth`: its items, each
/// with the deeper items after it nested inside.  Ends where the depth
/// falls below or the kind (ordered or not) changes.
fn one_list(
  items: List(Block),
  depth: Int,
  page: Page,
) -> #(String, List(Block)) {
  let assert [first, ..] = items
  let ordered = is_ordered(first)
  let open = case first {
    markdown.OrderedItem(number:, ..) if number != 1 ->
      "<ol start=\"" <> int.to_string(number) <> "\">\n"
    markdown.OrderedItem(..) -> "<ol>\n"
    _ -> "<ul>\n"
  }
  let close = case ordered {
    True -> "</ol>\n"
    False -> "</ul>\n"
  }
  let #(inner, rest) = list_items(items, depth, ordered, page, "")
  #(open <> inner <> close, rest)
}

fn list_items(
  items: List(Block),
  depth: Int,
  ordered: Bool,
  page: Page,
  acc: String,
) -> #(String, List(Block)) {
  case items {
    [item, ..rest] ->
      case indent_of(item) >= depth && is_ordered(item) == ordered {
        False -> #(acc, items)
        True -> {
          let #(nested, rest) = nested_lists(rest, depth, page, "")
          let text = case item {
            markdown.BulletItem(text:, ..) | markdown.OrderedItem(text:, ..) ->
              "<li>" <> inline(text, page.asset_base)
            markdown.CheckItem(checked:, text:, ..) ->
              "<li class=\"task\"><input type=\"checkbox\" disabled"
              <> case checked {
                True -> " checked"
                False -> ""
              }
              <> "> "
              <> inline(text, page.asset_base)
            _ -> "<li>"
          }
          list_items(
            rest,
            depth,
            ordered,
            page,
            acc <> text <> nested <> "</li>\n",
          )
        }
      }
    [] -> #(acc, items)
  }
}

/// The lists made of the items deeper than `depth` that follow an item.
fn nested_lists(
  items: List(Block),
  depth: Int,
  page: Page,
  acc: String,
) -> #(String, List(Block)) {
  case items {
    [next, ..] ->
      case indent_of(next) > depth {
        True -> {
          let #(html, rest) = one_list(items, indent_of(next), page)
          nested_lists(rest, depth, page, acc <> "\n" <> html)
        }
        False -> #(acc, items)
      }
    [] -> #(acc, items)
  }
}

fn block_html(block: Block, raw: String, page: Page) -> String {
  case block {
    markdown.Paragraph("") -> ""
    markdown.Paragraph(text) ->
      "<p>" <> inline(text, page.asset_base) <> "</p>\n"
    markdown.Heading(level, text) -> {
      let tag = "h" <> int.to_string(int.clamp(level, 1, 6))
      "<" <> tag <> ">" <> inline(text, page.asset_base) <> "</" <> tag <> ">\n"
    }
    markdown.Blockquote(text) ->
      "<blockquote>\n"
      <> string.split(text, "\n\n")
      |> list.filter(fn(p) { string.trim(p) != "" })
      |> list.map(fn(p) { "<p>" <> inline(p, page.asset_base) <> "</p>\n" })
      |> string.concat
      <> "</blockquote>\n"
    markdown.CodeBlock(lang, text) -> {
      let class = case lang {
        "" -> ""
        _ -> " class=\"language-" <> escape(lang) <> "\""
      }
      "<pre><code" <> class <> ">" <> escape(text) <> "\n</code></pre>\n"
    }
    markdown.Divider -> "<hr>\n"
    markdown.Image(alt, src) ->
      case media_src(src, page.asset_base) {
        Ok(#(href, hash)) -> {
          let size = case page.size_of(hash) {
            Some(#(w, h)) if hash != "" ->
              " width=\""
              <> int.to_string(w)
              <> "\" height=\""
              <> int.to_string(h)
              <> "\""
            _ -> ""
          }
          let caption = case alt {
            "" -> ""
            _ -> "<figcaption>" <> escape(plain(alt)) <> "</figcaption>"
          }
          "<figure><img src=\""
          <> escape(href)
          <> "\" alt=\""
          <> escape(plain(alt))
          <> "\""
          <> size
          <> " loading=\"lazy\" decoding=\"async\">"
          <> caption
          <> "</figure>\n"
        }
        Error(_) -> "<p>" <> escape(plain(alt)) <> "</p>\n"
      }
    markdown.Video(alt, src) ->
      case media_src(src, page.asset_base) {
        Ok(#(href, _)) -> {
          let caption = case alt {
            "" -> ""
            _ -> "<figcaption>" <> escape(plain(alt)) <> "</figcaption>"
          }
          "<figure>" <> video_tag(href, plain(alt)) <> caption <> "</figure>\n"
        }
        Error(_) -> "<p>" <> escape(plain(alt)) <> "</p>\n"
      }
    // Tables, math, HTML: shown as written, never interpreted.
    markdown.RawBlock ->
      "<pre class=\"raw\">" <> escape(string.trim_end(raw)) <> "</pre>\n"
    // Items are rendered by `lists`.
    markdown.BulletItem(..)
    | markdown.OrderedItem(..)
    | markdown.CheckItem(..) -> ""
  }
}

// --- the page ----------------------------------------------------------------

/// The first words of the document, for link previews.
pub fn description(doc: Document, limit: Int) -> String {
  let words =
    list.filter_map(doc.blocks, fn(b) {
      case b.block {
        markdown.Paragraph(text) | markdown.Blockquote(text) if text != "" ->
          Ok(plain(text))
        markdown.BulletItem(text:, ..)
        | markdown.OrderedItem(text:, ..)
        | markdown.CheckItem(text:, ..) -> Ok(plain(text))
        _ -> Error(Nil)
      }
    })
    |> list.take(8)
    |> string.join(" ")
    |> string.replace("\n", " ")
    |> string.trim
  case string.length(words) > limit {
    True -> string.trim_end(string.slice(words, 0, limit - 1)) <> "…"
    False -> words
  }
}

/// `mbface<N>` is the face of the self-hosted fonts (`fonts_href`, the web
/// build's `kozo-fonts.css`: Latin and CJK slices of the same preset); the
/// installed families follow for a page without them.
fn font_stack(font: Font) -> String {
  case font {
    markdown.Sans ->
      "mbface1,\"Inter\",\"PingFang SC\",\"Noto Sans SC\",\"Hiragino Sans GB\",\"Microsoft YaHei\",system-ui,-apple-system,\"Segoe UI\",sans-serif"
    markdown.Serif ->
      "mbface8,\"Source Serif 4\",\"Noto Serif SC\",\"Source Han Serif SC\",\"Songti SC\",\"STSong\",Georgia,\"Times New Roman\",serif"
    markdown.Mono ->
      "mbface3,\"JetBrains Mono\",\"Noto Sans SC\",\"PingFang SC\",ui-monospace,\"SF Mono\",Menlo,Consolas,monospace"
  }
}

/// Warm paper and muted ink, a 680px measure, 1.8 line height for mixed
/// Chinese and Latin text; dark follows the reader's system.
const css =
  "
:root{color-scheme:light dark;--paper:#faf8f3;--ink:#2a2622;--soft:#5d564d;--muted:#8d867b;--rule:#e6e1d6;--wash:#f1ede4;--accent:#2f5d8a}
@media (prefers-color-scheme:dark){:root{--paper:#1a1917;--ink:#e4dfd5;--soft:#b9b2a6;--muted:#857e73;--rule:#33302b;--wash:#24221f;--accent:#9dbbe0}}
*,*::before,*::after{box-sizing:border-box}
html{-webkit-text-size-adjust:100%;text-size-adjust:100%}
body{margin:0;background:var(--paper);color:var(--ink);font-family:var(--font);font-size:18px;line-height:1.8;text-rendering:optimizeLegibility;-webkit-font-smoothing:antialiased;font-kerning:normal;font-variant-ligatures:common-ligatures;overflow-wrap:break-word;line-break:strict;text-autospace:normal}
main{max-width:680px;margin:0 auto;padding:clamp(56px,12vh,128px) 24px 72px}
main>:first-child{margin-top:0}
h1,h2,h3,h4,h5,h6{line-height:1.3;font-weight:650;margin:2.2em 0 .7em;text-wrap:balance}
h1{font-size:2em;letter-spacing:-.015em;margin-bottom:1em}
h2{font-size:1.45em;letter-spacing:-.01em}
h3{font-size:1.2em}
h4,h5,h6{font-size:1em}
h5,h6{color:var(--soft)}
p,ul,ol,blockquote,pre,figure{margin:0 0 1.25em}
p{text-wrap:pretty}
a{color:var(--accent);text-decoration:underline;text-decoration-thickness:1px;text-underline-offset:.22em;text-decoration-color:color-mix(in srgb,var(--accent) 45%,transparent)}
a:hover{text-decoration-color:currentColor}
strong{font-weight:650}
ul,ol{padding-left:1.5em}
li{margin:.25em 0}
li>ul,li>ol{margin:.25em 0 0}
li.task{list-style:none;margin-left:-1.5em}
li.task input{margin:0 .5em 0 0;accent-color:var(--accent);vertical-align:-.05em}
blockquote{padding-left:1.1em;border-left:2px solid var(--rule);color:var(--soft)}
blockquote>:last-child{margin-bottom:0}
code,pre{font-family:mbface3,\"JetBrains Mono\",ui-monospace,\"SF Mono\",Menlo,Consolas,monospace;font-size:.86em}
code{background:var(--wash);border-radius:4px;padding:.12em .36em}
pre{background:var(--wash);border-radius:10px;padding:1em 1.15em;line-height:1.6;overflow-x:auto;tab-size:2}
pre code{background:none;padding:0;font-size:1em}
pre.raw{white-space:pre-wrap;color:var(--soft)}
hr{border:0;height:1px;background:var(--rule);margin:2.6em auto;width:38%}
figure{margin-left:0;margin-right:0;text-align:center}
img,video{max-width:100%;height:auto;border-radius:8px}
figure img,figure video{display:block;margin:0 auto}
video{width:100%;background:#000}
figcaption{margin-top:.7em;font-size:.84em;line-height:1.5;color:var(--muted)}
footer{max-width:680px;margin:0 auto;padding:0 24px 40px;text-align:right;font-size:12px;letter-spacing:.02em}
footer a{color:var(--muted);text-decoration:none;opacity:.7}
footer a:hover{opacity:1;text-decoration:underline}
::selection{background:color-mix(in srgb,var(--accent) 22%,transparent)}
@media (max-width:520px){body{font-size:17px}main{padding-left:20px;padding-right:20px}}
@media print{body{background:#fff;color:#000}footer{display:none}}
"

/// The whole page.
pub fn page(doc: Document, page: Page) -> String {
  let title = escape(page.title)
  let summary = escape(description(doc, 160))
  let url = escape(page.origin <> page.href)
  // The first image of the document that is an asset of this share.
  let image =
    list.find_map(doc.blocks, fn(b) {
      case b.block {
        markdown.Image(_, src) ->
          case media_src(src, page.asset_base) {
            Ok(#(href, hash)) if hash != "" -> Ok(page.origin <> href)
            _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  let image_meta = case image {
    Ok(src) ->
      "<meta property=\"og:image\" content=\""
      <> escape(src)
      <> "\">\n<meta name=\"twitter:card\" content=\"summary_large_image\">\n"
    Error(_) -> "<meta name=\"twitter:card\" content=\"summary\">\n"
  }
  let fonts =
    "<link rel=\"stylesheet\" href=\"" <> escape(page.fonts_href) <> "\">\n"
  // A document that does not open with its own title gets it as a heading;
  // one named by its own words (`name_of`: a heading, its first line) shows
  // them already.
  let heading = case doc.blocks, markdown.title_of(doc), markdown.name_of(doc) {
    [markdown.Sourced(block: markdown.Heading(1, _), ..), ..], _, _ -> ""
    _, None, Some(_) -> ""
    _, _, _ -> "<h1>" <> title <> "</h1>\n"
  }
  "<!doctype html>\n<html lang=\"und\">\n<head>\n<meta charset=\"utf-8\">\n"
  <> "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\n"
  <> "<meta name=\"referrer\" content=\"no-referrer\">\n"
  <> "<meta name=\"robots\" content=\"noindex\">\n"
  <> "<title>"
  <> title
  <> "</title>\n<link rel=\"icon\" type=\"image/svg+xml\" href=\"/favicon.svg\">\n<meta name=\"description\" content=\""
  <> summary
  <> "\">\n<meta property=\"og:type\" content=\"article\">\n<meta property=\"og:title\" content=\""
  <> title
  <> "\">\n<meta property=\"og:description\" content=\""
  <> summary
  <> "\">\n<meta property=\"og:url\" content=\""
  <> url
  <> "\">\n"
  <> image_meta
  <> "<link rel=\"alternate\" type=\"text/markdown\" href=\""
  <> escape(page.markdown_href)
  <> "\">\n"
  <> fonts
  <> "<style>:root{--font:"
  <> font_stack(page.font)
  <> "}"
  <> css
  <> "</style>\n</head>\n<body>\n<main>\n"
  <> heading
  <> body(doc, page)
  <> "</main>\n<footer><a href=\""
  <> escape(page.markdown_href)
  <> "\">Raw Markdown</a></footer>\n</body>\n</html>\n"
}
