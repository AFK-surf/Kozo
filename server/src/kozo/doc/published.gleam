//// A read-only workspace file view backed by one published sync commit.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/auth/signing.{type Keyring}
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service
import kozo/media/archive
import kozo/media/asset
import kozo/media/stage
import kozo/storage/path as storage_path
import kozo/storage/port.{type Entry, type Stat, type Storage, type StorageError}
import kozo/store/model as account
import kozo/sync/content
import kozo/sync/data
import kozo/sync/model
import kozo/sync/state.{type View}

/// Revalidate an in-progress read without changing its original source.
pub fn authorize_cursor(
  root: Storage,
  workspace_id: String,
  actor: model.Actor,
  at: model.Cursor,
) -> Result(View, Problem) {
  use current <- result.try(state.current(
    root,
    workspace_id,
    actor,
    account.Member,
  ))
  use _ <- result.map(state.verify_cursor(current, at))
  current
}

pub fn files(view: View, originals: Storage) -> Storage {
  port.Storage(
    list: list_directory(view, _),
    stat: fn(at) {
      case at {
        "assets/" <> _ -> asset_file(view, at) |> result.try(originals.stat)
        _ -> stat(view, at)
      }
    },
    read_range: fn(at, offset, count) {
      case at {
        "assets/" <> _ -> {
          use at <- result.try(asset_file(view, at))
          originals.read_range(at, offset, count)
        }
        _ -> read_range(view, at, offset, count)
      }
    },
    read_all: fn(at) {
      case at {
        "assets/" <> _ -> asset_file(view, at) |> result.try(originals.read_all)
        _ -> read(view, at)
      }
    },
    write_atomic: fn(_, _) { Error(port.PermissionDenied) },
    delete: fn(_) { Error(port.PermissionDenied) },
    mkdir_p: fn(_) { Error(port.PermissionDenied) },
    test_connection: fn() { Ok("published workspace") },
    open_temp_write: fn(_) { Error(port.PermissionDenied) },
    publication: port.PublicationUnsupported,
    read_head: fn(_) { Error(port.UnsupportedPublication) },
    publish: fn(_, _, _) { Error(port.PermissionDenied) },
  )
}

fn asset_file(view: View, at: String) -> Result(String, StorageError) {
  let #(_, name) = path.split(at)
  use #(hash, ext) <- result.try(
    string.split_once(name, ".") |> result.replace_error(port.NotFound),
  )
  case at == asset.path_of(hash, ext) {
    True ->
      state.asset(view, hash, ext)
      |> result.map(fn(found) { found.payload_path })
      |> result.map_error(storage_error)
    False -> Error(port.NotFound)
  }
}

/// Compatibility storage consumers may request a whole directory. Sync
/// listings with a page budget use the engine's page directly.
fn list_directory(view: View, at: String) -> Result(List(Entry), StorageError) {
  use at <- result.try(storage_path.check(at))
  use parent <- result.try(
    folder_id(view, at) |> result.map_error(storage_error),
  )
  collect_children(view, at, parent, None, [])
}

fn collect_children(
  view: View,
  folder: String,
  parent: String,
  after: Option(String),
  collected: List(Entry),
) -> Result(List(Entry), StorageError) {
  use page <- result.try(
    state.children(view, parent, after, 100)
    |> result.map_error(storage_error),
  )
  let collected =
    list.fold(page.items, collected, fn(entries, object) {
      [
        port.Entry(
          path: path.join(folder, object.name),
          is_dir: object.kind == model.Folder,
          size: object.size,
          mtime_ms: object.updated_at,
        ),
        ..entries
      ]
    })
  case page.next {
    None -> Ok(list.reverse(collected))
    Some(_) -> collect_children(view, folder, parent, page.next, collected)
  }
}

pub fn folder_id(view: View, at: String) -> Result(String, Problem) {
  case at {
    "" -> Ok("")
    _ -> {
      use object <- result.try(state.at_path(view, at))
      case object.kind, object.deleted_at {
        model.Folder, None -> Ok(object.id)
        _, _ -> Error(problem.Missing("no such folder"))
      }
    }
  }
}

type Position {
  Position(parent: String, folder: String, after: Option(String))
}

