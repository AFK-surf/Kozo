//// The closed 11-block Markdown model and its parser.  `spec/README.md` is
//// the contract; `spec/markdown-golden/` holds the cases.
////
//// Parsing is line-based and lossless: every line goes to exactly one block
//// and `serialize(parse(md)) == md`.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Block {
  Paragraph(text: String)
  Heading(level: Int, text: String)
  BulletItem(indent: Int, text: String)
  OrderedItem(indent: Int, number: Int, text: String)
  CheckItem(indent: Int, checked: Bool, text: String)
  Blockquote(text: String)
  CodeBlock(lang: String, text: String)
  Divider
  Image(alt: String, src: String)
  Video(alt: String, src: String)
  RawBlock
}

/// A block and the exact source it came from.
pub type Sourced {
  Sourced(block: Block, raw: String)
}

pub type Font {
  Sans
  Serif
  Mono
}

pub type Frontmatter {
  Frontmatter(
    id: Option(String),
    title: Option(String),
    font: Option(Font),
    tags: List(String),
    raw: String,
  )
}

pub type Document {
  Document(frontmatter: Option(Frontmatter), blocks: List(Sourced))
}

pub fn serialize(doc: Document) -> String {
  let head = case doc.frontmatter {
    Some(f) -> f.raw
    None -> ""
  }
  string.concat([head, ..list.map(doc.blocks, fn(b) { b.raw })])
}

pub fn parse(source: String) -> Document {
  let all = list.map(split_lines(source), fn(l) { Line(raw: l.0, text: l.1) })
  let #(frontmatter, body) = take_frontmatter(all)
  let #(leading, rest) = list.split_while(body, is_blank)
  let blocks = case rest, leading {
    [], [] -> []
    [], _ -> [Sourced(Paragraph(""), raw_of(leading))]
    _, _ ->
      case blocks(rest, [], []) {
        [first, ..others] -> [
          Sourced(..first, raw: raw_of(leading) <> first.raw),
          ..others
        ]
        [] -> []
      }
  }
  Document(frontmatter:, blocks:)
}

// --- lines -------------------------------------------------------------------

/// `text` is `raw` without its line ending.
type Line {
  Line(raw: String, text: String)
}

@external(erlang, "kozo_ffi", "lines")
fn lines(text: String) -> List(String)

// The parser looks at every line several times, so what it asks of a line
// costs bytes, not graphemes: `kozo_doc_ffi` answers exactly as the
// `gleam/string` functions named beside each would.

/// Every line as `#(raw, raw without its line ending)`.
@external(erlang, "kozo_doc_ffi", "lines")
fn split_lines(text: String) -> List(#(String, String))

/// `raw` without its `\n` or `\r\n`.
@external(erlang, "kozo_doc_ffi", "drop_newline")
fn drop_newline(raw: String) -> String

/// `string.trim`.
@external(erlang, "kozo_doc_ffi", "trim")
fn trim(text: String) -> String

/// `string.trim_start`.
@external(erlang, "kozo_doc_ffi", "trim_start")
fn trim_start(text: String) -> String

/// `string.trim(text) == ""`.
@external(erlang, "kozo_doc_ffi", "is_blank")
fn is_blank_text(text: String) -> Bool

/// Whether `text` is a thematic break, when its bytes tell.
@external(erlang, "kozo_doc_ffi", "is_rule")
fn is_rule(text: String) -> Result(Bool, Nil)

fn raw_of(lines: List(Line)) -> String {
  string.concat(list.map(lines, fn(l) { l.raw }))
}

fn text_of(lines: List(Line)) -> String {
  string.join(list.map(lines, fn(l) { l.text }), "\n")
}

fn is_blank(line: Line) -> Bool {
  is_blank_text(line.text)
}

/// The width of the leading whitespace (a tab counts as 4) and the rest.
fn unindent(text: String, width: Int) -> #(Int, String) {
  case text {
    " " <> rest -> unindent(rest, width + 1)
    "\t" <> rest -> unindent(rest, width + 4)
    _ -> #(width, text)
  }
}

