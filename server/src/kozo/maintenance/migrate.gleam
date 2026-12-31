//// Legacy files remain in the old layout. Only the engine can activate
//// the new workspace format, after comparison with a pinned candidate.

import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/doc/path
import kozo/doc/service
import kozo/maintenance/legacy.{type Plan}
import kozo/maintenance/tree
import kozo/media/stage
import kozo/storage/port.{type Storage}
import kozo/storage/verified_read
import kozo/store/id
import kozo/store/workspace_record.{type Origin}
import kozo/sync/engine.{type Prepared}
import kozo/sync/model
import kozo/sync/reachability
import kozo/sync/records
import kozo/sync/state.{type View}

pub fn plan(root: Storage, workspace_id: String) -> Result(Plan, String) {
  use active <- result.try(
    state.probe(root, workspace_id) |> result.map_error(string.inspect),
  )
  case active {
    Some(_) -> Error("workspace already has an active sync format")
    None -> legacy.read(root, workspace_id)
  }
}

pub type Step {
  More
  Verified(View)
}

/// Bound the pending transaction independently of the number and size of
/// documents in the legacy workspace. Large originals stream from storage.
const batch_items = 128

const batch_bytes = 4_194_304

type Item {
  Item(bytes: Int, load: fn() -> Result(model.MigrationItem, Problem))
}

pub fn run(
  root: Storage,
  origin: Origin,
  plan: Plan,
  all_batches: Bool,
) -> Result(Step, Problem) {
  let storage = legacy.source(root, plan.workspace.id)
  use prepared <- result.try(engine.prepare_migration(root, origin, plan.digest))
  let items = items(storage, plan)
  let offset = engine.migration_offset(prepared)
  use _ <- result.try(case offset <= list.length(items) {
    True -> Ok(Nil)
    False ->
      Error(problem.Unavailable(
        "migration checkpoint exceeds its source inventory",
      ))
  })
  run_batches(
    root,
    origin,
    plan,
    prepared,
    list.drop(items, offset),
    all_batches,
  )
}

fn run_batches(
  root: Storage,
  origin: Origin,
  plan: Plan,
  prepared: Prepared,
  items: List(Item),
  all_batches: Bool,
) -> Result(Step, Problem) {
  case items {
    [] -> {
      use candidate <- result.try(engine.finish_migration(prepared))
      let view = engine.prepared_view(candidate)
      use _ <- result.try(compare(view, plan, True))
      use current <- result.try(
        legacy.read_known(root, origin.workspace)
        |> result.map_error(problem.Unavailable),
      )
      case current.digest == plan.digest {
        True -> Ok(Verified(view))
        False -> Error(problem.Conflict("migration_source_changed"))
      }
    }
    _ -> {
      use #(batch, remaining) <- result.try(load_batch(items, [], 0, 0))
      use prepared <- result.try(engine.import_items(prepared, batch))
      use prepared <- result.try(engine.checkpoint_migration(prepared))
      case all_batches {
        True ->
          run_batches(root, origin, plan, prepared, remaining, all_batches)
        False -> Ok(More)
      }
    }
  }
}

