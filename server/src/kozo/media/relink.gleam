//// Shared archive name resolution and lossless Markdown link rewriting.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/uri
import kozo/doc/markdown
import kozo/doc/path
import kozo/media/asset

@external(erlang, "kozo_media_ffi", "portable_name")
pub fn portable_name(name: String) -> String

pub fn is_markdown(name: String) -> Bool {
  let lower = string.lowercase(name)
  string.ends_with(lower, ".md") || string.ends_with(lower, ".markdown")
}

/// Hidden files and what macOS adds to an archive.
pub fn is_junk(name: String) -> Bool {
  string.split(name, "/")
  |> list.any(fn(s) { string.starts_with(s, ".") || s == "__MACOSX" })
}

/// The archive member a link in a document in `dir` points to: relative to the
/// document, else to the archive root.
fn find_linked(
  others: Dict(String, a),
  dir: String,
  src: String,
) -> Result(#(String, a), Nil) {
  candidates(dir, src)
  |> list.find_map(fn(name) {
    dict.get(others, name) |> result.map(fn(bytes) { #(name, bytes) })
  })
}

pub fn candidates(dir: String, src: String) -> List(String) {
  let external =
    string.contains(src, "://")
    || string.starts_with(src, "data:")
    || string.starts_with(src, "#")
    || string.starts_with(src, "//")
  case external {
    True -> []
    False -> {
      let #(src, _) = link_suffix(src)
      let decoded = uri.percent_decode(src) |> result.unwrap(src)
      [path.join(dir, decoded), decoded] |> list.filter_map(normalize)
    }
  }
}

/// Resolve `.` and `..`; a path that climbs out of the root is no path.
pub fn normalize(name: String) -> Result(String, Nil) {
  string.split(name, "/")
  |> list.try_fold([], fn(done, segment) {
    case segment, done {
      "", _ | ".", _ -> Ok(done)
      "..", [] -> Error(Nil)
      "..", [_, ..up] -> Ok(up)
      _, _ -> Ok([segment, ..done])
    }
  })
  |> result.map(fn(segments) { string.join(list.reverse(segments), "/") })
}

@external(erlang, "kozo_media_ffi", "next_media_link")
fn next_media_link(
  text: String,
  spans: Dict(Int, #(Int, Int)),
) -> Result(#(String, String), Nil)

type FenceMode {
  Media
}

@external(erlang, "kozo_inline_ffi", "code_spans")
fn code_spans(text: String, mode: FenceMode) -> Dict(Int, #(Int, Int))

@external(erlang, "kozo_inline_ffi", "link_delimiter")
fn link_delimiter(text: String) -> Result(#(String, String), Bool)

fn rewrite(
  source: String,
  place: fn(String) -> Result(String, Nil),
) -> #(String, List(String)) {
  case string.contains(source, "![") {
    // Nothing to rewrite: the source as it is (`serialize(parse(md)) == md`).
    False -> #(source, [])
    True -> relink_blocks(source, place)
  }
}

pub fn sources(source: String) -> List(String) {
  let #(_, placed) = rewrite(source, Ok)
  list.unique(placed)
}

/// Relink a verified document using the archive's already checked assets.
pub fn relink_verified(
  source: String,
  directory: String,
  attachments: Dict(String, String),
) -> String {
  let #(changed, _) =
    rewrite(source, fn(src) {
      let #(file, suffix) = link_suffix(src)
      case canonical_asset(file) {
        True -> Error(Nil)
        False ->
          find_linked(attachments, directory, src)
          |> result.map(fn(found) { found.1 <> suffix })
      }
    })
  changed
}

fn link_suffix(src: String) -> #(String, String) {
  let #(before_fragment, fragment) = case string.split_once(src, "#") {
    Ok(#(before, fragment)) -> #(before, "#" <> fragment)
    Error(_) -> #(src, "")
  }
  case string.split_once(before_fragment, "?") {
    Ok(#(before, query)) -> #(before, "?" <> query <> fragment)
    Error(_) -> #(before_fragment, fragment)
  }
}

fn canonical_asset(file: String) -> Bool {
  case string.split(file, "/") {
    ["assets", _, filename] ->
      case string.split_once(filename, ".") {
        Ok(#(hash, ext)) ->
          ext != "" && asset.is_hash(hash) && asset.path_of(hash, ext) == file
        Error(_) -> False
      }
    _ -> False
  }
}

/// Rewrite prose source slices and keep code and raw blocks byte for byte.
fn relink_blocks(
  source: String,
  place: fn(String) -> Result(String, Nil),
) -> #(String, List(String)) {
  let doc = markdown.parse(source)
  let head = option_raw(doc.frontmatter)
  let #(parts, placed) =
    list.fold(doc.blocks, #([], []), fn(acc, block) {
      let #(parts, placed) = acc
      case block.block {
        markdown.CodeBlock(..) | markdown.RawBlock -> #(
          [block.raw, ..parts],
          placed,
        )
        _ -> {
          let #(raw, placed) = relink_text(block.raw, place, placed)
          #([raw, ..parts], placed)
        }
      }
    })
  #(head <> string.concat(list.reverse(parts)), placed)
}

fn option_raw(front: option.Option(markdown.Frontmatter)) -> String {
  case front {
    option.Some(f) -> f.raw
    option.None -> ""
  }
}

fn relink_text(
  text: String,
  place: fn(String) -> Result(String, Nil),
  placed: List(String),
) -> #(String, List(String)) {
  let code = case string.contains(text, "`") {
    True -> code_spans(text, Media)
    False -> dict.new()
  }
  let #(parts, placed) = relink_links(text, place, code, placed, [])
  #(string.concat(list.reverse(parts)), placed)
}

fn relink_links(
  text: String,
  place: fn(String) -> Result(String, Nil),
  code: Dict(Int, #(Int, Int)),
  placed: List(String),
  parts: List(String),
) -> #(List(String), List(String)) {
  case next_media_link(text, code) {
    Error(_) -> #([text, ..parts], placed)
    Ok(#(before, rest)) ->
      case link_delimiter(rest) {
        Error(False) -> #([text, ..parts], placed)
        Error(True) ->
          relink_links(rest, place, code, placed, ["![", before, ..parts])
        Ok(#(alt, after)) ->
          case string.split_once(after, ")") {
            Error(_) -> #([text, ..parts], placed)
            Ok(#(dest, tail)) -> {
              let #(src, title) = case string.split_once(dest, " ") {
                Ok(#(src, title)) -> #(src, " " <> title)
                Error(_) -> #(dest, "")
              }
              let #(new, placed) = case place(src) {
                Ok(new) -> #(new, [new, ..placed])
                Error(_) -> #(src, placed)
              }
              relink_links(tail, place, code, placed, [
                ")",
                title,
                new,
                "](",
                alt,
                "![",
                before,
                ..parts
              ])
            }
          }
      }
  }
}