// --- frontmatter -------------------------------------------------------------

fn take_frontmatter(all: List(Line)) -> #(Option(Frontmatter), List(Line)) {
  case all {
    [Line(text: "---", ..) as open, ..rest] ->
      case list.split_while(rest, fn(l) { l.text != "---" }) {
        #(fields, [close, ..body]) -> {
          let #(blank, body) = list.split_while(body, is_blank)
          let raw = raw_of(list.flatten([[open], fields, [close], blank]))
          #(Some(frontmatter(fields, raw)), body)
        }
        #(_, []) -> #(None, all)
      }
    _ -> #(None, all)
  }
}

fn frontmatter(fields: List(Line), raw: String) -> Frontmatter {
  let value = fn(key) {
    list.find_map(fields, fn(l) {
      case string.split_once(l.text, ":") {
        Ok(#(k, v)) if k == key -> Ok(string.trim(v))
        _ -> Error(Nil)
      }
    })
  }
  let scalar = fn(key) {
    value(key) |> result.map(unquote) |> option.from_result
  }
  Frontmatter(
    id: scalar("id"),
    title: scalar("title"),
    font: case scalar("font") {
      Some("sans") -> Some(Sans)
      Some("serif") -> Some(Serif)
      Some("mono") -> Some(Mono)
      _ -> None
    },
    tags: value("tags") |> result.map(flow_list) |> result.unwrap([]),
    raw:,
  )
}

fn unquote(value: String) -> String {
  let quoted =
    string.length(value) >= 2
    && string.starts_with(value, "\"")
    && string.ends_with(value, "\"")
  case quoted {
    True -> value |> string.drop_start(1) |> string.drop_end(1)
    False -> value
  }
}

fn flow_list(value: String) -> List(String) {
  case string.starts_with(value, "[") && string.ends_with(value, "]") {
    True ->
      value
      |> string.drop_start(1)
      |> string.drop_end(1)
      |> string.split(",")
      |> list.map(fn(tag) { unquote(string.trim(tag)) })
      |> list.filter(fn(tag) { tag != "" })
    False -> []
  }
}

// --- blocks ------------------------------------------------------------------

/// What the first line of a block says it is.
type Start {
  Single(Block)
  /// Until a closing fence at least as long.
  Fence(char: String, length: Int, lang: String)
  Quote
  Item(width: Int, content: Int, make: fn(Int, String) -> Block, text: String)
  /// Raw lines up to and including the one containing `until`.
  RawUntil(until: String)
  /// Raw lines up to the next blank line.
  RawRun
  Text
}

/// `columns` is the content column of each list item the next line could be
/// nested in, innermost first.  `input` never starts with a blank line.
fn blocks(
  input: List(Line),
  columns: List(Int),
  done: List(Sourced),
) -> List(Sourced) {
  case input {
    [] -> list.reverse(done)
    [first, ..rest] -> {
      let #(block, body, rest, columns) = case start(first, rest, columns) {
        Single(block) -> #(block, [first], rest, [])
        Fence(char, length, lang) -> {
          let #(code, rest) =
            list.split_while(rest, fn(l) { !closes(l, char, length) })
          let #(close, rest) = list.split(rest, 1)
          #(
            CodeBlock(lang, text_of(code)),
            list.flatten([[first], code, close]),
            rest,
            [],
          )
        }
        Quote -> {
          // The first line always: an indented `>` starts a quote too, and
          // taking nothing here would never end.
          let #(more, rest) =
            list.split_while(rest, fn(l) { string.starts_with(l.text, ">") })
          let quoted = [first, ..more]
          let text = string.join(list.map(quoted, unquoted), "\n")
          #(Blockquote(text), quoted, rest, [])
        }
        Item(width, content, make, text) -> {
          let parents = list.drop_while(columns, fn(c) { c > width })
          let #(more, rest) = list.split_while(rest, continues(_, True))
          let text =
            string.join(
              [text, ..list.map(more, fn(l) { trim_start(l.text) })],
              "\n",
            )
          #(make(list.length(parents), text), [first, ..more], rest, [
            content,
            ..parents
          ])
        }
        RawUntil(until) -> {
          let after_first = string.drop_start(trim(first.text), 2)
          case string.contains(after_first, until) {
            True -> #(RawBlock, [first], rest, [])
            False -> {
              let #(more, rest) =
                list.split_while(rest, fn(l) { !string.contains(l.text, until) })
              let #(close, rest) = list.split(rest, 1)
              #(RawBlock, list.flatten([[first], more, close]), rest, [])
            }
          }
        }
        RawRun -> {
          let #(run, rest) = list.split_while(input, fn(l) { !is_blank(l) })
          #(RawBlock, run, rest, [])
        }
        Text -> {
          let #(more, rest) = list.split_while(rest, continues(_, False))
          let body = [first, ..more]
          case rest {
            [under, ..rest] ->
              case is_setext(under.text) {
                True -> #(RawBlock, list.append(body, [under]), rest, [])
                False -> #(Paragraph(text_of(body)), body, [under, ..rest], [])
              }
            [] -> #(Paragraph(text_of(body)), body, [], [])
          }
        }
      }
      let #(blank, rest) = list.split_while(rest, is_blank)
      let raw = raw_of(body) <> raw_of(blank)
      blocks(rest, columns, [Sourced(block, raw), ..done])
    }
  }
}

