//// Read document bytes and prepare Markdown for synchronized publication.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/doc/markdown.{type Font, Patch}
import kozo/doc/path
import kozo/storage/port.{type Storage, type StorageError}

pub opaque type Workspace {
  Workspace(storage: Storage)
}

pub fn workspace(storage: Storage) -> Workspace {
  Workspace(storage)
}

/// A file as a directory listing shows it: nothing was read.
pub type Entry {
  Entry(path: String, size: Int, mtime_ms: Int)
}

/// An entry and what the start of the file says about it.
pub type Summary {
  Summary(
    path: String,
    size: Int,
    mtime_ms: Int,
    title: String,
    font: Option(Font),
    tags: List(String),
  )
}

pub type Doc {
  Doc(
    path: String,
    /// The whole file.
    content: String,
    /// sha256 of the file, lower-case hex.
    rev: String,
    size: Int,
    mtime_ms: Int,
    /// The frontmatter title, else the first level-1 heading, else the file
    /// name.
    title: String,
    font: Option(Font),
    tags: List(String),
    /// `#(sha256, ext)` of every asset the file mentions.
    assets: List(#(String, String)),
  )
}

pub type Edit {
  Edit(old_text: String, new_text: String)
}

pub type DocError {
  NotFound
  /// Edit number `index` (from 0): `old_text` is nowhere in the document.
  EditNoMatch(index: Int, old_text: String)
  /// `old_text` occurs `matches` times (counted up to 10): add context.
  EditAmbiguous(index: Int, old_text: String, matches: Int)
  /// An empty `old_text` matches everywhere.
  EditEmpty(index: Int)
  Invalid(message: String)
  /// The file is not UTF-8 text or is larger than `max_doc_bytes()`.
  NotText(path: String)
  Storage(StorageError)
}

/// A document larger than `max_doc_bytes()` is listed but not opened or
/// searched, and never written: 16 MiB unless the deployment says otherwise
/// (`KOZO_MAX_DOC_BYTES`; the Workers build sets less, so that no document
/// reaches the parser that its reactor cannot hold).
pub const default_max_doc_bytes = 16_777_216

/// The limit of this deployment (`set_max_doc_bytes`, once at start).
@external(erlang, "kozo_doc_ffi", "max_doc_bytes")
pub fn max_doc_bytes() -> Int

@external(erlang, "kozo_doc_ffi", "set_max_doc_bytes")
pub fn set_max_doc_bytes(bytes: Int) -> Nil

/// How much of a file a listing reads to learn its title, font and tags.
const summary_bytes = 4096

@external(erlang, "kozo_doc_ffi", "occurrences")
fn occurrences(hay: String, needle: String, max: Int) -> Int

@external(erlang, "kozo_doc_ffi", "replace_once")
fn replace_once(hay: String, old: String, new: String) -> Result(String, Nil)

@external(erlang, "kozo_doc_ffi", "utf8_prefix")
fn utf8_prefix(bytes: BitArray) -> String

pub fn rev_of(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}

fn io(outcome: Result(a, StorageError)) -> Result(a, DocError) {
  result.map_error(outcome, fn(e) {
    case e {
      port.NotFound -> NotFound
      other -> Storage(other)
    }
  })
}

fn checked(at: String) -> Result(String, DocError) {
  path.check(at) |> result.map_error(Invalid)
}

// --- reading -----------------------------------------------------------------

/// Inventory the old directory during workspace migration.
pub fn scan_all(
  ws: Workspace,
) -> Result(#(List(Folder), List(Entry)), DocError) {
  use #(folders, docs) <- result.map(walk(ws.storage, [""], [], []))
  #(
    list.sort(folders, fn(a, b) { string.compare(a.path, b.path) }),
    list.sort(docs, fn(a, b) { string.compare(a.path, b.path) }),
  )
}

/// A folder of documents, named by its path (`notes/daily`).
pub type Folder {
  Folder(path: String, name: String)
}

/// One page of a folder's listing: folders first, then documents, each by
/// path.
pub type Page {
  Page(
    folders: List(Folder),
    docs: List(Entry),
    /// Where the next page starts, while `has_more`.
    next_cursor: Option(String),
    has_more: Bool,
  )
}

/// The most a page holds.
pub const max_page = 500

pub fn check_limit(limit: Option(Int)) -> Result(Option(Int), DocError) {
  case limit {
    Some(n) if n < 1 || n > max_page ->
      Error(Invalid("`limit` must be 1 to " <> int.to_string(max_page)))
    _ -> Ok(limit)
  }
}

