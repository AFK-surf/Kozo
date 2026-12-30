//// Offline operator commands use the configured instance Storage. Archive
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
import kozo/storage/instance.{type Spec, Local, S3, Ssh}
import kozo/storage/otp_ssh
import kozo/storage/port.{type Storage}
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/state

pub fn run(cfg: Config, args: List(String)) -> Result(json.Json, String) {
  case args {
    ["plan", workspace] ->
      with_source(cfg, fn(root) {
        migrate.plan(root, workspace) |> result.map(legacy.to_json)
      })
    ["compare", workspace] ->
      with_source(cfg, fn(root) {
        migrate.compare_legacy(root, workspace) |> result.map(legacy.to_json)
      })
    ["migrate", workspace, digest, "--offline"] ->
      with_source(cfg, fn(root) {
        use view <- result.map(migrate.run(root, workspace, digest))
        head.cursor_json(state.cursor(view))
      })
    ["backup", destination, "--offline"] ->
      with_archive(cfg, destination, True, fn(root, archive) {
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
        fn(root, archive) {
          backup.restore(archive, root, restore.finish)
          |> result.map(backup.to_json)
        },
      )
    ["rotate", workspace] ->
      with_source(cfg, fn(root) {
        use view <- result.try(active(root, workspace))
        use next <- result.map(
          engine.rotate(root, workspace, state.cursor(view))
          |> result.map_error(string.inspect),
        )
        head.cursor_json(state.cursor(next))
      })
    ["collect", workspace, epoch, "--offline"] ->
      with_source(cfg, fn(root) {
        use collected <- result.map(
          engine.collect(root, workspace, epoch)
          |> result.map_error(string.inspect),
        )
        json.object([#("collected", json.int(collected))])
      })
    _ ->
      Error(
        "usage: kozo sync plan|compare <workspace>; migrate <workspace> <plan-digest> --offline; backup <archive> --offline; verify-backup <archive>; restore <archive> <destination> --offline; rotate <workspace>; collect <workspace> <epoch> --offline",
      )
  }
}

fn with_source(
  cfg: Config,
  run: fn(Storage) -> Result(json.Json, String),
) -> Result(json.Json, String) {
  use spec <- result.try(instance.parse(cfg.storage))
  use _ <- result.try(case spec {
    Local(path) -> require_local_directory(path)
    _ -> Ok(Nil)
  })
  use _ <- result.try(start_storage())
  service.set_max_doc_bytes(cfg.max_doc_bytes)
  use root <- result.try(app.open_storage(cfg))
  use _ <- result.try(backup.ensure_ready(root))
  run(root)
}

fn with_archive(
  cfg: Config,
  location: String,
  create: Bool,
  run: fn(Storage, Storage) -> Result(json.Json, String),
) -> Result(json.Json, String) {
  use source <- result.try(instance.parse(cfg.storage))
  use archive <- result.try(parse_location(location))
  use _ <- result.try(disjoint(source, archive))
  use _ <- result.try(start_storage())
  use _ <- result.try(case source, create {
    Local(path), True -> require_local_directory(path)
    _, _ -> Ok(Nil)
  })
  use archive <- result.try(open_archive(cfg, archive, create))
  use root <- result.try(app.open_storage(cfg))
  run(root, archive)
}

fn start_storage() -> Result(Nil, String) {
  otp_ssh.start_supervisor()
  |> result.map_error(string.inspect)
  |> result.replace(Nil)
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
    Ssh(..) ->
      Error(
        "backup archives require an independent local directory or S3 prefix",
      )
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
