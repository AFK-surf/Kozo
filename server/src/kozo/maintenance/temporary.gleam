//// Native background maintenance of expired upload and export data.

import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string
import kozo/doc/path
import kozo/media/asset
import kozo/media/stage
import kozo/storage/port.{type Storage, type StorageError}
import kozo/store/id
import logging

const ttl_ms = 86_400_000

const interval_ms = 3_600_000

pub fn start(root: Storage) -> Nil {
  let _ = process.spawn(fn() { periodically(root) })
  Nil
}

fn periodically(root: Storage) -> Nil {
  process.sleep(interval_ms)
  case sweep(root, id.now_ms() - ttl_ms) {
    Ok(_) -> Nil
    Error(reason) ->
      logging.log(
        logging.Warning,
        "temporary media cleanup: " <> string.inspect(reason),
      )
  }
  periodically(root)
}

/// Only known private paths are visited. Published assets and sealed
/// uploads remain intact, even when they have no current references.
pub fn sweep(root: Storage, before_ms: Int) -> Result(Nil, StorageError) {
  directories(root, "workspaces", fn(workspace) {
    let storage = port.scoped(root, workspace)
    directories(storage, stage.directory <> "/actors", fn(actor) {
      use _ <- result.try(
        directories(storage, actor <> "/uploads", fn(upload) {
          let name = path.split(upload).1
          case string.length(name) == 32 && asset.is_hash(name <> name) {
            True -> clear_upload(storage, upload, before_ms)
            False -> Ok(Nil)
          }
        }),
      )
      directories(storage, actor <> "/exports", fn(commit) {
        use exports <- result.try(entries(storage, commit))
        list.try_each(exports, fn(file) {
          case
            !file.is_dir
            && old(file.mtime_ms, before_ms)
            && string.ends_with(file.path, ".zip")
          {
            True -> delete(storage, file.path)
            False -> Ok(Nil)
          }
        })
      })
    })
  })
}

fn clear_upload(
  storage: Storage,
  upload: String,
  before_ms: Int,
) -> Result(Nil, StorageError) {
  case storage.stat(upload <> "/plan") {
    Ok(plan) if !plan.is_dir ->
      case old(plan.mtime_ms, before_ms) {
        False -> Ok(Nil)
        True -> {
          use expired <- result.try(stage.expire_unsealed(storage, upload))
          case expired {
            False -> Ok(Nil)
            True ->
              list.try_each(["slots", "parts", "original"], fn(leaf) {
                let at = upload <> "/" <> leaf
                case leaf {
                  "original" -> delete(storage, at)
                  _ -> {
                    use files <- result.try(entries(storage, at))
                    use _ <- result.try(
                      list.try_each(files, fn(file) {
                        case file.is_dir {
                          True -> Ok(Nil)
                          False -> delete(storage, file.path)
                        }
                      }),
                    )
                    Ok(Nil)
                  }
                }
              })
          }
        }
      }
    Ok(_) | Error(port.NotFound) -> Ok(Nil)
    Error(reason) -> Error(reason)
  }
}

fn old(mtime: Int, before_ms: Int) -> Bool {
  mtime > 0 && mtime <= before_ms
}

fn entries(
  storage: Storage,
  at: String,
) -> Result(List(port.Entry), StorageError) {
  case storage.list(at) {
    Error(port.NotFound) -> Ok([])
    outcome -> outcome
  }
}

fn directories(
  storage: Storage,
  at: String,
  visit: fn(String) -> Result(Nil, StorageError),
) -> Result(Nil, StorageError) {
  use children <- result.try(entries(storage, at))
  list.try_each(children, fn(child) {
    case child.is_dir {
      True -> visit(child.path)
      False -> Ok(Nil)
    }
  })
}

fn delete(storage: Storage, at: String) -> Result(Nil, StorageError) {
  case storage.delete(at) {
    Error(port.NotFound) -> Ok(Nil)
    outcome -> outcome
  }
}