/// Walk only enough indexed children to produce a page. A signed cursor
/// pins one traversal position to the caller, directory and commit. Ancestor
/// positions come from the published tree, so cursor size has no stack term.
pub fn list_page(
  view: View,
  keys: Keyring,
  user_id: String,
  folder: String,
  recursive: Bool,
  limit: Int,
  cursor: Option(String),
) -> Result(service.Page, Problem) {
  let scope =
    json.object([
      #("type", json.string("kozo.doc.list.v1")),
      #("user", json.string(user_id)),
      #("workspace", json.string(state.workspace(view).id)),
      #("folder", json.string(folder)),
      #("recursive", json.bool(recursive)),
    ])
    |> json.to_string
  let commit = state.cursor(view).commit_id
  use position <- result.try(case cursor {
    None -> folder_id(view, folder) |> result.map(Position(_, folder, None))
    Some(token) -> parse_position(keys, token, scope, commit)
  })
  use #(entries, rest) <- result.map(
    walk(view, Some(position), folder, recursive, limit, []),
  )
  let next = option.map(rest, position_token(keys, scope, commit, _))
  service.Page(
    folders: list.filter_map(entries, fn(entry) {
      case entry.is_dir {
        True -> Ok(service.Folder(entry.path, path.split(entry.path).1))
        False -> Error(Nil)
      }
    }),
    docs: list.filter_map(entries, fn(entry) {
      case entry.is_dir {
        True -> Error(Nil)
        False -> Ok(service.Entry(entry.path, entry.size, entry.mtime_ms))
      }
    }),
    next_cursor: next,
    has_more: next != None,
  )
}

fn walk(
  view: View,
  position: Option(Position),
  root: String,
  recursive: Bool,
  remaining: Int,
  entries: List(Entry),
) -> Result(#(List(Entry), Option(Position)), Problem) {
  case position, remaining {
    None, _ | _, 0 -> Ok(#(list.reverse(entries), position))
    Some(current), _ -> {
      let step = int.min(remaining, 100)
      use page <- result.try(state.children(
        view,
        current.parent,
        current.after,
        step,
      ))
      let children =
        list.take_while(page.items, fn(object) {
          !recursive || object.kind != model.Folder
        })
      let add = fn(entries, object) {
        [entry_of(current.folder, object), ..entries]
      }
      let entries = list.fold(children, entries, add)
      let remaining = remaining - list.length(children)
      case list.drop(page.items, list.length(children)) {
        [folder, ..] -> {
          let sub =
            Position(folder.id, path.join(current.folder, folder.name), None)
          walk(
            view,
            Some(sub),
            root,
            recursive,
            remaining - 1,
            add(entries, folder),
          )
        }
        [] -> {
          use next <- result.try(case page.next {
            Some(_) -> Ok(Some(Position(..current, after: page.next)))
            None -> next_ancestor(view, current, root)
          })
          walk(view, next, root, recursive, remaining, entries)
        }
      }
    }
  }
}

/// Resume at the first ancestor with siblings still to list. Every step
/// follows the pinned directory's parent and uses its child index.
fn next_ancestor(
  view: View,
  current: Position,
  root: String,
) -> Result(Option(Position), Problem) {
  case current.folder == root {
    True -> Ok(None)
    False -> {
      use child <- result.try(state.object(view, current.parent))
      let after = Some(state.child_key(child.parent, child.name))
      let parent = Position(child.parent, path.split(current.folder).0, after)
      use siblings <- result.try(state.children(view, parent.parent, after, 1))
      case siblings.items {
        [] -> next_ancestor(view, parent, root)
        _ -> Ok(Some(parent))
      }
    }
  }
}

/// The compatibility move response counts documents in the moved subtree.
pub fn count_docs(view: View, folder: String) -> Result(Int, Problem) {
  use at <- result.try(state.path_of(view, folder))
  count_pages(view, Some(Position(folder, at, None)), at, 0)
}

fn count_pages(
  view: View,
  position: Option(Position),
  root: String,
  count: Int,
) -> Result(Int, Problem) {
  case position {
    None -> Ok(count)
    Some(_) -> {
      use #(entries, next) <- result.try(
        walk(view, position, root, True, 100, []),
      )
      count_pages(
        view,
        next,
        root,
        count + list.count(entries, fn(entry) { !entry.is_dir }),
      )
    }
  }
}

