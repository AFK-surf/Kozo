//// Operator commands use the configured instance Storage. Archive
//// locations are explicit and are never opened when they overlap the source.

import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/app
import kozo/config.{type Config}
import kozo/doc/service
import kozo/maintenance/backup
import kozo/maintenance/legacy
import kozo/maintenance/migrate
import kozo/maintenance/restore
import kozo/maintenance/snapshot
import kozo/storage/instance.{type Spec, Local, S3}
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/state

pub fn run(cfg: Config, args: List(String)) -> Result(json.Json, String) {
  case args {
    ["plan", workspace] ->
      with_source(cfg, False, fn(root) {
        migrate.plan(root, workspace) |> result.map(legacy.to_json)
      })
    ["compare", workspace] ->
      with_source(cfg, False, fn(root) {
        migrate.compare_legacy(root, workspace) |> result.map(legacy.to_json)
      })
    ["snapshot", destination] -> snapshot_local(cfg, destination)
    ["backup", destination, "--offline"] ->
      with_archive(cfg, destination, True, fn(_, root, archive) {
        use _ <- result.try(backup.ensure_ready(root))
        use _ <- result.try(restore.verify(root))
        backup.create(root, archive) |> result.map(backup.creation_json)
      })
    ["verify-backup", location] -> {
      use spec <- result.try(parse_location(location))
      use archive <- result.try(open_archive(cfg, spec, False))
      backup.verify(archive) |> result.map(backup.to_json)
    }
    ["restore", location, destination, "--offline"] ->
      with_archive(
        config.Config(..cfg, storage: location_url(destination)),
        location,
        False,
        fn(spec, root, archive) {
          exclusive_maintenance(spec, fn() {
            backup.restore(archive, root, restore.finish)
            |> result.map(backup.to_json)
          })
        },
      )
    ["rotate", workspace] ->
      with_source(cfg, False, fn(root) {
        use _ <- result.try(
          head.verify_publication(root) |> result.map_error(string.inspect),
        )
        use view <- result.try(active(root, workspace))
        use next <- result.map(
          engine.rotate(root, workspace, state.cursor(view))
          |> result.map_error(string.inspect),
        )
        head.cursor_json(state.cursor(next))
      })
    ["collect", workspace, epoch, "--offline"] ->
      with_source(cfg, True, fn(root) {
        use collected <- result.map(
          engine.collect(root, workspace, epoch)
          |> result.map_error(string.inspect),
        )
        json.object([#("collected", json.int(collected))])
      })
    _ ->
      Error(
        "usage: kozo sync plan|compare <workspace>; snapshot <new-local-directory>; backup <archive> --offline; verify-backup <archive>; restore <archive> <destination> --offline; rotate <workspace>; collect <workspace> <epoch> --offline",
      )
  }
}

fn with_source(
  cfg: Config,
  exclusive: Bool,
  run: fn(Storage) -> Result(json.Json, String),
) -> Result(json.Json, String) {
  use spec <- result.try(instance.parse(cfg.storage))
  use _ <- result.try(case spec {
    Local(path) -> require_local_directory(path)
    _ -> Ok(Nil)
  })
  let open_and_run = fn() {
    service.set_max_doc_bytes(cfg.max_doc_bytes)
    use root <- result.try(app.open_storage(cfg))
    use _ <- result.try(backup.ensure_ready(root))
    run(root)
  }
  case exclusive {
    True -> exclusive_maintenance(spec, open_and_run)
    False -> open_and_run()
  }
}

fn exclusive_maintenance(
  spec: Spec,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  case spec {
    Local(path) -> local_fs.with_maintenance(path, True, run)
    S3(..) -> run()
  }
}

fn snapshot_local(cfg: Config, location: String) -> Result(json.Json, String) {
  use source <- result.try(instance.parse(cfg.storage))
  use destination <- result.try(parse_location(location))
  case source, destination {
    Local(source_path), Local(destination_path) -> {
      use _ <- result.try(require_local_directory(source_path))
      use _ <- result.try(disjoint(source, destination))
      local_fs.with_maintenance(source_path, False, fn() {
        use root <- result.try(app.open_storage(cfg))
        use _ <- result.try(backup.ensure_ready(root))
        local_fs.with_snapshot(destination_path, fn(staging_path) {
          snapshot.create(root, source_path, staging_path)
        })
      })
    }
    _, _ ->
      Error("snapshot requires a local:// source and a new local directory")
  }
}

fn with_archive(
  cfg: Config,
  location: String,
  create: Bool,
  run: fn(Spec, Storage, Storage) -> Result(json.Json, String),
) -> Result(json.Json, String) {
  use source <- result.try(instance.parse(cfg.storage))
  use archive <- result.try(parse_location(location))
  use _ <- result.try(disjoint(source, archive))
  use _ <- result.try(case source, create {
    Local(path), True -> require_local_directory(path)
    _, _ -> Ok(Nil)
  })
  let open_and_run = fn() {
    use archive <- result.try(open_archive(cfg, archive, create))
    use root <- result.try(app.open_storage(cfg))
    run(source, root, archive)
  }
  // Acquire the source lock before creating a backup destination.
  // Restore locks its destination after opening it.
  case create {
    True -> exclusive_maintenance(source, open_and_run)
    False -> open_and_run()
  }
}

fn parse_location(location: String) -> Result(Spec, String) {
  instance.parse(location_url(location))
}

fn location_url(location: String) -> String {
  case string.contains(location, "://") {
    True -> location
    False -> "local://" <> location
  }
}

fn open_archive(
  cfg: Config,
  spec: Spec,
  create: Bool,
) -> Result(Storage, String) {
  use _ <- result.try(case spec {
    Local(path) -> archive_directory(path, create)
    S3(..) -> Ok(Nil)
  })
  app.open_storage(config.Config(..cfg, storage: instance.spec_text(spec)))
}

fn disjoint(a: Spec, b: Spec) -> Result(Nil, String) {
  case a, b {
    Local(a), Local(b) -> disjoint_local(a, b)
    S3(a_bucket, a_prefix), S3(b_bucket, b_prefix) ->
      case
        string.lowercase(a_bucket) == string.lowercase(b_bucket)
        && { contains(a_prefix, b_prefix) || contains(b_prefix, a_prefix) }
      {
        True -> Error("source and destination S3 prefixes overlap")
        False -> Ok(Nil)
      }
    _, _ -> Ok(Nil)
  }
}

fn contains(parent: String, child: String) -> Bool {
  parent == "" || parent == child || string.starts_with(child, parent <> "/")
}

fn active(root: Storage, workspace: String) -> Result(state.View, String) {
  use view <- result.try(
    state.probe(root, workspace) |> result.map_error(string.inspect),
  )
  case view {
    Some(view) -> Ok(view)
    None -> Error("workspace has no active sync format")
  }
}

@external(erlang, "kozo_maintenance_ffi", "disjoint_local")
fn disjoint_local(a: String, b: String) -> Result(Nil, String)

@external(erlang, "kozo_maintenance_ffi", "require_local_directory")
fn require_local_directory(path: String) -> Result(Nil, String)

@external(erlang, "kozo_maintenance_ffi", "archive_directory")
fn archive_directory(path: String, create: Bool) -> Result(Nil, String)