/// Exclude storage metadata and original assets from the legacy document tree.
fn hidden(dir: String, name: String) -> Bool {
  string.starts_with(name, ".") || { dir == "" && name == path.assets }
}

/// The folders and documents directly in `dir`: one listing.
fn children(
  storage: Storage,
  dir: String,
) -> Result(#(List(Folder), List(Entry)), DocError) {
  use entries <- result.try(case storage.list(dir) {
    Error(port.NotFound) -> Ok([])
    Error(e) -> Error(Storage(e))
    Ok(entries) -> Ok(entries)
  })
  list.try_fold(entries, #([], []), fn(acc, entry) {
    let full = path.child(dir, entry.path)
    let #(parent, name) = path.split(full)
    case parent == dir && name != "", hidden(dir, name), entry.is_dir {
      False, _, _ ->
        Error(Invalid("not a direct child of `" <> dir <> "`: " <> full))
      True, True, _ -> Ok(acc)
      True, False, True -> {
        use full <- result.map(
          path.check_folder(full) |> result.map_error(Invalid),
        )
        #([Folder(full, name), ..acc.0], acc.1)
      }
      True, False, False ->
        case path.is_doc(full) {
          True -> {
            use full <- result.map(checked(full))
            #(acc.0, [Entry(full, entry.size, entry.mtime_ms), ..acc.1])
          }
          False -> Ok(acc)
        }
    }
  })
}

