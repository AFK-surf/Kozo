//// The shared corpus in `spec/markdown-golden/` against the Gleam parser.

import gleam/dict
import gleam/dynamic/decode.{type Decoder}
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/set
import gleam/string
import kozo/doc/markdown.{
  type Block, type Document, type Font, type Frontmatter, type Sourced, Document,
  Frontmatter, Sourced,
}
import simplifile

const corpus = "../spec/markdown-golden"

fn cases() -> List(#(String, String, Document)) {
  let assert Ok(files) = simplifile.read_directory(corpus)
  let #(sources, trees) =
    list.sort(files, string.compare)
    |> list.partition(string.ends_with(_, ".md"))
  let names = list.map(sources, string.drop_end(_, 3))
  assert list.map(names, fn(n) { n <> ".blocks.json" }) == trees
  list.map(names, fn(name) {
    let assert Ok(source) = simplifile.read(corpus <> "/" <> name <> ".md")
    let assert Ok(tree) =
      simplifile.read(corpus <> "/" <> name <> ".blocks.json")
    let assert Ok(expected) = json.parse(tree, document()) as name
    #(name, source, expected)
  })
}

pub fn corpus_covers_the_closed_block_set_test() {
  let cases = cases()
  assert list.length(cases) >= 10
  let kinds =
    list.flat_map(cases, fn(c) { { c.2 }.blocks })
    |> list.map(fn(b) { kind(b.block) })
    |> set.from_list
  assert set.size(kinds) == 11
}

pub fn expected_trees_are_lossless_test() {
  use #(name, source, expected) <- list.each(cases())
  assert markdown.serialize(expected) == source as name
}

pub fn parser_matches_the_corpus_test() {
  use #(name, source, expected) <- list.each(cases())
  assert markdown.parse(source) == expected as name
}

/// No prefix of any case, however it cuts a construct short, loses a byte.
pub fn parse_is_lossless_on_every_prefix_test() {
  use #(name, source, _) <- list.each(cases())
  use prefix <- list.each(prefixes(string.to_graphemes(source), "", []))
  assert markdown.serialize(markdown.parse(prefix)) == prefix as name
}

fn prefixes(rest: List(String), prefix: String, done: List(String)) {
  case rest {
    [] -> done
    [g, ..rest] -> prefixes(rest, prefix <> g, [prefix <> g, ..done])
  }
}

/// Exhaustive, so a twelfth block type does not compile unnoticed.
fn kind(block: Block) -> String {
  case block {
    markdown.Paragraph(..) -> "paragraph"
    markdown.Heading(..) -> "heading"
    markdown.BulletItem(..) -> "bullet_item"
    markdown.OrderedItem(..) -> "ordered_item"
    markdown.CheckItem(..) -> "check_item"
    markdown.Blockquote(..) -> "blockquote"
    markdown.CodeBlock(..) -> "code_block"
    markdown.Divider -> "divider"
    markdown.Image(..) -> "image"
    markdown.Video(..) -> "video"
    markdown.RawBlock -> "raw_block"
  }
}

// --- strict schema decoding ----------------------------------------------------

/// Fails on a missing key and on any key that the schema does not name.
fn exact(keys: List(String), zero: a, then: fn() -> Decoder(a)) -> Decoder(a) {
  use found <- decode.then(decode.dict(decode.string, decode.dynamic))
  case set.from_list(keys) == set.from_list(dict.keys(found)) {
    True -> then()
    False -> decode.failure(zero, "exactly " <> string.join(keys, ", "))
  }
}

fn document() -> Decoder(Document) {
  use <- exact(["frontmatter", "blocks"], Document(None, []))
  use frontmatter <- decode.field("frontmatter", decode.optional(frontmatter()))
  use blocks <- decode.field("blocks", decode.list(sourced()))
  decode.success(Document(frontmatter:, blocks:))
}

fn frontmatter() -> Decoder(Frontmatter) {
  use <- exact(
    ["id", "title", "font", "tags", "raw"],
    Frontmatter(None, None, None, [], ""),
  )
  use id <- decode.field("id", decode.optional(decode.string))
  use title <- decode.field("title", decode.optional(decode.string))
  use font <- decode.field("font", decode.optional(font()))
  use tags <- decode.field("tags", decode.list(decode.string))
  use raw <- decode.field("raw", decode.string)
  decode.success(Frontmatter(id:, title:, font:, tags:, raw:))
}

fn font() -> Decoder(Font) {
  use name <- decode.then(decode.string)
  case name {
    "sans" -> decode.success(markdown.Sans)
    "serif" -> decode.success(markdown.Serif)
    "mono" -> decode.success(markdown.Mono)
    _ -> decode.failure(markdown.Sans, "sans, serif or mono")
  }
}

fn sourced() -> Decoder(Sourced) {
  use kind <- decode.field("type", decode.string)
  use raw <- decode.field("raw", decode.string)
  let fields = fn(names, decoder) {
    let keys = ["type", "raw", ..names]
    exact(keys, markdown.Divider, fn() { decoder })
    |> decode.map(Sourced(_, raw))
  }
  let text = decode.at(["text"], decode.string)
  case kind {
    "paragraph" -> fields(["text"], decode.map(text, markdown.Paragraph))
    "heading" ->
      fields(["level", "text"], {
        use level <- decode.field("level", decode.int)
        use text <- decode.then(text)
        case level >= 1 && level <= 6 {
          True -> decode.success(markdown.Heading(level, text))
          False -> decode.failure(markdown.Divider, "level 1 to 6")
        }
      })
    "bullet_item" ->
      fields(["indent", "text"], {
        use indent <- decode.field("indent", decode.int)
        use text <- decode.map(text)
        markdown.BulletItem(indent, text)
      })
    "ordered_item" ->
      fields(["indent", "number", "text"], {
        use indent <- decode.field("indent", decode.int)
        use number <- decode.field("number", decode.int)
        use text <- decode.map(text)
        markdown.OrderedItem(indent, number, text)
      })
    "check_item" ->
      fields(["indent", "checked", "text"], {
        use indent <- decode.field("indent", decode.int)
        use checked <- decode.field("checked", decode.bool)
        use text <- decode.map(text)
        markdown.CheckItem(indent, checked, text)
      })
    "blockquote" -> fields(["text"], decode.map(text, markdown.Blockquote))
    "code_block" ->
      fields(["lang", "text"], {
        use lang <- decode.field("lang", decode.string)
        use text <- decode.map(text)
        markdown.CodeBlock(lang, text)
      })
    "divider" -> fields([], decode.success(markdown.Divider))
    "image" | "video" ->
      fields(["alt", "src"], {
        use alt <- decode.field("alt", decode.string)
        use src <- decode.map(decode.at(["src"], decode.string))
        case kind {
          "video" -> markdown.Video(alt, src)
          _ -> markdown.Image(alt, src)
        }
      })
    "raw_block" -> fields([], decode.success(markdown.RawBlock))
    _ -> decode.failure(Sourced(markdown.Divider, ""), "one of the 11 types")
  }
}