fn start(line: Line, rest: List(Line), columns: List(Int)) -> Start {
  let #(width, text) = unindent(line.text, 0)
  // Four columns are indented code, unless they nest under a list item.
  let nested = case columns {
    [innermost, ..] -> width < innermost + 4
    [] -> False
  }
  case width < 4 || nested {
    False -> RawRun
    True ->
      fence(text)
      |> result.lazy_or(fn() { heading(text) })
      |> result.lazy_or(fn() { divider(text) })
      |> result.lazy_or(fn() { item(text, width) })
      |> result.lazy_or(fn() { media(text) })
      |> result.lazy_or(fn() { raw(text, rest) })
      |> result.unwrap(case text {
        ">" <> _ -> Quote
        _ -> Text
      })
  }
}

/// Whether a line carries on the paragraph or list item before it.
fn continues(line: Line, in_item: Bool) -> Bool {
  let #(width, text) = unindent(line.text, 0)
  case is_blank(line) || is_setext(line.text) {
    True -> False
    False ->
      case start(Line(line.raw, text), [], []) {
        // Outside a list only an item numbered 1 interrupts (CommonMark 5.3),
        // as prose often wraps onto a number.
        Item(make:, ..) ->
          case make(0, "") {
            OrderedItem(number:, ..) -> number != 1 && !in_item
            _ -> False
          }
        Text | Single(Image(..)) | Single(Video(..)) -> True
        // Indented code cannot interrupt.
        _ -> width >= 4
      }
  }
}

fn run_length(text: String, char: String, count: Int) -> #(Int, String) {
  case string.starts_with(text, char) {
    True -> run_length(string.drop_start(text, 1), char, count + 1)
    False -> #(count, text)
  }
}

fn fence(text: String) -> Result(Start, Nil) {
  list.find_map(["`", "~"], fn(char) {
    let #(length, info) = run_length(text, char, 0)
    case length >= 3 && !{ char == "`" && string.contains(info, "`") } {
      True -> {
        let lang =
          trim(info)
          |> string.split(" ")
          |> list.first
          |> result.unwrap("")
        Ok(Fence(char, length, lang))
      }
      False -> Error(Nil)
    }
  })
}

fn closes(line: Line, char: String, length: Int) -> Bool {
  let #(width, text) = unindent(line.text, 0)
  let #(count, rest) = run_length(text, char, 0)
  width < 4 && count >= length && is_blank_text(rest)
}

