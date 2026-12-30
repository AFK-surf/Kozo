//// Markdown and ZIP import and export.
////
//// An import never trusts a name: documents land under slugified paths and
//// media under their content hash, so nothing in an archive can choose where
//// it is written.

import gleam/bit_array
import gleam/dict
import gleam/list
import gleam/result
import gleam/string
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service.{type DocError, type Workspace}
import kozo/media/asset
import kozo/media/relink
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
  actor actor: String,
) -> Result(Imported, TransferError) {
  use checked <- result.try(
    zip.open(archive, zip.default_limits) |> result.map_error(Zip),
  )
  let files =
    zip.files(checked)
    |> list.map(fn(f) { #(zip.name(f), f) })
    |> list.filter(fn(f) { !relink.is_junk(f.0) })
    |> relink.strip_common_root
  let #(documents, others) =
    list.partition(files, fn(f) { relink.is_markdown(f.0) })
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
                relink.relink(text, fn(src) {
                  case relink.find_linked(others, dir, src) {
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
