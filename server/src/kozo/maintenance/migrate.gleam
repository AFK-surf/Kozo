//// Legacy files remain in the old layout. Only the engine can activate
//// the new workspace format, after comparison with a pinned candidate.

import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem
import kozo/doc/path
import kozo/doc/service
import kozo/maintenance/legacy.{type Plan}
import kozo/maintenance/tree
import kozo/media/stage
import kozo/storage/port.{type Storage}
import kozo/store/id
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

pub fn run(
  root: Storage,
  workspace_id: String,
  approved: String,
) -> Result(View, String) {
  use active <- result.try(
    state.probe(root, workspace_id) |> result.map_error(string.inspect),
  )
  case active {
    Some(view) -> activated(view, approved)
    None -> {
      use plan <- result.try(
        timed("source_plan", fn() { legacy.read(root, workspace_id) }),
      )
      use _ <- result.try(require_approved(plan, approved))
      use _ <- result.try(case plan.missing_media {
        [] -> Ok(Nil)
        _ -> Error("migration plan has missing attachments")
      })
      use prepared <- result.try(
        timed("stage_payloads", fn() { prepare(root, plan) }),
      )
      use candidate <- result.try(
        timed("build_records", fn() {
          engine.finish_migration(prepared) |> result.map_error(string.inspect)
        }),
      )
      use _ <- result.try(
        timed("verify_candidate", fn() {
          compare(engine.prepared_view(candidate), plan, True)
        }),
      )
      // Check the frozen source again after staging and before publication.
      use _ <- result.try(
        timed("recheck_source", fn() {
          use current <- result.try(legacy.read(root, workspace_id))
          require_approved(current, approved)
        }),
      )
      case timed("publish", fn() { engine.activate_migration(candidate) }) {
        Ok(view) -> activated(view, approved)
        Error(reason) ->
          case state.probe(root, workspace_id) {
            Ok(Some(view)) -> activated(view, approved)
            _ -> Error(string.inspect(reason))
          }
      }
    }
  }
}

fn timed(label: String, run: fn() -> Result(a, e)) -> Result(a, e) {
  let started = id.now_ms()
  let answer = run()
  let elapsed = int.to_string(id.now_ms() - started)
  io.println_error("kozo sync migrate " <> label <> " " <> elapsed <> " ms")
  answer
}

fn activated(view: View, approved: String) -> Result(View, String) {
  case engine.migration_digest(view) {
    Some(digest) if digest == approved -> Ok(view)
    _ -> Error("workspace already uses an independently activated sync format")
  }
}

fn require_approved(plan: Plan, approved: String) -> Result(Nil, String) {
  case plan.digest == approved {
    True -> Ok(Nil)
    False -> Error("legacy source differs from the approved migration plan")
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

fn prepare(root: Storage, plan: Plan) -> Result(Prepared, String) {
  let storage = legacy.source(root, plan.workspace.id)
  use candidate <- result.try(
    engine.prepare_migration(root, plan.workspace, plan.digest)
    |> result.map_error(string.inspect),
  )
  use candidate <- result.try(
    list.try_fold(plan.folders, candidate, fn(candidate, folder) {
      let #(parent, name) = path.split(folder.path)
      import_item(
        candidate,
        model.ImportFolder(
          folder_id(plan, folder.path),
          folder_id(plan, parent),
          name,
        ),
      )
    }),
  )
  use candidate <- result.try(
    list.try_fold(plan.media, candidate, fn(candidate, media) {
      let record = asset_record(media)
      use _ <- result.try(tree.copy_file(
        storage,
        media.path,
        storage,
        record.payload_path,
        media.size,
        media.sha256,
      ))
      import_item(candidate, model.ImportAsset(record))
    }),
  )
  use candidate <- result.try(
    list.try_fold(plan.documents, candidate, fn(candidate, doc) {
      use bytes <- result.try(read_verified(storage, doc))
      let #(parent, name) = path.split(doc.path)
      import_item(
        candidate,
        model.ImportDocument(
          stable_id(plan, "document", doc.path),
          folder_id(plan, parent),
          name,
          bytes,
          doc.mtime_ms,
        ),
      )
    }),
  )
  use candidate <- result.try(
    list.try_fold(plan.trash, candidate, fn(candidate, entry) {
      use bytes <- result.try(read_verified(storage, entry.file))
      import_item(
        candidate,
        model.ImportTrash(
          stable_id(plan, "trash", entry.file.path),
          option.map(entry.original_path, path.split),
          bytes,
          entry.deleted_at_ms,
        ),
      )
    }),
  )
  list.try_fold(plan.shares, candidate, fn(candidate, link) {
    case link.target_rev {
      Error(_) -> Ok(candidate)
      Ok(_) -> {
        let share = link.share
        import_item(
          candidate,
          model.ImportShare(model.Share(
            share.token,
            model.Target(stable_id(plan, "document", share.path), 1),
            share.created_by,
            share.created_at,
          )),
        )
      }
    }
  })
}

fn read_verified(
  storage: Storage,
  doc: legacy.Document,
) -> Result(BitArray, String) {
  use bytes <- result.try(
    storage.read_all(doc.path) |> result.map_error(tree.error(doc.path, _)),
  )
  case service.rev_of(bytes) == doc.sha256 {
    True -> Ok(bytes)
    False -> Error("source changed: " <> doc.path)
  }
}

fn import_item(
  candidate: Prepared,
  item: model.MigrationItem,
) -> Result(Prepared, String) {
  engine.import_item(candidate, item) |> result.map_error(string.inspect)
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
  use _ <- result.try(compare(view, plan, False))
  Ok(plan)
}

type Check {
  Check(at: String, verify: fn(String) -> Result(Bool, problem.Problem))
}

fn compare(
  view: View,
  plan: Plan,
  require_dimensions: Bool,
) -> Result(Nil, String) {
  let comparison = {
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
  comparison |> result.map_error(string.inspect)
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