fn heading(text: String) -> Result(Start, Nil) {
  let #(level, rest) = run_length(text, "#", 0)
  let spaced = rest == "" || string.starts_with(rest, " ")
  case level >= 1 && level <= 6 && spaced {
    True -> Ok(Single(Heading(level, drop_closing_hashes(trim(rest)))))
    False -> Error(Nil)
  }
}

fn drop_closing_hashes(text: String) -> String {
  let #(count, before) = run_length(string.reverse(text), "#", 0)
  case count > 0 && { before == "" || string.starts_with(before, " ") } {
    True -> string.trim(string.reverse(before))
    False -> text
  }
}

fn divider(text: String) -> Result(Start, Nil) {
  let is_rule = case is_rule(text) {
    Ok(answer) -> answer
    Error(_) -> is_rule_by_graphemes(text)
  }
  case is_rule {
    True -> Ok(Single(Divider))
    False -> Error(Nil)
  }
}

fn is_rule_by_graphemes(text: String) -> Bool {
  let marks = string.replace(text, " ", "") |> string.replace("\t", "")
  list.any(["-", "*", "_"], fn(char) {
    let #(count, rest) = run_length(marks, char, 0)
    count >= 3 && rest == ""
  })
}

fn is_setext(text: String) -> Bool {
  let marks = trim(text)
  list.any(["=", "-"], fn(char) {
    let #(count, rest) = run_length(marks, char, 0)
    count >= 1 && rest == ""
  })
}

fn item(text: String, width: Int) -> Result(Start, Nil) {
  case text {
    "- " <> rest | "* " <> rest | "+ " <> rest -> {
      let content = width + 2
      Ok(case rest {
        "[ ] " <> text ->
          Item(width, content, fn(i, t) { CheckItem(i, False, t) }, text)
        "[x] " <> text | "[X] " <> text ->
          Item(width, content, fn(i, t) { CheckItem(i, True, t) }, text)
        _ -> Item(width, content, BulletItem, trim(rest))
      })
    }
    _ -> ordered_item(text, width)
  }
}

fn ordered_item(text: String, width: Int) -> Result(Start, Nil) {
  use #(marker, rest) <- result.try(string.split_once(text, " "))
  use digits <- result.try(
    case string.ends_with(marker, ".") || string.ends_with(marker, ")") {
      True -> Ok(string.drop_end(marker, 1))
      False -> Error(Nil)
    },
  )
  let plain =
    digits != ""
    && string.length(digits) <= 9
    && list.all(string.to_graphemes(digits), string.contains("0123456789", _))
  use number <- result.try(case plain {
    True -> int.parse(digits)
    False -> Error(Nil)
  })
  let content = width + string.length(marker) + 1
  Ok(Item(width, content, fn(i, t) { OrderedItem(i, number, t) }, trim(rest)))
}

