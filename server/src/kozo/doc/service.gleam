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
    /// Called with `(from, to)` after a document moved, so that whatever
    /// points at a path (public shares) can follow it.
    moved: fn(String, String) -> Nil,
    now_ms: fn() -> Int,
  )
}

/// A workspace on the system clock.
pub fn workspace(
  key: String,
  storage: Storage,
  notify: fn(Event) -> Nil,
  moved: fn(String, String) -> Nil,
) -> Workspace {
  Workspace(key:, storage:, notify:, moved:, now_ms: system_now_ms)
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
  /// The file is not UTF-8 text or is larger than `max_doc_bytes`.
  NotText(path: String)
  Storage(StorageError)
}

/// A document larger than this is listed but not opened or searched.
pub const max_doc_bytes = 16_777_216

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

/// Every document in `folder` and below (`""` for all), by path: one
/// directory listing per folder, no file is read.
pub fn list(ws: Workspace, folder: String) -> Result(List(Entry), DocError) {
  use folder <- result.try(
    path.check_folder(folder) |> result.map_error(Invalid),
  )
  use found <- result.map(walk(ws.storage, folder, 0))
  list.sort(found, fn(a, b) { string.compare(a.path, b.path) })
}

fn walk(
  storage: Storage,
  dir: String,
  depth: Int,
) -> Result(List(Entry), DocError) {
  case storage.list(dir) {
    // A folder that is not there holds nothing.
    Error(port.NotFound) -> Ok([])
    Error(e) -> Error(Storage(e))
    Ok(entries) ->
      list.try_map(entries, fn(entry) {
        let full = path.child(dir, entry.path)
        let name = path.split(full).1
        let skip =
          string.starts_with(name, ".")
          || { dir == "" && name == path.assets }
          || depth >= max_depth
        case entry.is_dir, skip {
          _, True -> Ok([])
          True, False -> walk(storage, full, depth + 1)
          False, False ->
            case path.is_doc(full) {
              True -> Ok([Entry(full, entry.size, entry.mtime_ms)])
              False -> Ok([])
            }
        }
      })
      |> result.map(list.flatten)
  }
}

