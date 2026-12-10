//// Markdown and ZIP import and export.
////
//// An import never trusts a name: documents land under slugified paths and
//// media under their content hash, so nothing in an archive can choose where
//// it is written.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleam/uri
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service.{type DocError, type Workspace}
import kozo/media/asset
import kozo/media/zip.{type ZipError}
import kozo/storage/port

pub type Imported {
  Imported(
    /// The path of each document written, in archive order.
    docs: List(String),
    /// Media files stored (the same file linked twice counts once).
    assets: Int,
    /// What was left as it was, and why.
    warnings: List(String),
  )
}

pub type TransferError {
  Zip(ZipError)
  Doc(DocError)
  /// The file is not UTF-8 text.
  NotText(name: String)
  /// The archive holds no `.md` file.
  NoDocuments
}

pub type File {
  File(name: String, content_type: String, bytes: BitArray)
}

// --- import ------------------------------------------------------------------

/// One `.md` file as a new document in `folder`, named after the file.
pub fn import_markdown(
  ws: Workspace,
  folder folder: String,
  name name: String,
  content content: BitArray,
  actor actor: String,
) -> Result(Imported, TransferError) {
  use text <- result.try(text_of(name, content))
  use doc <- result.map(
    service.add_file(ws, folder, title_of(name), text, actor)
    |> result.map_error(Doc),
  )
  service.announce(ws, "import", actor)
  Imported([doc.path], 0, [])
}

fn text_of(name: String, content: BitArray) -> Result(String, TransferError) {
  let content = case content {
    <<0xEF, 0xBB, 0xBF, rest:bits>> -> rest
    other -> other
  }
  bit_array.to_string(content) |> result.replace_error(NotText(name))
}

/// A file name without `.md` or `.markdown`.
fn title_of(name: String) -> String {
  let name = path.split(name).1
  let lower = string.lowercase(name)
  case string.ends_with(lower, ".markdown"), string.ends_with(lower, ".md") {
    True, _ -> string.drop_end(name, 9)
    _, True -> string.drop_end(name, 3)
    _, _ -> name
  }
}

fn is_markdown(name: String) -> Bool {
  let lower = string.lowercase(name)
  string.ends_with(lower, ".md") || string.ends_with(lower, ".markdown")
}

/// Hidden files and what macOS adds to an archive.
fn is_junk(name: String) -> Bool {
  string.split(name, "/")
  |> list.any(fn(s) { string.starts_with(s, ".") || s == "__MACOSX" })
}

/// Every `.md` of the archive as a new document under `folder`, keeping the
/// archive's folders.  Images and videos the documents link to by a relative
/// path are stored as assets and the links rewritten to
/// `assets/<h0..2>/<sha256>.<ext>`; a link to anything else stays as it is and
/// is reported.
///
/// The archive is checked whole first (`zip.open`), then its documents go
/// through one at a time: a file's bytes are inflated when it is written or
/// linked, and dropped after, so what is held is the archive and one document.
pub fn import_zip(
  ws: Workspace,
  folder folder: String,
  archive archive: BitArray,
  limits limits: zip.Limits,
  actor actor: String,
) -> Result(Imported, TransferError) {
  use checked <- result.try(zip.open(archive, limits) |> result.map_error(Zip))
  let files =
    zip.files(checked)
    |> list.map(fn(f) { #(zip.name(f), f) })
    |> list.filter(fn(f) { !is_junk(f.0) })
    |> strip_common_root
  let #(documents, others) = list.partition(files, fn(f) { is_markdown(f.0) })
  let others = dict.from_list(others)
  let storage = ws.storage
  case documents {
    [] -> Error(NoDocuments)
    _ -> {
      let #(done, placed) =
        list.fold(documents, #(Imported([], 0, []), []), fn(acc, document) {
          let #(done, placed) = acc
          let #(name, member) = document
          let #(dir, file) = path.split(name)
          let skipped = fn(why) {
            #(
              Imported(..done, warnings: [
                name <> ": " <> why <> ", skipped",
                ..done.warnings
              ]),
              placed,
            )
          }
          case text_of(name, zip.contents(member)) {
            Error(_) -> skipped("not UTF-8 text")
            Ok(text) -> {
              let #(text, stored, warnings) =
                relink(text, fn(src) {
                  case find_linked(others, dir, src) {
                    Error(_) -> Error(Nil)
                    Ok(#(linked, media)) ->
                      case asset.put(storage, zip.contents(media)) {
                        Ok(a) -> Ok(Ok(asset.path_of(a.hash, a.ext)))
                        Error(asset.Unsupported) ->
                          Ok(Error(
                            linked
                            <> ": not a supported image or video, link left as it was",
                          ))
                        Error(_) ->
                          Ok(Error(
                            linked
                            <> ": could not be stored, link left as it was",
                          ))
                      }
                  }
                })
              case
                service.add_file(
                  ws,
                  path.join(folder, dir),
                  title_of(file),
                  text,
                  actor,
                )
              {
                Ok(doc) -> #(
                  Imported(
                    ..done,
                    docs: [doc.path, ..done.docs],
                    warnings: list.append(list.reverse(warnings), done.warnings),
                  ),
                  list.append(stored, placed),
                )
                Error(service.Invalid(reason)) -> skipped(reason)
                Error(_) -> skipped("could not be written")
              }
            }
          }
        })
      service.announce(ws, "import", actor)
      Ok(Imported(
        docs: list.reverse(done.docs),
        assets: list.length(list.unique(placed)),
        warnings: list.unique(list.reverse(done.warnings)),
      ))
    }
  }
}

