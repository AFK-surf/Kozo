//// The v1 archive format used by offline backup and online snapshot. A
//// restore remains fenced until its copied tree and published roots validate.

import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/maintenance/tree.{type Manifest, Manifest}
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/id

pub const payload_path = "data"

const backup_path = "backup.json"

const restore_path = ".kozo_restore.json"

pub type Backup {
  Backup(id: String, manifest: Manifest, completed_at_ms: Int)
}

pub type Creation {
  Created(Backup)
  AlreadyComplete(Backup)
}

pub fn creation_json(creation: Creation) -> json.Json {
  let #(status, backup) = case creation {
    Created(backup) -> #("created", backup)
    AlreadyComplete(backup) -> #("already_complete", backup)
  }
  json.object([#("status", json.string(status)), #("backup", to_json(backup))])
}

type Phase {
  Copying
  Verified
  Ready
}

type Restore {
  Restore(operation: String, backup_id: String, phase: Phase)
}

pub fn to_json(backup: Backup) -> json.Json {
  json.object([
    #("v", json.int(1)),
    #("id", json.string(backup.id)),
    #("sha256", json.string(backup.manifest.sha256)),
    #("files", json.int(backup.manifest.files)),
    #("directories", json.int(backup.manifest.directories)),
    #("bytes", json.int(backup.manifest.bytes)),
    #("completed_at_ms", json.int(backup.completed_at_ms)),
  ])
}

fn backup_decoder() -> Decoder(Backup) {
  use _ <- decode.then(version())
  use id <- decode.field("id", decode.string)
  use sha256 <- decode.field("sha256", decode.string)
  use files <- decode.field("files", decode.int)
  use directories <- decode.field("directories", decode.int)
  use bytes <- decode.field("bytes", decode.int)
  use completed_at_ms <- decode.field("completed_at_ms", decode.int)
  decode.success(Backup(
    id,
    Manifest(sha256, files, directories, bytes),
    completed_at_ms,
  ))
}

fn version() -> Decoder(Nil) {
  use version <- decode.field("v", decode.int)
  case version {
    1 -> decode.success(Nil)
    _ -> decode.failure(Nil, "maintenance manifest version 1")
  }
}

fn restore_json(state: Restore) -> json.Json {
  let phase = case state.phase {
    Copying -> "copying"
    Verified -> "verified"
    Ready -> "ready"
  }
  json.object([
    #("v", json.int(1)),
    #("operation", json.string(state.operation)),
    #("backup_id", json.string(state.backup_id)),
    #("phase", json.string(phase)),
  ])
}

fn restore_decoder() -> Decoder(Restore) {
  use _ <- decode.then(version())
  use operation <- decode.field("operation", decode.string)
  use backup_id <- decode.field("backup_id", decode.string)
  use phase <- decode.field("phase", decode.string)
  case phase {
    "copying" -> decode.success(Restore(operation, backup_id, Copying))
    "verified" -> decode.success(Restore(operation, backup_id, Verified))
    "ready" -> decode.success(Restore(operation, backup_id, Ready))
    _ -> decode.failure(Restore("", "", Copying), "maintenance restore phase")
  }
}

/// Check before starting any services which can mutate control-plane data.
pub fn ensure_ready(storage: Storage) -> Result(Nil, String) {
  use state <- result.try(read_record(storage, restore_path, restore_decoder()))
  case state {
    None | Some(Restore(phase: Ready, ..)) -> Ok(Nil)
    Some(_) -> Error("this instance has an incomplete offline restore")
  }
}

/// Read-only verification of the backup directory and its full manifest.
pub fn verify(archive: Storage) -> Result(Backup, String) {
  use backup <- result.try(read_record(archive, backup_path, backup_decoder()))
  case backup {
    Some(backup) if backup.completed_at_ms > 0 -> {
      use _ <- result.try(check_tree(port.scoped(archive, payload_path), backup))
      Ok(backup)
    }
    _ -> Error("backup has no completed manifest")
  }
}

pub fn create(source: Storage, archive: Storage) -> Result(Creation, String) {
  use _ <- result.try(ensure_ready(source))
  use manifest <- result.try(tree.snapshot(source, skip_restore))
  use _ <- result.try(empty_or_reserved(archive, backup_path, backup_decoder()))
  let candidate = Backup(id.new("backup_"), manifest, 0)
  use backup <- result.try(
    checkpoint(archive, backup_path, backup_decoder(), to_json, fn(current) {
      case current {
        None -> Ok(#(control.Put(candidate), candidate))
        Some(backup) if backup.manifest == manifest ->
          Ok(#(control.Keep, backup))
        Some(_) ->
          Error(
            "source differs from this backup; choose a new empty destination",
          )
      }
    }),
  )
  case backup.completed_at_ms > 0 {
    True -> verify(archive) |> result.map(AlreadyComplete)
    False -> {
      let target = port.scoped(archive, payload_path)
      use _ <- result.try(
        target.mkdir_p("") |> result.map_error(tree.error(payload_path, _)),
      )
      use copied <- result.try(tree.copy(source, target, skip_restore))
      use _ <- result.try(compare(backup.manifest, copied))
      use _ <- result.try(check_tree(target, backup))
      use _ <- result.try(check_tree(source, backup))
      let complete = Backup(..backup, completed_at_ms: id.now_ms())
      checkpoint(archive, backup_path, backup_decoder(), to_json, fn(current) {
        case current {
          Some(found) if found == backup ->
            Ok(#(control.Put(complete), Created(complete)))
          Some(found)
            if found.id == backup.id
            && found.manifest == backup.manifest
            && found.completed_at_ms > 0
          -> Ok(#(control.Keep, AlreadyComplete(found)))
          _ -> Error("backup reservation changed during copy")
        }
      })
    }
  }
}

/// Populate and seal a fresh private archive. The caller publishes the
/// directory only after this succeeds.
pub fn seal_snapshot(
  archive: Storage,
  populate: fn(Storage) -> Result(a, String),
) -> Result(#(Backup, a), String) {
  let target = port.scoped(archive, payload_path)
  use _ <- result.try(
    target.mkdir_p("") |> result.map_error(tree.error(payload_path, _)),
  )
  use captured <- result.try(populate(target))
  use manifest <- result.try(tree.snapshot(target, skip_restore))
  let backup = Backup(id.new("backup_"), manifest, id.now_ms())
  let bytes = backup |> to_json |> json.to_string |> bit_array.from_string
  use _ <- result.map(
    archive.write_atomic(backup_path, bytes)
    |> result.map_error(tree.error(backup_path, _)),
  )
  #(backup, captured)
}

/// The finalizer validates every restored published root and performs a
/// forward epoch change using the persisted restore operation ID.
pub fn restore(
  archive: Storage,
  target: Storage,
  finalize: fn(Storage, String) -> Result(Nil, String),
) -> Result(Backup, String) {
  use backup <- result.try(verify(archive))
  use _ <- result.try(empty_or_reserved(target, restore_path, restore_decoder()))
  let initial = Restore(id.new("restore_"), backup.id, Copying)
  use state <- result.try(
    checkpoint(
      target,
      restore_path,
      restore_decoder(),
      restore_json,
      fn(current) {
        case current {
          None -> Ok(#(control.Put(initial), initial))
          Some(state) if state.backup_id == backup.id ->
            Ok(#(control.Keep, state))
          Some(_) -> Error("destination belongs to a different restore")
        }
      },
    ),
  )
  use _ <- result.try(case state.phase {
    Copying -> {
      use copied <- result.try(tree.copy(
        port.scoped(archive, payload_path),
        target,
        skip_restore,
      ))
      use _ <- result.try(compare(backup.manifest, copied))
      use _ <- result.try(check_tree(target, backup))
      save_restore(target, Restore(..state, phase: Verified))
    }
    Verified | Ready -> Ok(Nil)
  })
  case state.phase {
    Ready -> Ok(backup)
    Copying | Verified -> {
      use _ <- result.try(finalize(target, state.operation))
      use _ <- result.try(save_restore(target, Restore(..state, phase: Ready)))
      Ok(backup)
    }
  }
}

fn check_tree(storage: Storage, backup: Backup) -> Result(Nil, String) {
  use actual <- result.try(tree.snapshot(storage, skip_restore))
  compare(backup.manifest, actual)
}

fn compare(expected: Manifest, actual: Manifest) -> Result(Nil, String) {
  case expected == actual {
    True -> Ok(Nil)
    False -> Error("tree differs from the approved backup manifest")
  }
}

fn require_empty(storage: Storage) -> Result(Nil, String) {
  use entries <- result.try(tree.list_at(storage, ""))
  case list.is_empty(entries) {
    True -> Ok(Nil)
    False -> Error("destination must be empty")
  }
}

fn skip_restore(at: String) -> Bool {
  at == restore_path
}

fn empty_or_reserved(
  target: Storage,
  at: String,
  decoder: Decoder(a),
) -> Result(Nil, String) {
  use state <- result.try(read_record(target, at, decoder))
  case state {
    None -> require_empty(target)
    Some(_) -> Ok(Nil)
  }
}

fn save_restore(target: Storage, state: Restore) -> Result(Nil, String) {
  checkpoint(target, restore_path, restore_decoder(), restore_json, fn(current) {
    case current {
      Some(found)
        if found.operation == state.operation
        && found.backup_id == state.backup_id
      ->
        case found.phase, state.phase {
          Ready, _ | Verified, Verified -> Ok(#(control.Keep, Nil))
          Copying, Verified | Verified, Ready -> Ok(#(control.Put(state), Nil))
          _, _ -> Error("invalid restore checkpoint transition")
        }
      _ -> Error("restore reservation changed during copy")
    }
  })
}

fn read_record(
  storage: Storage,
  at: String,
  decoder: Decoder(a),
) -> Result(Option(a), String) {
  control.read(control.new(storage), at, decoder)
  |> result.map_error(tree.error(at, _))
}

fn checkpoint(
  storage: Storage,
  at: String,
  decode: Decoder(a),
  encode: fn(a) -> json.Json,
  update: fn(Option(a)) -> Result(#(control.Change(a), b), String),
) -> Result(b, String) {
  control.update(
    control.new(storage),
    at,
    decode,
    encode,
    tree.error(at, _),
    update,
  )
}
