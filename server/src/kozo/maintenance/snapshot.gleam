//// Assemble a v1 archive from fixed local workspace publications.

import gleam/json
import gleam/list
import gleam/result
import kozo/doc/path
import kozo/maintenance/backup
import kozo/maintenance/capture
import kozo/maintenance/restore
import kozo/maintenance/tree
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/id
import kozo/sync/head
import kozo/sync/reachability
import kozo/sync/state

/// The staging directory is newly created and private, and the caller
/// holds the source maintenance lock until the completed archive is visible.
pub fn create(
  source: Storage,
  source_path: String,
  staging_path: String,
) -> Result(json.Json, String) {
  use archive <- result.try(
    local_fs.open(staging_path) |> result.map_error(tree.error(staging_path, _)),
  )
  let target_path = path.child(staging_path, backup.payload_path)
  use #(manifest, #(started, ended, pinned)) <- result.try(
    backup.seal_snapshot(archive, fn(target) {
      let started = id.now_ms()
      use pinned <- result.try(capture.pin(source, target))
      let ended = id.now_ms()
      use _ <- result.try(
        list.try_each(pinned.views, fn(view) {
          reachability.snapshot(view, target, fn(at, size, digest) {
            emit(source, source_path, target, target_path, at, size, digest)
          })
        }),
      )
      use _ <- result.map(restore.verify(target))
      #(started, ended, pinned)
    }),
  )
  let synchronized =
    list.map(pinned.views, fn(view) {
      json.object([
        #("id", json.string(state.workspace(view).id)),
        #("status", json.string("synchronized")),
        #("cursor", head.cursor_json(state.cursor(view))),
      ])
    })
  let legacy =
    list.map(pinned.legacy_workspaces, fn(workspace) {
      json.object([
        #("id", json.string(workspace)),
        #("status", json.string("legacy")),
      ])
    })
  Ok(
    json.object([
      #("status", json.string("created")),
      #("backup", backup.to_json(manifest)),
      #("capture_started_at_ms", json.int(started)),
      #("capture_ended_at_ms", json.int(ended)),
      #(
        "workspaces",
        json.array(list.append(synchronized, legacy), fn(x) { x }),
      ),
    ]),
  )
}

fn emit(
  source: Storage,
  source_path: String,
  target: Storage,
  target_path: String,
  at: String,
  size: Int,
  digest: String,
) -> Result(Nil, String) {
  let parent = path.split(at).0
  use _ <- result.try(case target.stat(parent) {
    Ok(port.Stat(is_dir: True, ..)) -> Ok(Nil)
    Ok(_) -> Error("archive path is not a directory: " <> parent)
    Error(port.NotFound) ->
      target.mkdir_p(parent) |> result.map_error(tree.error(parent, _))
    Error(reason) -> Error(tree.error(parent, reason))
  })
  use linked <- result.try(local_fs.link_immutable(source_path, target_path, at))
  case linked {
    True -> Ok(Nil)
    False -> tree.copy_file(source, at, target, at, size, digest)
  }
}
