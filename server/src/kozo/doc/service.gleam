//// Documents of one workspace (DESIGN.md D4, D5, D6, D13).
////
//// A document is a `.md` file and its identity is its path.  Nothing is kept
//// between calls: every function goes to storage, so a file put there by
//// `rsync` or an editor is a document like any other, with or without
//// frontmatter.  `rev` is the sha256 of the file's bytes.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import kozo/doc/markdown.{type Font, Patch}
import kozo/doc/path
import kozo/events/event.{type Event}
import kozo/storage/port.{type Storage, type StorageError}

pub type Workspace {
  Workspace(
    /// Names the workspace's write lock: its id.
    key: String,
    storage: Storage,
    /// Receives every event; must not block.
    notify: fn(Event) -> Nil,
    /// Called with every `#(from, to)` once moved documents (one, or all of
    /// a folder's at once) are at `to` and before any goes from `from`, so
    /// that whatever points at a path (public shares) can follow them.  With
    /// its error the move fails, and `from` stays.
    moved: fn(List(#(String, String))) -> Result(Nil, String),
    now_ms: fn() -> Int,
    /// Told of every change to the documents and folders, after the storage
    /// took it (`kozo/index`); `no_index` when there is no index.
    index: Indexer,
  )
}

/// What keeps a derived index (`kozo/index`, Redis) in step with the
/// storage.  The storage is the only source of truth: every hook runs after
/// the storage took the change, must not block, and cannot fail the change.
pub type Indexer {
  Indexer(
    /// False for `no_index`: nothing extra is read for it.
    enabled: Bool,
    /// This document was written (or moved or restored here).
    put: fn(Doc) -> Nil,
    /// These documents are gone.
    drop: fn(List(String)) -> Nil,
    /// These folders exist (with their parents).
    folders: fn(List(String)) -> Nil,
    /// These folders are gone.
    drop_folders: fn(List(String)) -> Nil,
  )
}

pub const no_index =
  Indexer(
    enabled: False,
    put: ignore,
    drop: ignore,
    folders: ignore,
    drop_folders: ignore,
  )

fn ignore(_: a) -> Nil {
  Nil
}

/// A workspace on the system clock.
pub fn workspace(
  key: String,
  storage: Storage,
  notify: fn(Event) -> Nil,
  moved: fn(List(#(String, String))) -> Result(Nil, String),
) -> Workspace {
  Workspace(
    key:,
    storage:,
    notify:,
    moved:,
    now_ms: system_now_ms,
    index: no_index,
  )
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
  /// `base_rev` is missing or is not the file's `rev`: here is the file.
  Conflict(current_rev: String, current_content: String)
  /// Edit number `index` (from 0): `old_text` is nowhere in the document.
  EditNoMatch(index: Int, old_text: String)
  /// `old_text` occurs `matches` times (counted up to 10): add context.
  EditAmbiguous(index: Int, old_text: String, matches: Int)
  /// An empty `old_text` matches everywhere.
  EditEmpty(index: Int)
  Invalid(message: String)
  /// A folder is already at `path`.
  Exists(path: String)
  /// The folder still holds `entries` documents, folders or other files.
  NotEmpty(path: String, entries: Int)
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

fn too_large() -> DocError {
  Invalid(
    "the document is larger than " <> int.to_string(max_doc_bytes()) <> " bytes",
  )
}

/// How much of a file a listing reads to learn its title, font and tags.
const summary_bytes = 4096

const max_depth = 32

@external(erlang, "kozo_doc_ffi", "exclusive")
fn global_exclusive(key: String, work: fn() -> a) -> a

@external(erlang, "kozo_doc_ffi", "now_ms")
fn system_now_ms() -> Int

@external(erlang, "kozo_doc_ffi", "utc_stamp")
fn utc_stamp(ms: Int) -> String

@external(erlang, "kozo_doc_ffi", "occurrences")
fn occurrences(hay: String, needle: String, max: Int) -> Int

@external(erlang, "kozo_doc_ffi", "replace_once")
fn replace_once(hay: String, old: String, new: String) -> Result(String, Nil)

@external(erlang, "kozo_doc_ffi", "utf8_prefix")
fn utf8_prefix(bytes: BitArray) -> String

/// One writer per workspace at a time, so that no read-modify-write of a file
/// interleaves with another through Kozo.  The lock is a name in OTP's
/// `global`; no process or table of ours holds it.
fn exclusive(ws: Workspace, work: fn() -> a) -> a {
  global_exclusive(ws.key, work)
}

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

/// Every folder and document of the workspace, by path: one directory
/// listing per folder, no file is read.  Linear in the whole workspace, so
/// never on a request's path (AGENTS.md §1.1): only the index's build and
/// reconciliation (`kozo/index/reconcile`) and the whole-workspace export
/// call it (`scripts/ci-policy/kozo_rules.py` checks).
pub fn scan_all(
  ws: Workspace,
) -> Result(#(List(Folder), List(Entry)), DocError) {
  use #(folders, docs) <- result.map(walk(ws.storage, "", 0))
  #(
    list.sort(folders, fn(a, b) { string.compare(a.path, b.path) }),
    list.sort(docs, by_path),
  )
}

fn by_path(a: Entry, b: Entry) -> order.Order {
  string.compare(a.path, b.path)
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

/// What keeps a folder that holds nothing else: object stores have no empty
/// directories.  A hidden file, so it is never a document; `.kozo-*` names
/// are the storages' own (in-flight writes), so it is not one of those.
pub const folder_marker = ".keep"

/// A page of `folder`'s own folders and documents, from one directory
/// listing (on S3 one `delimiter=/` listing, never the keys below); the
/// folders below it are never listed (the whole tree is the index's,
/// `kozo/index`).  Folders come before documents, each by path; `limit` (1
/// to `max_page`) items after `cursor` (the `next_cursor` of the page
/// before), or all of them without a limit.  No file is read.
pub fn list_page(
  ws: Workspace,
  folder folder: String,
  limit limit: Option(Int),
  cursor cursor: Option(String),
) -> Result(Page, DocError) {
  use folder <- result.try(
    path.check_folder(folder) |> result.map_error(Invalid),
  )
  use after <- result.try(parse_cursor(cursor))
  use limit <- result.try(check_limit(limit))
  use #(folders, docs) <- result.map(children(ws.storage, folder))
  let items =
    list.append(
      list.sort(folders, fn(a, b) { string.compare(a.path, b.path) })
        |> list.map(FolderItem),
      list.sort(docs, by_path) |> list.map(DocItem),
    )
  let items = case after {
    None -> items
    Some(mark) ->
      list.drop_while(items, fn(item) {
        compare_key(key_of(item), mark) != order.Gt
      })
  }
  let #(page, more) = case limit {
    None -> #(items, False)
    Some(n) -> {
      let #(page, rest) = list.split(items, n)
      #(page, rest != [])
    }
  }
  let next = case more, list.last(page) {
    True, Ok(last) -> Some(cursor_of(key_of(last)))
    _, _ -> None
  }
  Page(
    folders: list.filter_map(page, fn(item) {
      case item {
        FolderItem(f) -> Ok(f)
        DocItem(_) -> Error(Nil)
      }
    }),
    docs: list.filter_map(page, fn(item) {
      case item {
        DocItem(e) -> Ok(e)
        FolderItem(_) -> Error(Nil)
      }
    }),
    next_cursor: next,
    has_more: more,
  )
}

/// `limit` as `list_page` takes it.
pub fn check_limit(limit: Option(Int)) -> Result(Option(Int), DocError) {
  case limit {
    Some(n) if n < 1 || n > max_page ->
      Error(Invalid("`limit` must be 1 to " <> int.to_string(max_page)))
    _ -> Ok(limit)
  }
}

type Item {
  FolderItem(Folder)
  DocItem(Entry)
}

/// Where an item sorts: folders (0) before documents (1), then by path.
fn key_of(item: Item) -> #(Int, String) {
  case item {
    FolderItem(f) -> #(0, f.path)
    DocItem(e) -> #(1, e.path)
  }
}

fn compare_key(a: #(Int, String), b: #(Int, String)) -> order.Order {
  int.compare(a.0, b.0) |> order.break_tie(string.compare(a.1, b.1))
}

pub fn cursor_of(key: #(Int, String)) -> String {
  case key.0 {
    0 -> "f:" <> key.1
    _ -> "d:" <> key.1
  }
}

/// A `next_cursor`: `#(0, folder)` or `#(1, document)`.
pub fn parse_cursor(
  cursor: Option(String),
) -> Result(Option(#(Int, String)), DocError) {
  case cursor {
    None | Some("") -> Ok(None)
    Some("f:" <> at) -> Ok(Some(#(0, at)))
    Some("d:" <> at) -> Ok(Some(#(1, at)))
    Some(_) -> Error(Invalid("not a `next_cursor` of doc.list"))
  }
}

/// Not a document or a folder of documents: hidden, or the media store.
pub fn hidden(dir: String, name: String) -> Bool {
  string.starts_with(name, ".") || { dir == "" && name == path.assets }
}

/// The folders and documents directly in `dir`: one listing.
fn children(
  storage: Storage,
  dir: String,
) -> Result(#(List(Folder), List(Entry)), DocError) {
  case storage.list(dir) {
    Error(port.NotFound) -> Ok(#([], []))
    Error(e) -> Error(Storage(e))
    Ok(entries) ->
      Ok(
        list.fold(entries, #([], []), fn(acc, entry) {
          let full = path.child(dir, entry.path)
          let name = path.split(full).1
          case entry.is_dir, hidden(dir, name) {
            _, True -> acc
            True, False -> #([Folder(full, name), ..acc.0], acc.1)
            False, False ->
              case path.is_doc(full) {
                True -> #(acc.0, [
                  Entry(full, entry.size, entry.mtime_ms),
                  ..acc.1
                ])
                False -> acc
              }
          }
        }),
      )
  }
}

/// Every folder and document in `dir` and below.
fn walk(
  storage: Storage,
  dir: String,
  depth: Int,
) -> Result(#(List(Folder), List(Entry)), DocError) {
  use #(folders, docs) <- result.try(children(storage, dir))
  case depth + 1 >= max_depth, folders {
    True, [folder, ..] ->
      Error(Invalid("folders nest too deep below " <> folder.path))
    True, [] -> Ok(#([], docs))
    False, _ ->
      list.try_fold(folders, #(folders, docs), fn(acc, folder) {
        use #(fs, ds) <- result.map(walk(storage, folder.path, depth + 1))
        #(list.append(fs, acc.0), list.append(ds, acc.1))
      })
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
  let plain =
    Summary(
      path: entry.path,
      size: entry.size,
      mtime_ms: entry.mtime_ms,
      title: path.stem(entry.path),
      font: None,
      tags: [],
    )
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

fn store(ws: Workspace, at: String, content: String) -> Result(Doc, DocError) {
  let bytes = <<content:utf8>>
  case bit_array.byte_size(bytes) > max_doc_bytes() {
    True -> Error(too_large())
    False -> {
      use _ <- result.try(make_folder(ws, path.split(at).0))
      use _ <- result.try(io(ws.storage.write_atomic(at, bytes)))
      use stat <- result.try(io(ws.storage.stat(at)))
      use doc <- result.map(doc_of(at, bytes, stat.mtime_ms))
      ws.index.put(doc)
      doc
    }
  }
}

/// Tell the index about the document now at `at` (read back only when there
/// is an index).
fn reindex(ws: Workspace, at: String) -> Nil {
  case ws.index.enabled {
    False -> Nil
    True ->
      case read(ws, at) {
        Ok(doc) -> ws.index.put(doc)
        Error(_) -> Nil
      }
  }
}

fn make_folder(ws: Workspace, folder: String) -> Result(Nil, DocError) {
  case folder {
    "" -> Ok(Nil)
    _ -> io(ws.storage.mkdir_p(folder))
  }
}

fn changed(ws: Workspace, doc: Doc, actor: String) -> Nil {
  ws.notify(event.DocChanged(doc.path, doc.rev, actor, ws.now_ms()))
}

/// Tell subscribers that the document tree changed as a whole.
pub fn announce(ws: Workspace, reason: String, actor: String) -> Nil {
  ws.notify(event.WorkspaceChanged(reason, actor, ws.now_ms()))
}

/// Whether something is at `at`.  A storage that cannot say so is an error:
/// a name taken for a free one would be written over.
fn exists(ws: Workspace, at: String) -> Result(Bool, DocError) {
  case ws.storage.stat(at) {
    Ok(_) -> Ok(True)
    Error(port.NotFound) -> Ok(False)
    Error(e) -> Error(Storage(e))
  }
}

/// `path.unique` among what the storage holds.
fn free_path(
  ws: Workspace,
  folder: String,
  slug: String,
) -> Result(String, DocError) {
  path.unique(exists(ws, _), folder, slug)
}

/// Let what points at documents that moved follow them.
fn follow(
  ws: Workspace,
  moves: List(#(String, String)),
) -> Result(Nil, DocError) {
  ws.moved(moves)
  |> result.map_error(fn(why) { Storage(port.IoError(why)) })
}

/// Where new documents go: a folder that exists is used as it is named, a new
/// one gets slugified segments.
fn target_folder(ws: Workspace, folder: String) -> Result(String, DocError) {
  use plain <- result.try(
    path.check_folder(folder) |> result.map_error(Invalid),
  )
  use is_there <- result.try(case plain {
    "" -> Ok(True)
    _ -> exists(ws, plain)
  })
  case is_there {
    True -> Ok(plain)
    False -> path.clean_folder(plain) |> result.map_error(Invalid)
  }
}

/// The slug of a name given with or without `.md`.
fn name_slug(name: String) -> String {
  path.slugify(path.stem(string.trim(name)))
}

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

/// A new document `<folder>/<slug of title>.md` (with `-2`, `-3`, ... while
/// the name is taken).  The file is `body` as given, or a level-1 heading
/// with the title when there is no body; a frontmatter is written only for a
/// font or tags.
pub fn create(
  ws: Workspace,
  folder folder: String,
  title title: String,
  body body: String,
  font font: Option(Font),
  tags tags: List(String),
  actor actor: String,
) -> Result(Doc, DocError) {
  use <- exclusive(ws)
  use folder <- result.try(target_folder(ws, folder))
  use content <- result.try(created_content(title, body, font, tags))
  use at <- result.try(free_path(ws, folder, path.slugify(title)))
  use doc <- result.map(store(ws, at, content))
  changed(ws, doc, actor)
  announce(ws, "doc.created", actor)
  doc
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

/// A new document holding exactly `content` (an import), named after `name`
/// in `folder`, under a free name.
pub fn add_file(
  ws: Workspace,
  folder folder: String,
  name name: String,
  content content: String,
  actor actor: String,
) -> Result(Doc, DocError) {
  use <- exclusive(ws)
  use folder <- result.try(target_folder(ws, folder))
  use at <- result.try(free_path(ws, folder, name_slug(name)))
  use doc <- result.map(store(ws, at, content))
  changed(ws, doc, actor)
  doc
}

/// Replace the whole file.  `base_rev` must be the `rev` the caller last read;
/// otherwise nothing is written and `Conflict` carries the current file.
/// Without `base_rev`, and only then, a path that does not exist is created.
pub fn write(
  ws: Workspace,
  path at: String,
  content content: String,
  base_rev base_rev: Option(String),
  actor actor: String,
) -> Result(Doc, DocError) {
  write_with(ws, path: at, content:, base_rev:, auto_rename: False, actor:)
}

/// Like `write`, optionally renaming the file in its folder to match the new
/// document title atomically under the same workspace lock and `base_rev`
/// check.
pub fn write_with(
  ws: Workspace,
  path at: String,
  content content: String,
  base_rev base_rev: Option(String),
  auto_rename auto_rename: Bool,
  actor actor: String,
) -> Result(Doc, DocError) {
  use <- exclusive(ws)
  use at <- result.try(checked(at))
  case read(ws, at), base_rev {
    Ok(current), Some(rev) if rev == current.rev ->
      replace_or_rename(ws, current, content, auto_rename, actor)
    Ok(current), _ -> Error(Conflict(current.rev, current.content))
    Error(NotFound), None -> {
      use doc <- result.map(store(ws, at, content))
      changed(ws, doc, actor)
      announce(ws, "doc.created", actor)
      doc
    }
    Error(e), _ -> Error(e)
  }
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

fn choose_rename_dest(
  ws: Workspace,
  current_path: String,
  current_rev: String,
  folder: String,
  slug: String,
  bytes: BitArray,
) -> Result(String, DocError) {
  choose_rename_dest_with(
    ws,
    current_path,
    current_rev,
    folder,
    slug,
    bytes,
    doc_tag(current_path, current_rev),
    0,
  )
}

fn choose_rename_dest_with(
  ws: Workspace,
  current_path: String,
  current_rev: String,
  folder: String,
  slug: String,
  bytes: BitArray,
  tag: String,
  attempt: Int,
) -> Result(String, DocError) {
  let candidate = path.join(folder, slug <> "-" <> tag <> ".md")
  case candidate == current_path {
    True -> Ok(candidate)
    False ->
      case ws.storage.stat(candidate) {
        Error(port.NotFound) -> Ok(candidate)
        Error(e) -> Error(Storage(e))
        Ok(_) ->
          case ws.storage.read_all(candidate) {
            Ok(existing) if existing == bytes -> Ok(candidate)
            Error(port.NotFound) -> Ok(candidate)
            Error(e) -> Error(Storage(e))
            Ok(_) -> {
              let next_attempt = attempt + 1
              let next_tag =
                hex8(
                  current_path
                  <> ":"
                  <> current_rev
                  <> ":"
                  <> int.to_string(next_attempt),
                )
              choose_rename_dest_with(
                ws,
                current_path,
                current_rev,
                folder,
                slug,
                bytes,
                next_tag,
                next_attempt,
              )
            }
          }
      }
  }
}

fn finish_rename(ws: Workspace, from: String, doc: Doc, actor: String) -> Doc {
  ws.index.drop([from])
  ws.index.put(doc)
  ws.notify(event.DocMoved(from, doc.path, doc.rev, actor, ws.now_ms()))
  changed(ws, doc, actor)
  announce(ws, "doc.moved", actor)
  doc
}

fn replace_or_rename(
  ws: Workspace,
  current: Doc,
  content: String,
  auto_rename: Bool,
  actor: String,
) -> Result(Doc, DocError) {
  let slug = case auto_rename {
    True -> automatic_slug(current.path, content)
    False -> None
  }
  case slug {
    None -> replace(ws, current, content, actor)
    Some(slug) -> {
      let bytes = <<content:utf8>>
      case bit_array.byte_size(bytes) > max_doc_bytes() {
        True -> Error(too_large())
        False -> {
          let folder = path.split(current.path).0
          use dest <- result.try(choose_rename_dest(
            ws,
            current.path,
            current.rev,
            folder,
            slug,
            bytes,
          ))
          case dest == current.path {
            True -> replace(ws, current, content, actor)
            False -> {
              use _ <- result.try(make_folder(ws, path.split(dest).0))
              use _ <- result.try(io(ws.storage.write_atomic(dest, bytes)))
              use stat <- result.try(io(ws.storage.stat(dest)))
              use doc <- result.try(doc_of(dest, bytes, stat.mtime_ms))
              use _ <- result.try(follow(ws, [#(current.path, dest)]))
              // Never delete `dest` on a source-delete error: deterministic
              // `<slug>-<8hex>.md` makes retries idempotent on the same path.
              case ws.storage.delete(current.path) {
                Ok(_) -> Ok(finish_rename(ws, current.path, doc, actor))
                Error(port.NotFound) -> Error(NotFound)
                Error(del_err) ->
                  case ws.storage.stat(current.path) {
                    Error(port.NotFound) ->
                      Ok(finish_rename(ws, current.path, doc, actor))
                    _ -> Error(Storage(del_err))
                  }
              }
            }
          }
        }
      }
    }
  }
}

/// Apply string-anchored edits in order, all or none.  Each `old_text` must
/// occur exactly once in the document as the edits before it left it.
pub fn edit(
  ws: Workspace,
  path at: String,
  edits edits: List(Edit),
  base_rev base_rev: Option(String),
  actor actor: String,
) -> Result(Doc, DocError) {
  use <- exclusive(ws)
  use at <- result.try(checked(at))
  use current <- result.try(read(ws, at))
  let stale = case base_rev {
    Some(rev) -> rev != current.rev
    None -> False
  }
  case stale, edits {
    True, _ -> Error(Conflict(current.rev, current.content))
    False, [] -> Error(Invalid("no edits were given"))
    False, _ -> {
      use content <- result.try(apply_edits(current.content, edits))
      replace(ws, current, content, actor)
    }
  }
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

fn replace(
  ws: Workspace,
  current: Doc,
  content: String,
  actor: String,
) -> Result(Doc, DocError) {
  case content == current.content {
    True -> Ok(current)
    False -> {
      use doc <- result.map(store(ws, current.path, content))
      changed(ws, doc, actor)
      doc
    }
  }
}

/// Set frontmatter fields; `None` leaves one alone.  This is the only thing
/// that gives a file a frontmatter it did not have.
pub fn update_meta(
  ws: Workspace,
  path at: String,
  title title: Option(String),
  font font: Option(Font),
  tags tags: Option(List(String)),
  actor actor: String,
) -> Result(Doc, DocError) {
  use <- exclusive(ws)
  use at <- result.try(checked(at))
  use current <- result.try(read(ws, at))
  use content <- result.try(patched_content(current.content, title, font, tags))
  replace(ws, current, content, actor)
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

pub type Moved {
  Moved(from: String, to: String)
}

/// Move `from` to `to`, byte for byte.  `to` is a folder when it ends in `/`
/// (or is empty, the root): the file keeps its name.  Otherwise its last
/// segment is the new name, slugified.  A taken name gets `-2`, `-3`, ...
/// Shares follow it before `from` goes (`ws.moved`).
pub fn move(
  ws: Workspace,
  from from: String,
  to to: String,
  actor actor: String,
) -> Result(Moved, DocError) {
  use <- exclusive(ws)
  use from <- result.try(checked(from))
  let #(folder, name) = case to == "" || string.ends_with(to, "/") {
    True -> #(to, path.stem(from))
    False -> {
      let #(folder, name) = path.split(to)
      #(folder, name_slug(name))
    }
  }
  use folder <- result.try(target_folder(ws, folder))
  use bytes <- result.try(io(ws.storage.read_all(from)))
  use dest <- result.try(path.unique(
    fn(candidate) {
      case candidate == from {
        True -> Ok(False)
        False -> exists(ws, candidate)
      }
    },
    folder,
    name,
  ))
  case dest == from {
    True -> Ok(Moved(from, from))
    False -> {
      use _ <- result.try(make_folder(ws, folder))
      use _ <- result.try(io(ws.storage.write_atomic(dest, bytes)))
      use _ <- result.try(follow(ws, [#(from, dest)]))
      use _ <- result.map(io(ws.storage.delete(from)))
      ws.index.drop([from])
      reindex(ws, dest)
      ws.notify(event.DocMoved(from, dest, rev_of(bytes), actor, ws.now_ms()))
      announce(ws, "doc.moved", actor)
      Moved(from, dest)
    }
  }
}

// --- folders -----------------------------------------------------------------

fn is_folder(ws: Workspace, at: String) -> Result(Bool, DocError) {
  case ws.storage.stat(at) {
    Ok(stat) -> Ok(stat.is_dir)
    Error(port.NotFound) -> Ok(False)
    Error(e) -> Error(Storage(e))
  }
}

/// A folder a client names that is there.
fn existing_folder(ws: Workspace, at: String) -> Result(String, DocError) {
  use at <- result.try(path.check_folder(at) |> result.map_error(Invalid))
  use there <- result.try(is_folder(ws, at))
  case at, there {
    "", _ -> Error(Invalid("the workspace's top is not a folder to change"))
    _, True -> Ok(at)
    _, False -> Error(NotFound)
  }
}

/// Where a new folder goes: each part that is a folder already as it is
/// named, the rest slugified (as `create` names a new folder).
fn new_folder_path(ws: Workspace, raw: String) -> Result(String, DocError) {
  use plain <- result.try(path.check_folder(raw) |> result.map_error(Invalid))
  let parts = string.split(plain, "/")
  case plain, list.length(parts) >= max_depth {
    "", _ -> Error(Invalid("a folder needs a name"))
    _, True ->
      Error(Invalid(
        "folders nest at most " <> int.to_string(max_depth - 1) <> " deep",
      ))
    _, False -> {
      // Matched against the parent's listing, not `stat`: on a file system
      // that ignores case, `Notes` would otherwise name `notes`.
      use at <- result.try(
        list.try_fold(parts, "", fn(base, part) {
          let named = path.join(base, part)
          use there <- result.map(case ws.storage.list(base) {
            Ok(entries) ->
              Ok(
                list.any(entries, fn(e) {
                  e.is_dir && path.child(base, e.path) == named
                }),
              )
            Error(port.NotFound) -> Ok(False)
            Error(e) -> Error(Storage(e))
          })
          case there {
            True -> named
            False -> path.join(base, path.slugify(part))
          }
        }),
      )
      case string.split(at, "/") {
        [first, ..] if first == path.assets ->
          Error(Invalid(
            "the top-level folder `assets` holds media, not documents",
          ))
        _ -> Ok(at)
      }
    }
  }
}

/// A new, empty folder (and its parents): it holds the hidden
/// `folder_marker`, so that it is there on every storage.  A folder already
/// at that path is `Exists`.
pub fn create_folder(
  ws: Workspace,
  at raw: String,
  actor actor: String,
) -> Result(Folder, DocError) {
  use <- exclusive(ws)
  use at <- result.try(new_folder_path(ws, raw))
  case ws.storage.stat(at) {
    Ok(_) -> Error(Exists(at))
    Error(port.NotFound) -> {
      use _ <- result.try(io(ws.storage.mkdir_p(at)))
      use _ <- result.try(
        io(ws.storage.write_atomic(path.join(at, folder_marker), <<>>)),
      )
      ws.index.folders([at])
      announce(ws, "folder.created", actor)
      Ok(Folder(at, path.split(at).1))
    }
    Error(e) -> Error(Storage(e))
  }
}

/// Everything below a folder: its folders, top-down (hidden ones too), and
/// its files.  Deeper than documents are listed is refused, so a move or a
/// delete never does part of a tree.
fn tree_below(
  storage: Storage,
  dir: String,
  depth: Int,
) -> Result(#(List(String), List(String)), DocError) {
  case depth >= max_depth {
    True -> Error(Invalid("folders nest too deep below " <> dir))
    False ->
      case storage.list(dir) {
        Error(port.NotFound) -> Ok(#([], []))
        Error(e) -> Error(Storage(e))
        Ok(entries) ->
          list.try_fold(entries, #([], []), fn(acc, entry) {
            let full = path.child(dir, entry.path)
            case entry.is_dir {
              False -> Ok(#(acc.0, [full, ..acc.1]))
              True -> {
                use #(dirs, files) <- result.map(tree_below(
                  storage,
                  full,
                  depth + 1,
                ))
                #(list.append(acc.0, [full, ..dirs]), list.append(files, acc.1))
              }
            }
          })
      }
  }
}

/// `at` with its `from` prefix replaced by `to`.
fn rebase(at: String, from: String, to: String) -> String {
  to <> string.drop_start(at, string.length(from))
}

const copy_piece = 1_048_576

/// Copy one file byte for byte: at once when small, else streamed in pieces
/// (memory stays at one piece).  The target's folder must exist.
fn copy_file(ws: Workspace, from: String, to: String) -> Result(Nil, DocError) {
  use stat <- result.try(io(ws.storage.stat(from)))
  case stat.size <= max_doc_bytes() {
    True -> {
      use bytes <- result.try(io(ws.storage.read_all(from)))
      io(ws.storage.write_atomic(to, bytes))
    }
    False -> {
      use handle <- result.try(io(ws.storage.open_temp_write(path.split(to).0)))
      case copy_pieces(ws, from, handle, 0) {
        Ok(_) -> io(handle.commit(to))
        Error(e) -> {
          handle.abort()
          Error(e)
        }
      }
    }
  }
}

fn copy_pieces(
  ws: Workspace,
  from: String,
  handle: port.WriteHandle,
  offset: Int,
) -> Result(Nil, DocError) {
  use piece <- result.try(io(ws.storage.read_range(from, offset, copy_piece)))
  case bit_array.byte_size(piece) {
    0 -> Ok(Nil)
    n -> {
      use _ <- result.try(io(handle.write(piece)))
      copy_pieces(ws, from, handle, offset + n)
    }
  }
}

/// `work` on each of the files, and those that were there for it: another
/// replica may have moved or deleted one since the folder was listed.
fn still_there(
  files: List(String),
  work: fn(String) -> Result(a, DocError),
) -> Result(List(String), DocError) {
  list.try_fold(files, [], fn(done, f) {
    case work(f) {
      Ok(_) -> Ok([f, ..done])
      Error(NotFound) -> Ok(done)
      Error(e) -> Error(e)
    }
  })
  |> result.map(list.reverse)
}

/// Remove folders deepest first; one that is gone already, or that something
/// was put in meanwhile, is left as it is.
fn remove_dirs(ws: Workspace, dirs: List(String)) -> Nil {
  list.each(list.reverse(dirs), fn(dir) {
    let _ = ws.storage.delete(dir)
    Nil
  })
}

pub type FolderMoved {
  FolderMoved(from: String, to: String, docs: Int)
}

/// Move or rename a folder with everything in it, byte for byte: every file
/// is copied under `to` first, and only then are the originals removed, so
/// a failure halfway leaves copies, never a loss.  `to` must not be there
/// yet, nor be `from` or inside it.  Shares of the documents follow them.
pub fn move_folder(
  ws: Workspace,
  from from: String,
  to to: String,
  actor actor: String,
) -> Result(FolderMoved, DocError) {
  use <- exclusive(ws)
  use from <- result.try(existing_folder(ws, from))
  use dest <- result.try(new_folder_path(ws, to))
  let same_name = string.lowercase(dest) == string.lowercase(from)
  case dest == from || path.within(dest, from), same_name {
    True, _ -> Error(Invalid("a folder cannot move into itself: " <> dest))
    _, True ->
      Error(Invalid(
        "the new name differs only in letter case; rename it to another name first",
      ))
    False, False ->
      case ws.storage.stat(dest) {
        Ok(_) -> Error(Exists(dest))
        Error(port.NotFound) -> {
          use #(dirs, files) <- result.try(tree_below(ws.storage, from, 0))
          use _ <- result.try(
            list.try_each(
              [dest, ..list.map(dirs, rebase(_, from, dest))],
              fn(d) { io(ws.storage.mkdir_p(d)) },
            ),
          )
          use files <- result.try(
            still_there(files, fn(f) { copy_file(ws, f, rebase(f, from, dest)) }),
          )
          use _ <- result.try(case files {
            // A directory that held nothing (an editor's): the folder stays one.
            [] ->
              io(ws.storage.write_atomic(path.join(dest, folder_marker), <<>>))
            _ -> Ok(Nil)
          })
          // Every copy is there: shares follow now, before any original
          // goes, so a removal failing halfway never leaves a link on a
          // path that is gone.
          let moved =
            list.filter_map(files, fn(f) {
              case path.is_doc(f) {
                True -> Ok(#(f, rebase(f, from, dest)))
                False -> Error(Nil)
              }
            })
          use _ <- result.try(follow(ws, moved))
          use _ <- result.try(
            list.try_each(files, fn(f) {
              case ws.storage.delete(f) {
                Ok(_) | Error(port.NotFound) -> Ok(Nil)
                Error(e) -> Error(Storage(e))
              }
            }),
          )
          remove_dirs(ws, [from, ..dirs])
          ws.index.drop(list.map(moved, fn(m) { m.0 }))
          ws.index.drop_folders([from, ..dirs])
          ws.index.folders([dest, ..list.map(dirs, rebase(_, from, dest))])
          list.each(moved, fn(m) { reindex(ws, m.1) })
          ws.notify(event.FolderMoved(from, dest, actor, ws.now_ms()))
          announce(ws, "folder.moved", actor)
          Ok(FolderMoved(from, dest, list.length(moved)))
        }
        Error(e) -> Error(Storage(e))
      }
  }
}

/// Files a folder may hold and still be empty: the marker, and what macOS's
/// Finder leaves.
fn is_litter(at: String) -> Bool {
  let name = path.split(at).1
  name == folder_marker || name == ".DS_Store"
}

/// Delete a folder.  Without `recursive` only an empty one (nothing in it
/// but its marker; else `NotEmpty`).  With it, every document in it goes to
/// `.trash/` first, as `delete` puts one there (`doc.trash.restore` brings
/// it back to its folder); a folder that holds other files is `NotEmpty`,
/// never silently lost.  Answers the folder's path as checked and how many
/// documents went to the trash.
pub fn delete_folder(
  ws: Workspace,
  at raw: String,
  recursive recursive: Bool,
  actor actor: String,
) -> Result(#(String, Int), DocError) {
  use <- exclusive(ws)
  use at <- result.try(existing_folder(ws, raw))
  use #(dirs, files) <- result.try(tree_below(ws.storage, at, 0))
  let docs = list.filter(files, path.is_doc)
  let others = list.filter(files, fn(f) { !path.is_doc(f) && !is_litter(f) })
  let clear = fn() {
    list.each(list.filter(files, is_litter), fn(f) {
      let _ = ws.storage.delete(f)
      Nil
    })
    remove_dirs(ws, [at, ..dirs])
    ws.index.drop_folders([at, ..dirs])
  }
  case recursive, docs, others, dirs {
    False, [], [], [] -> {
      clear()
      ws.notify(event.FolderDeleted(at, actor, ws.now_ms()))
      announce(ws, "folder.deleted", actor)
      Ok(#(at, 0))
    }
    False, _, _, _ ->
      Error(NotEmpty(
        at,
        list.length(docs) + list.length(others) + list.length(dirs),
      ))
    True, _, [_, ..], _ -> Error(NotEmpty(at, list.length(others)))
    True, _, [], _ -> {
      use docs <- result.try(still_there(docs, trash_file(ws, _)))
      clear()
      ws.notify(event.FolderDeleted(at, actor, ws.now_ms()))
      announce(ws, "folder.deleted", actor)
      Ok(#(at, list.length(docs)))
    }
  }
}

// --- trash -------------------------------------------------------------------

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

fn trash_path(name: String) -> String {
  path.trash <> "/" <> name <> ".md"
}

/// Beside a trashed file: the path it came from.
fn origin_path(name: String) -> String {
  path.trash <> "/" <> name <> ".path"
}

fn check_trash_name(name: String) -> Result(Nil, DocError) {
  case
    name == ""
    || string.contains(name, "/")
    || string.contains(name, "\\")
    || string.starts_with(name, ".")
  {
    True -> Error(Invalid("not a trash entry name: " <> name))
    False -> Ok(Nil)
  }
}

/// Move the file, byte for byte, to `.trash/<timestamp>-<slug>.md`.
pub fn delete(
  ws: Workspace,
  at: String,
  actor: String,
) -> Result(Trashed, DocError) {
  use <- exclusive(ws)
  use at <- result.try(checked(at))
  use trashed <- result.map(trash_file(ws, at))
  ws.notify(event.DocDeleted(at, actor, ws.now_ms()))
  announce(ws, "doc.deleted", actor)
  trashed
}

/// `delete` without the lock and the events.
fn trash_file(ws: Workspace, at: String) -> Result(Trashed, DocError) {
  use bytes <- result.try(io(ws.storage.read_all(at)))
  let base = utc_stamp(ws.now_ms()) <> "-" <> path.stem(at)
  use name <- result.try(free_trash_name(ws, base, 1))
  use _ <- result.try(io(ws.storage.mkdir_p(path.trash)))
  // Where it was first: cut off in between, no file is in the trash that
  // nobody knows where to put back.
  use _ <- result.try(
    io(ws.storage.write_atomic(origin_path(name), <<at:utf8>>)),
  )
  use _ <- result.try(io(ws.storage.write_atomic(trash_path(name), bytes)))
  use _ <- result.map(io(ws.storage.delete(at)))
  ws.index.drop([at])
  Trashed(name, Some(at), bit_array.byte_size(bytes), ws.now_ms())
}

fn free_trash_name(
  ws: Workspace,
  base: String,
  n: Int,
) -> Result(String, DocError) {
  let name = case n {
    1 -> base
    _ -> base <> "-" <> int.to_string(n)
  }
  use is_taken <- result.try(exists(ws, trash_path(name)))
  case is_taken {
    True -> free_trash_name(ws, base, n + 1)
    False -> Ok(name)
  }
}

/// What is in `.trash/`, most recently deleted first.
pub fn trash_list(ws: Workspace) -> Result(List(Trashed), DocError) {
  case ws.storage.list(path.trash) {
    Error(port.NotFound) -> Ok([])
    Error(e) -> Error(Storage(e))
    Ok(entries) ->
      entries
      |> list.filter_map(fn(entry) {
        let file = path.split(path.child(path.trash, entry.path)).1
        case !entry.is_dir && string.ends_with(file, ".md") {
          False -> Error(Nil)
          True -> {
            let name = string.drop_end(file, 3)
            // Where it was only helps to tell the entries apart: one that
            // cannot be read does not hide the others.
            let was = origin(ws, name) |> result.unwrap(None)
            Ok(Trashed(name, was, entry.size, entry.mtime_ms))
          }
        }
      })
      |> list.sort(fn(a, b) { string.compare(b.name, a.name) })
      |> Ok
  }
}

/// Where a trashed file was; `None` when that was not kept.
fn origin(ws: Workspace, name: String) -> Result(Option(String), DocError) {
  case ws.storage.read_all(origin_path(name)) {
    Error(port.NotFound) -> Ok(None)
    Error(e) -> Error(Storage(e))
    Ok(bytes) ->
      case bit_array.to_string(bytes) {
        Ok(found) ->
          case path.is_doc(found) {
            True -> Ok(Some(found))
            False -> Ok(None)
          }
        Error(_) -> Ok(None)
      }
  }
}

/// Put a trashed file back where it was (at the root when that is unknown),
/// under a free name.
pub fn trash_restore(
  ws: Workspace,
  name: String,
  actor: String,
) -> Result(Doc, DocError) {
  use <- exclusive(ws)
  use _ <- result.try(check_trash_name(name))
  use bytes <- result.try(io(ws.storage.read_all(trash_path(name))))
  use was <- result.try(origin(ws, name))
  let #(folder, slug) = case was {
    Some(was) -> #(path.split(was).0, path.stem(was))
    // `<timestamp>-<slug>`: the timestamp has no dash.
    None -> #("", case string.split_once(name, "-") {
      Ok(#(_, slug)) if slug != "" -> slug
      _ -> name
    })
  }
  use at <- result.try(free_path(ws, folder, slug))
  use _ <- result.try(make_folder(ws, folder))
  use _ <- result.try(io(ws.storage.write_atomic(at, bytes)))
  use _ <- result.try(drop_trashed(ws, name))
  use doc <- result.map(read(ws, at))
  ws.index.put(doc)
  changed(ws, doc, actor)
  announce(ws, "doc.restored", actor)
  doc
}

fn drop_trashed(ws: Workspace, name: String) -> Result(Nil, DocError) {
  let gone = fn(r) {
    case r {
      Ok(_) | Error(port.NotFound) -> Ok(Nil)
      Error(e) -> Error(Storage(e))
    }
  }
  use _ <- result.try(gone(ws.storage.delete(trash_path(name))))
  gone(ws.storage.delete(origin_path(name)))
}

/// Delete one trashed file for good, or with `None` all of them.  Returns how
/// many went.
pub fn trash_purge(
  ws: Workspace,
  name: Option(String),
) -> Result(Int, DocError) {
  use <- exclusive(ws)
  case name {
    Some(name) -> {
      use _ <- result.try(check_trash_name(name))
      use _ <- result.try(io(ws.storage.stat(trash_path(name))))
      drop_trashed(ws, name) |> result.replace(1)
    }
    None -> {
      use all <- result.try(trash_list(ws))
      list.try_map(all, fn(t) { drop_trashed(ws, t.name) })
      |> result.map(list.length)
    }
  }
}