/// Only direct children returned by Storage.list can enter the pending list.
/// The storage handles link resolution and errors.
fn walk(
  storage: Storage,
  pending: List(String),
  folders: List(Folder),
  docs: List(Entry),
) -> Result(#(List(Folder), List(Entry)), DocError) {
  case pending {
    [] -> Ok(#(folders, docs))
    [dir, ..rest] -> {
      use #(children, entries) <- result.try(children(storage, dir))
      let rest =
        list.fold(children, rest, fn(pending, folder) {
          [folder.path, ..pending]
        })
      walk(
        storage,
        rest,
        list.append(children, folders),
        list.append(entries, docs),
      )
    }
  }
}

/// An entry as a summary without reading it: known by its file name.
pub fn unread(entry: Entry) -> Summary {
  Summary(
    path: entry.path,
    size: entry.size,
    mtime_ms: entry.mtime_ms,
    title: path.stem(entry.path),
    font: None,
    tags: [],
  )
}

/// What the start of a file says.  A file that cannot be read, or is not
/// text, is known by its name.
pub fn summarize(ws: Workspace, entry: Entry) -> Summary {
  let plain = unread(entry)
  case
    ws.storage.read_range(entry.path, 0, int.min(entry.size, summary_bytes))
  {
    Error(_) -> plain
    Ok(head) -> {
      let doc = markdown.parse(utf8_prefix(head))
      Summary(
        ..plain,
        title: option.unwrap(markdown.name_of(doc), plain.title),
        font: option.then(doc.frontmatter, fn(f) { f.font }),
        tags: option.map(doc.frontmatter, fn(f) { f.tags }) |> option.unwrap([]),
      )
    }
  }
}

pub fn get(ws: Workspace, at: String) -> Result(Doc, DocError) {
  use at <- result.try(checked(at))
  read(ws, at)
}

fn read(ws: Workspace, at: String) -> Result(Doc, DocError) {
  use stat <- result.try(io(ws.storage.stat(at)))
  case stat.is_dir, stat.size > max_doc_bytes() {
    True, _ -> Error(NotFound)
    _, True -> Error(NotText(at))
    False, False -> {
      use bytes <- result.try(io(ws.storage.read_all(at)))
      doc_of(at, bytes, stat.mtime_ms)
    }
  }
}

fn doc_of(at: String, bytes: BitArray, mtime_ms: Int) -> Result(Doc, DocError) {
  use content <- result.map(
    bit_array.to_string(bytes) |> result.replace_error(NotText(at)),
  )
  let parsed = markdown.parse(content)
  Doc(
    path: at,
    content:,
    rev: rev_of(bytes),
    size: bit_array.byte_size(bytes),
    mtime_ms:,
    title: option.unwrap(markdown.name_of(parsed), path.stem(at)),
    font: option.then(parsed.frontmatter, fn(f) { f.font }),
    tags: option.map(parsed.frontmatter, fn(f) { f.tags }) |> option.unwrap([]),
    assets: markdown.asset_refs(content),
  )
}

// --- search ------------------------------------------------------------------

pub type Hit {
  Hit(
    path: String,
    title: String,
    title_match: Bool,
    /// Occurrences in the file, counted up to `max_offsets`.
    count: Int,
    /// UTF-8 byte offsets into the file.
    offsets: List(Int),
    /// Text around the first occurrence, on one line.
    snippet: String,
    /// Byte offset of the occurrence inside `snippet`, when there is one.
    snippet_offset: Option(Int),
  )
}

pub const max_offsets = 32

@external(erlang, "kozo_doc_ffi", "find_all")
fn find_all(hay: String, needle: String, max: Int) -> List(Int)

@external(erlang, "kozo_doc_ffi", "ascii_lower")
fn ascii_lower(text: String) -> String

@external(erlang, "kozo_doc_ffi", "utf8_slice")
fn utf8_slice(text: String, from: Int, length: Int) -> #(Int, String)

/// Where `query` occurs in `text` (the start of the file at `at`, titled
/// `title`), for a hit the index found: like `match`, but a document the
/// index matched by its words, not by the exact text, is still a hit (with
/// no occurrence and the start of the file as its snippet).
pub fn hit_of(at: String, title: String, text: String, query: String) -> Hit {
  let doc =
    Doc(
      path: at,
      content: text,
      rev: "",
      size: 0,
      mtime_ms: 0,
      title:,
      font: None,
      tags: [],
      assets: [],
    )
  case match(doc, query) {
    Ok(hit) -> hit
    Error(_) -> {
      let #(_, snippet) = utf8_slice(text, 0, 160)
      Hit(at, title, False, 0, [], one_line(snippet), None)
    }
  }
}

/// Where `query` occurs in one document.
pub fn match(doc: Doc, query: String) -> Result(Hit, Nil) {
  let needle = ascii_lower(query)
  let needle_size = bit_array.byte_size(<<needle:utf8>>)
  let offsets = find_all(ascii_lower(doc.content), needle, max_offsets)
  let title_match =
    needle != "" && string.contains(ascii_lower(doc.title), needle)
  case offsets, title_match {
    [], False -> Error(Nil)
    [], True -> {
      let #(_, snippet) = utf8_slice(doc.content, 0, 160)
      Ok(Hit(doc.path, doc.title, True, 0, [], one_line(snippet), None))
    }
    [first, ..], _ -> {
      let #(start, snippet) =
        utf8_slice(doc.content, first - 60, 120 + needle_size)
      // Line breaks become spaces one byte for one byte: the offset holds.
      Ok(Hit(
        doc.path,
        doc.title,
        title_match,
        list.length(offsets),
        offsets,
        one_line(snippet),
        Some(first - start),
      ))
    }
  }
}

fn one_line(text: String) -> String {
  text
  |> string.replace("\r", " ")
  |> string.replace("\n", " ")
  |> string.replace("\t", " ")
}

// --- writing -----------------------------------------------------------------

fn check_tags(tags: List(String)) -> Result(Nil, DocError) {
  let bad =
    list.find(tags, fn(tag) {
      string.trim(tag) == ""
      || list.any([",", "[", "]", "{", "}", "\"", "\n", "\r"], string.contains(
        tag,
        _,
      ))
    })
  case bad {
    Ok(tag) ->
      Error(Invalid(
        "a tag cannot be empty or contain , [ ] { } \" or a line break: " <> tag,
      ))
    Error(_) -> Ok(Nil)
  }
}

/// Prepare a new document without storage or publication effects.
pub fn created_content(
  title: String,
  body: String,
  font: Option(Font),
  tags: List(String),
) -> Result(String, DocError) {
  use _ <- result.try(check_tags(tags))
  let title = string.trim(title)
  let body = case body, title {
    "", "" -> ""
    "", _ -> "# " <> one_line(title) <> "\n"
    _, _ -> body
  }
  let patch =
    Patch(..markdown.no_patch, font:, tags: case tags {
      [] -> None
      _ -> Some(tags)
    })
  Ok(
    markdown.patch_frontmatter(markdown.parse(body), patch)
    |> markdown.serialize,
  )
}

fn is_hex8(s: String) -> Bool {
  let cps = string.to_utf_codepoints(s)
  list.length(cps) == 8
  && list.all(cps, fn(cp) {
    let n = string.utf_codepoint_to_int(cp)
    { n >= 48 && n <= 57 } || { n >= 97 && n <= 102 }
  })
}

/// If `stem` ends with `-<8 lowercase hex>` (after a non-empty prefix), return
/// that 8-character hex tag so subsequent auto-renames reuse it.
fn extract_hex8_suffix(stem: String) -> Option(String) {
  let len = string.length(stem)
  case len > 9 {
    False -> None
    True ->
      case string.slice(stem, len - 9, 9) {
        "-" <> hex ->
          case is_hex8(hex) {
            True -> Some(hex)
            False -> None
          }
        _ -> None
      }
  }
}

fn strip_hex8_suffix(stem: String) -> String {
  case extract_hex8_suffix(stem) {
    Some(_) -> string.slice(stem, 0, string.length(stem) - 9)
    None -> stem
  }
}

fn hex8(seed: String) -> String {
  rev_of(<<seed:utf8>>) |> string.slice(0, 8)
}

fn doc_tag(current_path: String, current_rev: String) -> String {
  case extract_hex8_suffix(path.stem(current_path)) {
    Some(tag) -> tag
    None -> hex8(current_path <> ":" <> current_rev)
  }
}

fn automatic_slug(current_path: String, content: String) -> Option(String) {
  case markdown.name_of(markdown.parse(content)) {
    Some(title) -> {
      let title = string.trim(title)
      let slug = path.slugify(title)
      case title != "" && strip_hex8_suffix(path.stem(current_path)) != slug {
        True -> Some(slug)
        False -> None
      }
    }
    None -> None
  }
}

/// The first automatic rename candidate, with the existing stable suffix.
pub fn automatic_name(
  current_path: String,
  current_rev: String,
  content: String,
) -> Option(String) {
  automatic_slug(current_path, content)
  |> option.map(fn(slug) {
    slug <> "-" <> doc_tag(current_path, current_rev) <> ".md"
  })
}

/// Pure: the text after every edit, or the first edit that cannot be placed.
pub fn apply_edits(
  content: String,
  edits: List(Edit),
) -> Result(String, DocError) {
  list.index_fold(edits, Ok(content), fn(acc, edit, i) {
    use text <- result.try(acc)
    case edit.old_text, occurrences(text, edit.old_text, 10) {
      "", _ -> Error(EditEmpty(i))
      _, 0 -> Error(EditNoMatch(i, edit.old_text))
      _, 1 ->
        replace_once(text, edit.old_text, edit.new_text)
        |> result.replace_error(EditNoMatch(i, edit.old_text))
      _, n -> Error(EditAmbiguous(i, edit.old_text, n))
    }
  })
}

/// Change frontmatter without altering untouched blocks.
pub fn patched_content(
  content: String,
  title: Option(String),
  font: Option(Font),
  tags: Option(List(String)),
) -> Result(String, DocError) {
  use _ <- result.map(check_tags(option.unwrap(tags, [])))
  markdown.parse(content)
  |> markdown.patch_frontmatter(Patch(title:, font:, tags:))
  |> markdown.serialize
}

pub type Trashed {
  Trashed(
    /// The file name in `.trash/` without `.md`: `<timestamp>-<slug>`.
    name: String,
    /// Where it was, when known.
    original_path: Option(String),
    size: Int,
    /// When it was deleted (the trash file's mtime).
    deleted_at_ms: Int,
  )
}

/// Beside a trashed file: the path it came from.
fn origin_path(name: String) -> String {
  path.trash <> "/" <> name <> ".path"
}

/// What is in `.trash/`, most recently deleted first.
pub fn trash_list(ws: Workspace) -> Result(List(Trashed), DocError) {
  case ws.storage.list(path.trash) {
    Error(port.NotFound) -> Ok([])
    Error(e) -> Error(Storage(e))
    Ok(entries) -> {
      use trashed <- result.map(
        entries
        |> list.filter_map(fn(entry) {
          let file = path.split(path.child(path.trash, entry.path)).1
          case !entry.is_dir && string.ends_with(file, ".md") {
            False -> Error(Nil)
            True -> Ok(#(string.drop_end(file, 3), entry))
          }
        })
        |> list.try_map(fn(listed) {
          let #(name, entry) = listed
          use was <- result.map(origin(ws, name))
          Trashed(name, was, entry.size, entry.mtime_ms)
        }),
      )
      list.sort(trashed, fn(a, b) { string.compare(b.name, a.name) })
    }
  }
}

/// Where a trashed file was; `None` when that was not kept.
fn origin(ws: Workspace, name: String) -> Result(Option(String), DocError) {
  case ws.storage.read_all(origin_path(name)) {
    Error(port.NotFound) -> Ok(None)
    Error(e) -> Error(Storage(e))
    Ok(bytes) ->
      bit_array.to_string(bytes)
      |> result.try(fn(found) { path.check(found) |> result.replace_error(Nil) })
      |> option.from_result
      |> Ok
  }
}