/// `![alt](src)` and nothing else on the line.
fn media(text: String) -> Result(Start, Nil) {
  let text = trim(text)
  case text {
    "![" <> rest -> {
      use #(alt, rest) <- result.try(string.split_once(rest, "]("))
      use #(src, after) <- result.try(string.split_once(rest, ")"))
      case after == "" && !string.contains(src, " ") {
        True -> Ok(Single(media_block(alt, src)))
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

const video_extensions = [".mp4", ".m4v", ".mov", ".webm"]

fn media_block(alt: String, src: String) -> Block {
  let path = string.lowercase(src)
  case list.any(video_extensions, string.ends_with(path, _)) {
    True -> Video(alt, src)
    False -> Image(alt, src)
  }
}

fn raw(text: String, rest: List(Line)) -> Result(Start, Nil) {
  let definition = string.starts_with(text, "[") && string.contains(text, "]: ")
  case text {
    "$$" <> _ -> Ok(RawUntil("$$"))
    "<!--" <> _ -> Ok(RawUntil("-->"))
    "<" <> tag ->
      case is_tag(tag) {
        True -> Ok(RawRun)
        False -> Error(Nil)
      }
    _ ->
      case definition || is_table(text, rest) {
        True -> Ok(RawRun)
        False -> Error(Nil)
      }
  }
}

/// After `<`: a tag, not an autolink such as `<https://example.com>`.
fn is_tag(text: String) -> Bool {
  let name = case text {
    "/" <> name -> name
    _ -> text
  }
  let letters = "abcdefghijklmnopqrstuvwxyz0123456789-"
  let after =
    string.lowercase(name)
    |> string.to_graphemes
    |> list.split_while(string.contains(letters, _))
  case after {
    #([], _) -> False
    #(_, []) -> True
    #(_, [next, ..]) -> list.contains([" ", ">", "/"], next)
  }
}

fn is_table(text: String, rest: List(Line)) -> Bool {
  case rest {
    [delimiter, ..] -> {
      // The delimiter row is read only for a line that could head a table.
      string.contains(text, "|")
      && {
        let marks = string.to_graphemes(trim(delimiter.text))
        list.contains(marks, "|")
        && list.contains(marks, "-")
        && list.all(marks, string.contains("|-: \t", _))
      }
    }
    [] -> False
  }
}

fn unquoted(line: Line) -> String {
  case line.text {
    "> " <> rest | ">" <> rest -> rest
    other -> other
  }
}

// --- editing -----------------------------------------------------------------
//
// A document is its source: `frontmatter.raw` and each block's `raw`.  Every
// edit below changes the source of the one thing it names and parses the
// result again, so no other byte moves and the tree always matches the file.

/// The canonical Markdown of a block, with `\n` between its lines and none at
/// the end.  A `RawBlock` has no fields to write and gives `""`.
///
/// A list item at depth `indent` is written 4 columns per level, which nests
/// under a bullet as well as under an ordered item.
pub fn block_source(block: Block) -> String {
  case block {
    Paragraph(text) -> text
    Heading(level, "") -> string.repeat("#", level)
    Heading(level, text) -> string.repeat("#", level) <> " " <> text
    BulletItem(indent, text) -> item_source(indent, "- ", text)
    OrderedItem(indent, number, text) ->
      item_source(indent, int.to_string(number) <> ". ", text)
    CheckItem(indent, False, text) -> item_source(indent, "- [ ] ", text)
    CheckItem(indent, True, text) -> item_source(indent, "- [x] ", text)
    Blockquote(text) ->
      string.split(text, "\n")
      |> list.map(fn(line) {
        case line {
          "" -> ">"
          _ -> "> " <> line
        }
      })
      |> string.join("\n")
    CodeBlock(lang, text) -> {
      let char = case string.contains(lang, "`") {
        True -> "~"
        False -> "`"
      }
      let fence = string.repeat(char, int.max(3, longest_run(text, char) + 1))
      case text {
        "" -> fence <> lang <> "\n" <> fence
        _ -> fence <> lang <> "\n" <> text <> "\n" <> fence
      }
    }
    Divider -> "---"
    Image(alt, src) | Video(alt, src) -> "![" <> alt <> "](" <> src <> ")"
    RawBlock -> ""
  }
}

fn item_source(indent: Int, marker: String, text: String) -> String {
  let pad = string.repeat(" ", 4 * indent)
  let hang = pad <> string.repeat(" ", string.length(marker))
  case string.split(text, "\n") {
    [] -> pad <> marker
    [first, ..more] ->
      [pad <> marker <> first, ..list.map(more, fn(line) { hang <> line })]
      |> string.join("\n")
  }
}

fn longest_run(text: String, char: String) -> Int {
  string.to_graphemes(text)
  |> list.fold(#(0, 0), fn(acc, g) {
    case g == char {
      True -> #(int.max(acc.0, acc.1 + 1), acc.1 + 1)
      False -> #(acc.0, 0)
    }
  })
  |> fn(acc) { acc.0 }
}

/// `"\r\n"` when the source uses it anywhere, else `"\n"`.
pub fn newline_of(source: String) -> String {
  case string.contains(source, "\r\n") {
    True -> "\r\n"
    False -> "\n"
  }
}

fn rebuild(doc: Document, blocks: List(String)) -> Document {
  let head = case doc.frontmatter {
    Some(f) -> f.raw
    None -> ""
  }
  parse(head <> string.concat(blocks))
}

/// Put `block` where block number `at` (from 0) is.  The blank lines around
/// the old block and its line ending style stay.  Out of range, or a
/// `RawBlock`, changes nothing.
pub fn replace_block(doc: Document, at: Int, block: Block) -> Document {
  let nl = newline_of(serialize(doc))
  let raws =
    list.index_map(doc.blocks, fn(old, i) {
      case i == at && block != RawBlock {
        False -> old.raw
        True -> {
          let old_lines = lines(old.raw)
          let blank = fn(raw) { string.trim(raw) == "" }
          let #(lead, rest) = list.split_while(old_lines, blank)
          let trailing =
            list.reverse(rest)
            |> list.take_while(blank)
            |> list.reverse
          let body = list.take(rest, list.length(rest) - list.length(trailing))
          let ended = case list.last(body) {
            Ok(last) -> string.ends_with(last, "\n")
            Error(_) -> trailing != [] || lead != []
          }
          string.concat(lead)
          <> string.replace(block_source(block), "\n", nl)
          <> case ended {
            True -> nl
            False -> ""
          }
          <> string.concat(trailing)
        }
      }
    })
  rebuild(doc, raws)
}

/// Insert `block` before block number `at` (the block count appends), set off
/// by a blank line from its neighbours unless both are list items.
pub fn insert_block(doc: Document, at: Int, block: Block) -> Document {
  let nl = newline_of(serialize(doc))
  let at = int.clamp(at, 0, list.length(doc.blocks))
  let #(before, after) = list.split(doc.blocks, at)
  let is_item = fn(b: Block) {
    case b {
      BulletItem(..) | OrderedItem(..) | CheckItem(..) -> True
      _ -> False
    }
  }
  let before_raws = case list.reverse(before) {
    [] -> []
    [prev, ..earlier] -> {
      let raw = case string.ends_with(prev.raw, "\n") {
        True -> prev.raw
        False -> prev.raw <> nl
      }
      let tight = is_item(prev.block) && is_item(block)
      let raw = case tight || string.ends_with(raw, nl <> nl) {
        True -> raw
        False -> raw <> nl
      }
      list.reverse([raw, ..list.map(earlier, fn(b) { b.raw })])
    }
  }
  let gap = case after {
    [next, ..] ->
      case is_item(next.block) && is_item(block) {
        True -> ""
        False -> nl
      }
    [] -> ""
  }
  let new = string.replace(block_source(block), "\n", nl) <> nl <> gap
  rebuild(
    doc,
    list.flatten([before_raws, [new], list.map(after, fn(b) { b.raw })]),
  )
}

/// Remove block number `at` and the blank lines that belong to it.
pub fn delete_block(doc: Document, at: Int) -> Document {
  let raws =
    list.index_map(doc.blocks, fn(b, i) { #(i, b.raw) })
    |> list.filter(fn(pair) { pair.0 != at })
    |> list.map(fn(pair) { pair.1 })
  rebuild(doc, raws)
}

// --- frontmatter -------------------------------------------------------------

/// The fields to set; `None` leaves a field as it is.
pub type Patch {
  Patch(title: Option(String), font: Option(Font), tags: Option(List(String)))
}

pub const no_patch = Patch(None, None, None)

pub fn font_name(font: Font) -> String {
  case font {
    Sans -> "sans"
    Serif -> "serif"
    Mono -> "mono"
  }
}

pub fn font_from_name(name: String) -> Result(Font, Nil) {
  case name {
    "sans" -> Ok(Sans)
    "serif" -> Ok(Serif)
    "mono" -> Ok(Mono)
    _ -> Error(Nil)
  }
}

/// Set frontmatter fields, creating the frontmatter when there is none.  Every
/// line that is not one of the fields being set (unknown keys, comments, their
/// order and spacing) stays byte for byte.
pub fn patch_frontmatter(doc: Document, patch: Patch) -> Document {
  let source = serialize(doc)
  let nl = newline_of(source)
  let fields =
    [
      #("title", option.map(patch.title, scalar)),
      #("font", option.map(patch.font, font_name)),
      #(
        "tags",
        option.map(patch.tags, fn(tags) {
          "[" <> string.join(list.map(tags, flow_scalar), ", ") <> "]"
        }),
      ),
    ]
    |> list.filter_map(fn(field) {
      case field.1 {
        Some(value) -> Ok(#(field.0, value))
        None -> Error(Nil)
      }
    })
  case fields, doc.frontmatter {
    [], _ -> doc
    _, None -> {
      let gap = case source {
        "" -> ""
        _ -> nl
      }
      let head =
        "---"
        <> nl
        <> string.concat(list.map(fields, fn(f) { f.0 <> ": " <> f.1 <> nl }))
        <> "---"
        <> nl
        <> gap
      parse(head <> source)
    }
    _, Some(f) -> {
      let assert [open, ..rest] = lines(f.raw)
      let #(inside, tail) =
        list.split_while(rest, fn(raw) { drop_newline(raw) != "---" })
      let inside =
        list.fold(fields, inside, fn(inside, field) {
          set_field(inside, field.0, field.1, nl)
        })
      let body = string.drop_start(source, string.length(f.raw))
      parse(string.concat(list.flatten([[open], inside, tail])) <> body)
    }
  }
}

fn set_field(
  inside: List(String),
  key: String,
  value: String,
  nl: String,
) -> List(String) {
  let is_key = fn(raw: String) {
    case string.split_once(drop_newline(raw), ":") {
      Ok(#(k, _)) -> k == key
      Error(_) -> False
    }
  }
  case list.split_while(inside, fn(raw) { !is_key(raw) }) {
    #(_, []) -> list.append(inside, [key <> ": " <> value <> nl])
    #(before, [old, ..after]) -> {
      let ending = string.drop_start(old, string.length(drop_newline(old)))
      // A block value (`tags:` followed by `  - a` lines) goes with its key.
      let after =
        list.drop_while(after, fn(raw) {
          string.starts_with(raw, " ")
          || string.starts_with(raw, "\t")
          || string.starts_with(raw, "- ")
        })
      list.flatten([before, [key <> ": " <> value <> ending], after])
    }
  }
}

/// A YAML plain scalar when that is safe, else double-quoted.  The parser
/// above only removes the outer quotes, so nothing inside is escaped.
fn scalar(value: String) -> String {
  let value =
    value
    |> string.replace("\r", " ")
    |> string.replace("\n", " ")
    |> string.trim
  let first = string.slice(value, 0, 1)
  let risky =
    value == ""
    || string.contains("[]{}\"'#&*!|>%@`-?:,", first)
    || string.contains(value, ": ")
    || string.contains(value, " #")
    || string.ends_with(value, ":")
    || list.contains(["true", "false", "null", "yes", "no", "~"], {
      string.lowercase(value)
    })
    // Anything YAML could take for a number, date or time.
    || list.all(string.to_graphemes(value), string.contains(
      "0123456789.+-_:eExXoO",
      _,
    ))
  case risky {
    True -> "\"" <> value <> "\""
    False -> value
  }
}

/// A tag inside `[a, b]`.  The characters that would end it are dropped.
fn flow_scalar(tag: String) -> String {
  let tag =
    list.fold([",", "[", "]", "{", "}", "\""], tag, fn(tag, char) {
      string.replace(tag, char, "")
    })
  scalar(tag)
}

// --- what a document says about itself ---------------------------------------

/// The frontmatter title, else the first level-1 heading.
pub fn title_of(doc: Document) -> Option(String) {
  let from_frontmatter = case doc.frontmatter {
    Some(Frontmatter(title: Some(title), ..)) if title != "" -> Some(title)
    _ -> None
  }
  option.lazy_or(from_frontmatter, fn() { first_heading(doc, fn(l) { l == 1 }) })
}

/// What a document is called where documents are listed: its title
/// (`title_of`), else its first heading of any level, else its first line of
/// words; `None` only when it says nothing (then its file names it).
pub fn name_of(doc: Document) -> Option(String) {
  title_of(doc)
  |> option.lazy_or(fn() { first_heading(doc, fn(_) { True }) })
  |> option.lazy_or(fn() {
    list.find_map(doc.blocks, fn(b) {
      case b.block {
        Paragraph(text) ->
          case first_line_words(text) {
            "" -> Error(Nil)
            words -> Ok(words)
          }
        _ -> Error(Nil)
      }
    })
    |> option.from_result
  })
}

fn first_heading(doc: Document, want: fn(Int) -> Bool) -> Option(String) {
  list.find_map(doc.blocks, fn(b) {
    case b.block {
      Heading(level, text) ->
        case want(level), text {
          True, t if t != "" -> Ok(t)
          _, _ -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// The longest a title taken from a document's first words is.
const title_words_max = 60

/// A paragraph's first line as a reader sees it: inline marks taken out, a
/// link its words, cut at `title_words_max` graphemes.
fn first_line_words(text: String) -> String {
  let text = trim(text)
  let line = case string.split_once(text, "\n") {
    Ok(#(first, _)) -> first
    Error(_) -> text
  }
  let words = plain_words(line, [], 0, 128) |> trim
  case string.length(words) > title_words_max {
    True -> string.trim_end(string.slice(words, 0, title_words_max)) <> "…"
    False -> words
  }
}

/// `rest` without its marks, read a grapheme at a time.  It stops early once
/// what it has kept, trimmed, is well past `title_words_max` graphemes: only
/// the last grapheme kept could still join what follows, so the first
/// `title_words_max` and the cut are already what the whole line gives.
/// (Checked at doubling counts, so a long line costs linear time.)
fn plain_words(
  rest: String,
  out: List(String),
  kept: Int,
  check: Int,
) -> String {
  case kept >= check {
    True -> {
      let so_far = list.reverse(out) |> string.concat
      case string.length(trim(so_far)) > title_words_max + 2 {
        True -> so_far
        False -> plain_words(rest, out, kept, check * 2)
      }
    }
    False ->
      case string.pop_grapheme(rest) {
        Error(_) -> list.reverse(out) |> string.concat
        // A link or image: its words, not where it goes.
        Ok(#("!", tail)) ->
          case string.pop_grapheme(tail) {
            Ok(#("[", _)) -> plain_words(tail, out, kept, check)
            _ -> plain_words(tail, ["!", ..out], kept + 1, check)
          }
        Ok(#("]", tail)) ->
          case string.pop_grapheme(tail) {
            Ok(#("(", target)) ->
              plain_words(skip_target(target), out, kept, check)
            _ -> plain_words(tail, out, kept, check)
          }
        Ok(#(c, tail))
          if c == "*" || c == "_" || c == "~" || c == "`" || c == "["
        -> plain_words(tail, out, kept, check)
        Ok(#(c, tail)) -> plain_words(tail, [c, ..out], kept + 1, check)
      }
  }
}

fn skip_target(rest: String) -> String {
  case string.pop_grapheme(rest) {
    Error(_) -> ""
    Ok(#(")", tail)) -> tail
    Ok(#(_, tail)) -> skip_target(tail)
  }
}

/// Every `assets/<h0..2>/<sha256>.<ext>` the source mentions, as
/// `#(sha256, ext)`, each hash once in order of first mention.  A public share
/// serves exactly these.
@external(erlang, "kozo_doc_ffi", "asset_refs")
pub fn asset_refs(source: String) -> List(#(String, String))