/// `Export-123/a.md`, `Export-123/img/x.png` -> `a.md`, `img/x.png`.
fn strip_common_root(files: List(#(String, a))) -> List(#(String, a)) {
  let roots =
    list.map(files, fn(f) {
      case string.split_once(f.0, "/") {
        Ok(#(root, _)) -> Ok(root)
        Error(_) -> Error(Nil)
      }
    })
  case list.unique(roots) {
    [Ok(root)] ->
      list.map(files, fn(f) {
        #(string.drop_start(f.0, string.length(root) + 1), f.1)
      })
    _ -> files
  }
}

/// The archive member a link in a document in `dir` points to: relative to the
/// document, else to the archive root.
fn find_linked(
  others: Dict(String, a),
  dir: String,
  src: String,
) -> Result(#(String, a), Nil) {
  let external =
    string.contains(src, "://")
    || string.starts_with(src, "data:")
    || string.starts_with(src, "#")
    || string.starts_with(src, "//")
  use <- bool_guard(!external)
  let src = case string.split_once(src, "#") {
    Ok(#(before, _)) -> before
    Error(_) -> src
  }
  let src = case string.split_once(src, "?") {
    Ok(#(before, _)) -> before
    Error(_) -> src
  }
  let decoded = uri.percent_decode(src) |> result.unwrap(src)
  [normalize(path.join(dir, decoded)), normalize(decoded)]
  |> list.find_map(fn(candidate) {
    use name <- result.try(candidate)
    dict.get(others, name) |> result.map(fn(bytes) { #(name, bytes) })
  })
}

fn bool_guard(ok: Bool, then: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  case ok {
    True -> then()
    False -> Error(Nil)
  }
}

/// Resolve `.` and `..`; a path that climbs out of the root is no path.
fn normalize(name: String) -> Result(String, Nil) {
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

/// Rewrite the destinations of `![alt](dest)` in prose (not in code or raw
/// blocks).  `place(dest)` answers `Error(Nil)` to leave a link alone,
/// `Ok(Ok(new))` to rewrite it, `Ok(Error(warning))` to leave it and say why.
/// Returns the new source, the destinations written, and the warnings.
fn relink(
  source: String,
  place: fn(String) -> Result(Result(String, String), Nil),
) -> #(String, List(String), List(String)) {
  case string.contains(source, "![") {
    // Nothing to rewrite: the source as it is (`serialize(parse(md)) == md`).
    False -> #(source, [], [])
    True -> relink_blocks(source, place)
  }
}

/// `relink` by blocks, for any source.  On one without `![` it gives the
/// source back byte for byte, which `relink` takes for granted
/// (`markdown_differential_test` holds it to that).
@internal
pub fn relink_blocks(
  source: String,
  place: fn(String) -> Result(Result(String, String), Nil),
) -> #(String, List(String), List(String)) {
  let doc = markdown.parse(source)
  let head = option_raw(doc.frontmatter)
  let #(parts, placed, warnings) =
    list.fold(doc.blocks, #([], [], []), fn(acc, block) {
      let #(parts, placed, warnings) = acc
      case block.block {
        markdown.CodeBlock(..) | markdown.RawBlock -> #(
          [block.raw, ..parts],
          placed,
          warnings,
        )
        _ -> {
          let #(raw, placed, warnings) =
            relink_text(block.raw, place, placed, warnings)
          #([raw, ..parts], placed, warnings)
        }
      }
    })
  #(head <> string.concat(list.reverse(parts)), placed, list.reverse(warnings))
}

fn option_raw(front: option.Option(markdown.Frontmatter)) -> String {
  case front {
    option.Some(f) -> f.raw
    option.None -> ""
  }
}

fn relink_text(
  text: String,
  place: fn(String) -> Result(Result(String, String), Nil),
  placed: List(String),
  warnings: List(String),
) -> #(String, List(String), List(String)) {
  let unchanged = #(text, placed, warnings)
  case string.split_once(text, "![") {
    Error(_) -> unchanged
    Ok(#(before, rest)) -> {
      let skip = fn() {
        let #(rest, placed, warnings) =
          relink_text(rest, place, placed, warnings)
        #(before <> "![" <> rest, placed, warnings)
      }
      case string.split_once(rest, "](") {
        Error(_) -> unchanged
        Ok(#(alt, after)) ->
          case string.contains(alt, "!["), string.split_once(after, ")") {
            // The `![` found opens no link; the next one may.
            True, _ | _, Error(_) -> skip()
            False, Ok(#(dest, tail)) -> {
              let #(src, title) = case string.split_once(dest, " ") {
                Ok(#(src, title)) -> #(src, " " <> title)
                Error(_) -> #(dest, "")
              }
              let #(new, placed, warnings) = case place(src) {
                Ok(Ok(new)) -> #(new, [new, ..placed], warnings)
                Ok(Error(warning)) -> #(src, placed, [warning, ..warnings])
                Error(_) -> #(src, placed, warnings)
              }
              let #(tail, placed, warnings) =
                relink_text(tail, place, placed, warnings)
              #(
                before <> "![" <> alt <> "](" <> new <> title <> ")" <> tail,
                placed,
                warnings,
              )
            }
          }
      }
    }
  }
}

// --- export ------------------------------------------------------------------

/// The document's file, byte for byte.
pub fn export_markdown(ws: Workspace, ref: String) -> Result(File, DocError) {
  use doc <- result.map(service.get(ws, ref))
  File(path.split(doc.path).1, "text/markdown; charset=utf-8", <<
    doc.content:utf8,
  >>)
}

/// The document and every asset it mentions, at the paths the links expect.
pub fn export_doc_zip(ws: Workspace, ref: String) -> Result(File, DocError) {
  use doc <- result.try(service.get(ws, ref))
  let name = path.split(doc.path).1
  let files = [#(name, <<doc.content:utf8>>), ..assets(ws.storage, doc.assets)]
  use bytes <- result.map(
    zip.create(files) |> result.map_error(service.Invalid),
  )
  File(path.stem(name) <> ".zip", "application/zip", bytes)
}

/// Every document at its path, and every asset any of them mentions.
/// `.trash/` is not part of an export.
pub fn export_workspace_zip(ws: Workspace) -> Result(File, DocError) {
  // The export is the whole workspace: it reads every document anyway.
  use #(_, entries) <- result.try(service.scan_all(ws))
  let documents =
    list.filter_map(entries, fn(e) {
      ws.storage.read_all(e.path) |> result.map(fn(bytes) { #(e.path, bytes) })
    })
  let mentioned =
    list.flat_map(documents, fn(d) {
      bit_array.to_string(d.1)
      |> result.map(markdown.asset_refs)
      |> result.unwrap([])
    })
    |> list.unique
  use bytes <- result.map(
    zip.create(list.append(documents, assets(ws.storage, mentioned)))
    |> result.map_error(service.Invalid),
  )
  File("workspace.zip", "application/zip", bytes)
}

fn assets(
  storage: port.Storage,
  refs: List(#(String, String)),
) -> List(#(String, BitArray)) {
  list.filter_map(refs, fn(ref) {
    let at = asset.path_of(ref.0, ref.1)
    storage.read_all(at) |> result.map(fn(bytes) { #(at, bytes) })
  })
}