/// The listing with titles, fonts and tags, at the cost of reading the first
/// 4 KiB of each file.
pub fn list_detailed(
  ws: Workspace,
  folder: String,
) -> Result(List(Summary), DocError) {
  use entries <- result.map(list(ws, folder))
  list.map(entries, summarize(ws, _))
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
        title: option.unwrap(markdown.title_of(doc), plain.title),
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
  case stat.is_dir, stat.size > max_doc_bytes {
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
    title: option.unwrap(markdown.title_of(parsed), path.stem(at)),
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

/// Substring search with `binary:match` over every document, read from
/// storage for this query: exact bytes, except that ASCII letters match in
/// either case.  Title matches first, then by number of occurrences.
pub fn search(
  ws: Workspace,
  query: String,
  limit: Int,
) -> Result(List(Hit), DocError) {
  case string.trim(query) {
    "" -> Error(Invalid("the query is empty"))
    _ -> {
      use entries <- result.map(list(ws, ""))
      list.filter_map(entries, fn(entry) {
        read(ws, entry.path)
        |> result.replace_error(Nil)
        |> result.try(match(_, query))
      })
      |> list.sort(fn(a, b) {
        case a.title_match, b.title_match {
          True, False -> order.Lt
          False, True -> order.Gt
          _, _ ->
            int.compare(b.count, a.count)
            |> order.break_tie(string.compare(a.path, b.path))
        }
      })
      |> list.take(int.clamp(limit, 1, 200))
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
  case bit_array.byte_size(bytes) > max_doc_bytes {
    True -> Error(Invalid("the document is larger than 16 MiB"))
    False -> {
      use _ <- result.try(make_folder(ws, path.split(at).0))
      use _ <- result.try(io(ws.storage.write_atomic(at, bytes)))
      use stat <- result.try(io(ws.storage.stat(at)))
      doc_of(at, bytes, stat.mtime_ms)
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

fn taken(ws: Workspace) -> fn(String) -> Bool {
  fn(candidate) { result.is_ok(ws.storage.stat(candidate)) }
}

/// Where new documents go: a folder that exists is used as it is named, a new
/// one gets slugified segments.
fn target_folder(ws: Workspace, folder: String) -> Result(String, DocError) {
  use plain <- result.try(
    path.check_folder(folder) |> result.map_error(Invalid),
  )
  case plain == "" || result.is_ok(ws.storage.stat(plain)) {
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
  let content =
    markdown.patch_frontmatter(markdown.parse(body), patch)
    |> markdown.serialize
  let at = path.unique(taken(ws), folder, path.slugify(title))
  use doc <- result.map(store(ws, at, content))
  changed(ws, doc, actor)
  announce(ws, "doc.created", actor)
  doc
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
  let at = path.unique(taken(ws), folder, name_slug(name))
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
  use <- exclusive(ws)
  use at <- result.try(checked(at))
  case read(ws, at), base_rev {
    Ok(current), Some(rev) if rev == current.rev ->
      replace(ws, current, content, actor)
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
  use _ <- result.try(check_tags(option.unwrap(tags, [])))
  use at <- result.try(checked(at))
  use current <- result.try(read(ws, at))
  let content =
    markdown.parse(current.content)
    |> markdown.patch_frontmatter(Patch(title:, font:, tags:))
    |> markdown.serialize
  replace(ws, current, content, actor)
}

pub type Moved {
  Moved(from: String, to: String)
}

/// Move `from` to `to`, byte for byte.  `to` is a folder when it ends in `/`
/// (or is empty, the root): the file keeps its name.  Otherwise its last
/// segment is the new name, slugified.  A taken name gets `-2`, `-3`, ...
/// Then `ws.moved(from, to)` lets shares follow.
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
  let free = taken(ws)
  let dest =
    path.unique(
      fn(candidate) { candidate != from && free(candidate) },
      folder,
      name,
    )
  case dest == from {
    True -> Ok(Moved(from, from))
    False -> {
      use _ <- result.try(make_folder(ws, folder))
      use _ <- result.try(io(ws.storage.write_atomic(dest, bytes)))
      use _ <- result.map(io(ws.storage.delete(from)))
      ws.moved(from, dest)
      ws.notify(event.DocMoved(from, dest, rev_of(bytes), actor, ws.now_ms()))
      announce(ws, "doc.moved", actor)
      Moved(from, dest)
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
  use bytes <- result.try(io(ws.storage.read_all(at)))
  let base = utc_stamp(ws.now_ms()) <> "-" <> path.stem(at)
  let name = free_trash_name(ws, base, 1)
  use _ <- result.try(io(ws.storage.mkdir_p(path.trash)))
  use _ <- result.try(io(ws.storage.write_atomic(trash_path(name), bytes)))
  use _ <- result.try(
    io(ws.storage.write_atomic(origin_path(name), <<at:utf8>>)),
  )
  use _ <- result.map(io(ws.storage.delete(at)))
  ws.notify(event.DocDeleted(at, actor, ws.now_ms()))
  announce(ws, "doc.deleted", actor)
  Trashed(name, Some(at), bit_array.byte_size(bytes), ws.now_ms())
}

fn free_trash_name(ws: Workspace, base: String, n: Int) -> String {
  let name = case n {
    1 -> base
    _ -> base <> "-" <> int.to_string(n)
  }
  case ws.storage.stat(trash_path(name)) {
    Ok(_) -> free_trash_name(ws, base, n + 1)
    Error(_) -> name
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
            Ok(Trashed(name, origin(ws, name), entry.size, entry.mtime_ms))
          }
        }
      })
      |> list.sort(fn(a, b) { string.compare(b.name, a.name) })
      |> Ok
  }
}

fn origin(ws: Workspace, name: String) -> Option(String) {
  ws.storage.read_all(origin_path(name))
  |> result.replace_error(Nil)
  |> result.try(bit_array.to_string)
  |> result.try(fn(found) {
    case path.is_doc(found) {
      True -> Ok(found)
      False -> Error(Nil)
    }
  })
  |> option.from_result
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
  let #(folder, slug) = case origin(ws, name) {
    Some(was) -> #(path.split(was).0, path.stem(was))
    // `<timestamp>-<slug>`: the timestamp has no dash.
    None -> #("", case string.split_once(name, "-") {
      Ok(#(_, slug)) if slug != "" -> slug
      _ -> name
    })
  }
  let at = path.unique(taken(ws), folder, slug)
  use _ <- result.try(make_folder(ws, folder))
  use _ <- result.try(io(ws.storage.write_atomic(at, bytes)))
  use _ <- result.try(drop_trashed(ws, name))
  use doc <- result.map(read(ws, at))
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