fn entry_of(folder: String, object: model.Object) -> Entry {
  port.Entry(
    path.join(folder, object.name),
    object.kind == model.Folder,
    object.size,
    object.updated_at,
  )
}

fn position_token(
  keys: Keyring,
  scope: String,
  commit: String,
  position: Position,
) -> String {
  json.object([
    #("scope", json.string(scope)),
    #("commit", json.string(commit)),
    #("parent", json.string(position.parent)),
    #("folder", json.string(position.folder)),
    #("after", json.nullable(position.after, json.string)),
  ])
  |> json.to_string
  |> signing.sign(keys, _)
}

fn parse_position(
  keys: Keyring,
  token: String,
  scope: String,
  commit: String,
) -> Result(Position, Problem) {
  let decoder = {
    use scope <- decode.field("scope", decode.string)
    use commit <- decode.field("commit", decode.string)
    use parent <- decode.field("parent", decode.string)
    use folder <- decode.field("folder", decode.string)
    use after <- decode.field("after", decode.optional(decode.string))
    decode.success(#(scope, commit, Position(parent, folder, after)))
  }
  let invalid = problem.Invalid("Invalid synchronized directory cursor.")
  use text <- result.try(
    signing.verify(keys, token) |> result.replace_error(invalid),
  )
  use #(token_scope, at, position) <- result.try(
    json.parse(text, decoder) |> result.replace_error(invalid),
  )
  case token_scope == scope, at == commit {
    False, _ -> Error(invalid)
    True, False ->
      Error(problem.Conflict("The workspace changed; start a new listing."))
    True, True -> Ok(position)
  }
}

fn stat(view: View, at: String) -> Result(Stat, StorageError) {
  use at <- result.try(storage_path.check(at))
  case at {
    "" -> Ok(port.Stat(0, 0, True))
    _ -> {
      use object <- result.map(live(view, at))
      port.Stat(object.size, object.updated_at, object.kind == model.Folder)
    }
  }
}

fn live(view: View, at: String) -> Result(model.Object, StorageError) {
  use object <- result.try(
    state.at_path(view, at) |> result.map_error(storage_error),
  )
  case object.deleted_at {
    None -> Ok(object)
    Some(_) -> Error(port.NotFound)
  }
}

fn read(view: View, at: String) -> Result(BitArray, StorageError) {
  use object <- result.try(document(view, at))
  state.body(view, object.id) |> result.map_error(storage_error)
}

fn read_range(
  view: View,
  at: String,
  offset: Int,
  count: Int,
) -> Result(BitArray, StorageError) {
  use object <- result.try(document(view, at))
  state.body_range(view, object.id, object.body_hash, offset, count)
  |> result.map_error(storage_error)
}

fn document(view: View, at: String) -> Result(model.Object, StorageError) {
  use at <- result.try(storage_path.check(at))
  use object <- result.try(live(view, at))
  case object.kind {
    model.Document -> Ok(object)
    model.Folder -> Error(port.NotFound)
  }
}

pub fn storage_error(error: Problem) -> StorageError {
  case error {
    problem.Missing(_) -> port.NotFound
    problem.Forbidden(_) | problem.Unauthenticated(_) -> port.PermissionDenied
    problem.Invalid(message) -> port.InvalidPath(message)
    problem.Conflict(_) -> port.AlreadyExists
    problem.OutcomeUnknown(message) -> port.OutcomeUnknown(message)
    problem.PreconditionRequired(_) -> port.PreconditionFailed
    problem.Unavailable(message) -> port.ConnectionFailed(message)
    problem.WorkspaceUpgrading ->
      port.ConnectionFailed("workspace is upgrading")
  }
}