fn load_batch(
  items: List(Item),
  batch: List(model.MigrationItem),
  count: Int,
  bytes: Int,
) -> Result(#(List(model.MigrationItem), List(Item)), Problem) {
  case items {
    [] -> Ok(#(list.reverse(batch), []))
    [item, ..]
      if count >= batch_items
      || { count > 0 && bytes + item.bytes > batch_bytes }
    -> Ok(#(list.reverse(batch), items))
    [item, ..rest] -> {
      use item_value <- result.try(item.load())
      load_batch(rest, [item_value, ..batch], count + 1, bytes + item.bytes)
    }
  }
}

fn stable_id(plan: Plan, kind: String, at: String) -> String {
  // Within this approved source generation, retries of the same migration
  // give an unchanged legacy object the same ID.
  "obj_"
  <> id.sha256_hex(
    plan.workspace.id <> ":" <> plan.digest <> ":" <> kind <> ":" <> at,
  )
}

fn folder_id(plan: Plan, at: String) -> String {
  case at {
    "" -> ""
    _ -> stable_id(plan, "folder", at)
  }
}

fn items(storage: Storage, plan: Plan) -> List(Item) {
  let folders =
    list.map(plan.folders, fn(folder) {
      let #(parent, name) = path.split(folder.path)
      Item(0, fn() {
        Ok(model.ImportFolder(
          folder_id(plan, folder.path),
          folder_id(plan, parent),
          name,
        ))
      })
    })
  let media =
    list.map(plan.media, fn(media) {
      Item(media.size, fn() {
        let record = asset_record(media)
        use _ <- result.try(case storage.stat(media.path) {
          Ok(port.Stat(size:, is_dir: False, ..)) if size == media.size ->
            Ok(Nil)
          Ok(_) | Error(port.NotFound) ->
            Error(problem.Conflict("migration_source_changed"))
          Error(reason) -> Error(problem.storage_problem(reason))
        })
        use _ <- result.map(copy_media(storage, media, record.payload_path))
        model.ImportAsset(record)
      })
    })
  let documents =
    list.map(plan.documents, fn(doc) {
      Item(doc.size, fn() {
        use bytes <- result.map(read_verified(storage, doc))
        let #(parent, name) = path.split(doc.path)
        model.ImportDocument(
          stable_id(plan, "document", doc.path),
          folder_id(plan, parent),
          name,
          bytes,
          doc.mtime_ms,
        )
      })
    })
  let trash =
    list.map(plan.trash, fn(entry) {
      Item(entry.file.size, fn() {
        use bytes <- result.map(read_verified(storage, entry.file))
        model.ImportTrash(
          stable_id(plan, "trash", entry.file.path),
          option.map(entry.original_path, path.split),
          bytes,
          entry.deleted_at_ms,
        )
      })
    })
  let shares =
    list.filter_map(plan.shares, fn(link) {
      use _ <- result.map(link.target_rev)
      let share = link.share
      Item(0, fn() {
        Ok(
          model.ImportShare(model.Share(
            share.token,
            model.Target(stable_id(plan, "document", share.path), 1),
            share.created_by,
            share.created_at,
          )),
        )
      })
    })
  list.flatten([folders, media, documents, trash, shares])
}

fn copy_media(
  storage: Storage,
  media: legacy.Media,
  destination: String,
) -> Result(Nil, Problem) {
  case
    tree.copy_file(
      storage,
      media.path,
      storage,
      destination,
      media.size,
      media.sha256,
    )
  {
    Ok(Nil) -> Ok(Nil)
    Error(reason) ->
      case verified_read.digest(storage, media.path, media.size) {
        Ok(hash) if hash != media.sha256 ->
          Error(problem.Conflict("migration_source_changed"))
        Error(port.NotFound) ->
          Error(problem.Conflict("migration_source_changed"))
        Ok(_) -> Error(problem.Unavailable(reason))
        Error(error) -> Error(problem.storage_problem(error))
      }
  }
}

fn read_verified(
  storage: Storage,
  doc: legacy.Document,
) -> Result(BitArray, Problem) {
  let changed = problem.Conflict("migration_source_changed")
  use _ <- result.try(case storage.stat(doc.path) {
    Ok(port.Stat(size:, is_dir: False, ..)) if size == doc.size -> Ok(Nil)
    Ok(_) | Error(port.NotFound) -> Error(changed)
    Error(reason) -> Error(problem.storage_problem(reason))
  })
  use bytes <- result.try(
    storage.read_range(doc.path, 0, doc.size)
    |> result.map_error(fn(reason) {
      case reason {
        port.NotFound -> changed
        _ -> problem.storage_problem(reason)
      }
    }),
  )
  case service.rev_of(bytes) == doc.sha256 {
    True -> Ok(bytes)
    False -> Error(changed)
  }
}

pub fn compare_legacy(
  root: Storage,
  workspace_id: String,
) -> Result(Plan, String) {
  use active <- result.try(
    state.probe(root, workspace_id) |> result.map_error(string.inspect),
  )
  use view <- result.try(option.to_result(
    active,
    "workspace has no active sync format",
  ))
  use origin <- result.try(
    state.at_sequence(view, 1) |> result.map_error(string.inspect),
  )
  use plan <- result.try(legacy.read_known(root, state.workspace(origin)))
  use _ <- result.try(
    compare(origin, plan, False) |> result.map_error(string.inspect),
  )
  Ok(plan)
}

type Check {
  Check(at: String, verify: fn(String) -> Result(Bool, problem.Problem))
}

fn compare(
  view: View,
  plan: Plan,
  require_dimensions: Bool,
) -> Result(Nil, Problem) {
  use _ <- result.try(check(
    state.workspace(view) == plan.workspace,
    "workspace permissions",
  ))
  use missing <- result.try(reachability.verify_records(
    view,
    inventory(plan, require_dimensions),
    compare_row,
  ))
  case dict.keys(missing) {
    [] -> Ok(Nil)
    [first, ..] -> {
      let assert Ok(expected) = dict.get(missing, first)
      check(False, expected.at)
    }
  }
}

fn inventory(plan: Plan, require_dimensions: Bool) -> Dict(String, Check) {
  let expected =
    list.fold(plan.folders, dict.new(), fn(expected, folder) {
      let #(parent, name) = path.split(folder.path)
      let id = folder_id(plan, folder.path)
      let parent = folder_id(plan, parent)
      expected
      |> dict.insert(
        state.object_key(id),
        Check(folder.path, fn(encoded) {
          use obj <- result.map(state.value(encoded, records.object_decoder()))
          obj.id == id
          && obj.kind == model.Folder
          && obj.parent == parent
          && obj.name == name
          && obj.generation == 1
          && obj.deleted_at == None
        }),
      )
      |> expect_value(state.child_key(parent, name), folder.path, id)
    })
  let expected =
    list.fold(plan.documents, expected, fn(expected, doc) {
      let #(parent, name) = path.split(doc.path)
      let id = stable_id(plan, "document", doc.path)
      let parent = folder_id(plan, parent)
      expected
      |> expect_document(doc, id, parent, name, doc.mtime_ms, None)
      |> expect_value(state.child_key(parent, name), doc.path, id)
    })
  let expected =
    list.fold(plan.trash, expected, fn(expected, entry) {
      let id = stable_id(plan, "trash", entry.file.path)
      let name = option.map(entry.original_path, fn(at) { path.split(at).1 })
      let expected =
        expected
        |> expect_document(
          entry.file,
          id,
          "",
          option.unwrap(name, ""),
          entry.deleted_at_ms,
          Some(entry.deleted_at_ms),
        )
        |> expect_value(state.trash_key(id), entry.file.path, id)
      case entry.original_path {
        Some(at) ->
          expect_value(
            expected,
            state.trash_origin_key(id),
            entry.file.path,
            at,
          )
        None -> expected
      }
    })
  let expected =
    list.fold(plan.media, expected, fn(expected, media) {
      let asset = asset_record(media)
      dict.insert(
        expected,
        state.asset_key(asset.sha256, asset.ext),
        Check(media.path, fn(encoded) {
          use found <- result.map(state.value(encoded, records.asset_decoder()))
          let expected = case require_dimensions, found.width, found.height {
            False, None, None -> model.Asset(..asset, width: None, height: None)
            _, _, _ -> asset
          }
          found == expected
        }),
      )
    })
  list.fold(plan.shares, expected, fn(expected, link) {
    case link.target_rev {
      Error(_) -> expected
      Ok(_) -> {
        let share = link.share
        let id = stable_id(plan, "document", share.path)
        let record =
          model.Share(
            share.token,
            model.Target(id, 1),
            share.created_by,
            share.created_at,
          )
        expected
        |> dict.insert(
          state.share_key(share.token),
          Check(share.path, fn(encoded) {
            use found <- result.map(state.value(
              encoded,
              records.share_decoder(),
            ))
            found == record
          }),
        )
        |> expect_value(
          state.document_shares_prefix(id) <> state.segment(share.token),
          share.path,
          share.token,
        )
      }
    }
  })
}

fn asset_record(media: legacy.Media) -> model.Asset {
  model.Asset(
    sha256: media.sha256,
    ext: media.ext,
    mime: media.mime,
    size: media.size,
    payload_path: stage.payload_path(media.sha256, media.ext),
    width: media.width,
    height: media.height,
  )
}

fn expect_document(
  expected: Dict(String, Check),
  doc: legacy.Document,
  id: String,
  parent: String,
  name: String,
  updated: Int,
  deleted: Option(Int),
) -> Dict(String, Check) {
  dict.insert(
    expected,
    state.object_key(id),
    Check(doc.path, fn(encoded) {
      use obj <- result.map(state.value(encoded, records.object_decoder()))
      obj.id == id
      && obj.kind == model.Document
      && obj.parent == parent
      && obj.name == name
      && obj.generation == 1
      && obj.updated_at == updated
      && obj.deleted_at == deleted
      && obj.size == doc.size
      && obj.body_hash == doc.sha256
    }),
  )
}

fn expect_value(
  expected: Dict(String, Check),
  key: String,
  at: String,
  value: String,
) -> Dict(String, Check) {
  dict.insert(expected, key, Check(at, fn(found) { Ok(found == value) }))
}

fn compare_row(
  expected: Dict(String, Check),
  row: #(String, String),
) -> Result(Dict(String, Check), problem.Problem) {
  let #(key, value) = row
  case dict.get(expected, key) {
    Ok(wanted) -> {
      use matches <- result.try(wanted.verify(value))
      use _ <- result.map(check(matches, wanted.at))
      dict.delete(expected, key)
    }
    Error(_) -> {
      let audited = case key {
        "object/" <> _
        | "child/" <> _
        | "trash/" <> _
        | "trash-origin/" <> _
        | "asset/" <> _
        | "asset-retained/" <> _
        | "share/" <> _
        | "doc-share/" <> _ -> True
        _ -> False
      }
      use _ <- result.map(check(!audited, key))
      expected
    }
  }
}

fn check(matches: Bool, at: String) -> Result(Nil, problem.Problem) {
  case matches {
    True -> Ok(Nil)
    False -> Error(problem.Conflict("candidate differs at " <> at))
  }
}