/// Build a verified archive of either one published document or a fixed
/// workspace. The caller provides actor-scoped destination storage.
pub fn export_zip(
  view: View,
  originals: Storage,
  output: Storage,
  destination: String,
  document: Option(String),
  authorize: fn() -> Result(Nil, Problem),
) -> Result(stage.Source, Problem) {
  use _ <- result.try(authorize())
  let output =
    port.Storage(..output, open_temp_write: fn(directory) {
      use handle <- result.map(output.open_temp_write(directory))
      port.WriteHandle(..handle, commit: fn(path) {
        case authorize() {
          Ok(Nil) -> handle.commit(path)
          Error(error) -> {
            handle.abort()
            Error(storage_error(error))
          }
        }
      })
    })
  archive.prepare(output, destination, fn(writer) {
    use writer <- result.try(case document {
      None -> {
        use writer <- result.try(archive_objects(view, writer, None, authorize))
        use writer <- result.try(archive_assets(
          originals,
          writer,
          None,
          fn(after, limit) { state.assets(view, after, limit) },
          authorize,
        ))
        archive_assets(
          originals,
          writer,
          None,
          fn(after, limit) { state.retained_assets(view, after, limit) },
          authorize,
        )
      }
      Some(id) -> {
        use object <- result.try(
          state.object(view, id) |> result.map_error(archive_problem),
        )
        use _ <- result.try(case object.kind, object.deleted_at {
          model.Document, None -> Ok(Nil)
          _, _ ->
            Error(
              archive_problem(problem.Missing("No live document to export.")),
            )
        })
        use rows <- result.try(
          state.object_entries(view, [object], fn(_) { True })
          |> result.map_error(archive_problem),
        )
        let assert [row] = rows
        use #(writer, references) <- result.try(archive_object(
          view,
          writer,
          row,
          authorize,
        ))
        list.try_fold(references, writer, fn(writer, found) {
          archive_asset(originals, writer, found, authorize)
        })
      }
    })
    use _ <- result.map(authorize() |> result.map_error(archive_problem))
    writer
  })
  |> result.map_error(export_problem)
}

fn archive_objects(
  view: View,
  writer: archive.Writer,
  after: Option(String),
  authorize: fn() -> Result(Nil, Problem),
) -> Result(archive.Writer, archive.Error) {
  use _ <- result.try(authorize() |> result.map_error(archive_problem))
  use page <- result.try(
    state.objects(view, after, 100) |> result.map_error(archive_problem),
  )
  use rows <- result.try(
    state.object_entries(view, page.items, fn(_) { True })
    |> result.map_error(archive_problem),
  )
  use writer <- result.try(
    list.try_fold(rows, writer, fn(writer, row) {
      use #(writer, _) <- result.map(archive_object(
        view,
        writer,
        row,
        authorize,
      ))
      writer
    }),
  )
  use _ <- result.try(authorize() |> result.map_error(archive_problem))
  case page.next {
    None -> Ok(writer)
    Some(_) -> archive_objects(view, writer, page.next, authorize)
  }
}

fn archive_object(
  view: View,
  writer: archive.Writer,
  row: state.ObjectEntry,
  authorize: fn() -> Result(Nil, Problem),
) -> Result(#(archive.Writer, List(model.Asset)), archive.Error) {
  let object = row.object
  case object.kind, object.deleted_at {
    model.Folder, Some(_) -> Ok(#(writer, []))
    model.Folder, None -> {
      use at <- result.try(option.to_result(
        row.path,
        archive.Missing(object.name),
      ))
      use writer <- result.map(archive.add_directory(writer, at))
      #(writer, [])
    }
    model.Document, deleted_at -> {
      use at <- result.try(case deleted_at {
        Some(_) -> Ok(path.trash <> "/" <> object.id <> ".md")
        None -> option.to_result(row.path, archive.Missing(object.name))
      })
      use index <- result.try(option.to_result(
        row.body_index,
        archive.Missing(at),
      ))
      // Use windows of about one MiB without straddling stored chunks.
      let window = content.chunk_bytes * 20
      let large = object.size > window
      use bytes <- result.try(
        case large {
          False ->
            content.range(
              view.storage,
              index,
              object.body_hash,
              object.size,
              0,
              object.size,
            )
          True -> {
            use bytes <- result.try(export_body_chunks(
              view,
              object,
              index,
              window,
              0,
              [],
              authorize,
            ))
            case data.hash(bytes) == object.body_hash {
              True -> Ok(bytes)
              False -> Error(data.corrupt("stored Markdown digest differs"))
            }
          }
        }
        |> result.map_error(archive_problem),
      )
      use references <- result.try(export_references(view, at, object, bytes))
      use writer <- result.map(archive.add(
        writer,
        at,
        object.body_hash,
        stage.Source(object.size, fn(offset, length) {
          use _ <- result.try(case large {
            True -> authorize() |> result.map_error(storage_error)
            False -> Ok(Nil)
          })
          bit_array.slice(bytes, offset, length)
          |> result.replace_error(port.IoError("invalid export Markdown range"))
        }),
      ))
      #(writer, references)
    }
  }
}

fn export_body_chunks(
  view: View,
  object: model.Object,
  index: String,
  window: Int,
  offset: Int,
  chunks: List(BitArray),
  authorize: fn() -> Result(Nil, Problem),
) -> Result(BitArray, Problem) {
  case offset == object.size {
    True -> Ok(bit_array.concat(list.reverse(chunks)))
    False -> {
      use _ <- result.try(authorize())
      let length = int.min(window, object.size - offset)
      use part <- result.try(content.range(
        view.storage,
        index,
        object.body_hash,
        object.size,
        offset,
        length,
      ))
      export_body_chunks(
        view,
        object,
        index,
        window,
        offset + length,
        [part, ..chunks],
        authorize,
      )
    }
  }
}

fn export_references(
  view: View,
  at: String,
  object: model.Object,
  bytes: BitArray,
) -> Result(List(model.Asset), archive.Error) {
  use contents <- result.try(
    bit_array.to_string(bytes)
    |> result.replace_error(archive.BadContents(at)),
  )
  use assets <- result.map(
    list.try_fold(markdown.asset_refs(contents), [], fn(assets, reference) {
      let #(hash, ext) = reference
      use missing <- result.try(
        state.document_missing_asset(view, object.id, hash, ext)
        |> result.map_error(archive_problem),
      )
      case missing {
        True -> Ok(assets)
        False -> {
          use found <- result.map(
            state.asset(view, hash, ext)
            |> result.map_error(fn(error) {
              case error {
                problem.Missing(_) ->
                  archive.Missing(
                    at <> " references " <> asset.path_of(hash, ext),
                  )
                _ -> archive_problem(error)
              }
            }),
          )
          [found, ..assets]
        }
      }
    }),
  )
  list.reverse(assets)
}

fn archive_assets(
  originals: Storage,
  writer: archive.Writer,
  after: Option(String),
  load: fn(Option(String), Int) -> Result(model.Page(model.Asset), Problem),
  authorize: fn() -> Result(Nil, Problem),
) -> Result(archive.Writer, archive.Error) {
  use _ <- result.try(authorize() |> result.map_error(archive_problem))
  use page <- result.try(load(after, 100) |> result.map_error(archive_problem))
  use writer <- result.try(
    list.try_fold(page.items, writer, fn(writer, asset) {
      archive_asset(originals, writer, asset, authorize)
    }),
  )
  use _ <- result.try(authorize() |> result.map_error(archive_problem))
  case page.next {
    None -> Ok(writer)
    Some(_) -> archive_assets(originals, writer, page.next, load, authorize)
  }
}

fn archive_asset(
  originals: Storage,
  writer: archive.Writer,
  found: model.Asset,
  authorize: fn() -> Result(Nil, Problem),
) -> Result(archive.Writer, archive.Error) {
  archive.add(
    writer,
    asset.path_of(found.sha256, found.ext),
    found.sha256,
    stage.Source(found.size, fn(offset, length) {
      use _ <- result.try(authorize() |> result.map_error(storage_error))
      originals.read_range(found.payload_path, offset, length)
    }),
  )
}

fn archive_problem(error: Problem) -> archive.Error {
  archive.Storage(storage_error(error))
}

fn export_problem(error: archive.Error) -> Problem {
  case error {
    archive.InvalidName(name) ->
      problem.Invalid("Invalid export path: " <> name)
    archive.CollidingNames(first, second) ->
      problem.Conflict("Export paths collide: " <> first <> " and " <> second)
    archive.Missing(name) ->
      problem.Unavailable("Missing export file: " <> name)
    archive.BadContents(name) ->
      problem.Unavailable("Export bytes failed verification: " <> name)
    archive.Storage(reason) -> problem.storage_problem(reason)
  }
}
