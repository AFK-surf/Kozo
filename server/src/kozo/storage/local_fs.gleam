//// `LocalFs`: a `Storage` jailed in one directory (DESIGN.md D9).  Paths are
//// resolved component by component below the root. Ordinary workspace
//// paths can follow links inside their workspace. Private `.kozo` paths
//// require real directories and files. `write_atomic` writes a temporary file in
//// the same directory, `datasync`s it and renames it over the target.

import gleam/result
import kozo/storage/path
import kozo/storage/port.{type Entry, type Stat, type Storage, type StorageError}

/// A storage rooted at `root`, created if missing.
pub fn open(root: String) -> Result(Storage, StorageError) {
  case open_root(root) {
    Ok(real) -> Ok(storage(real))
    Error(e) -> Error(e)
  }
}

/// Share the maintenance lock for snapshots. Collect and restore take it
/// exclusively. Ordinary storage operations use their own locks.
@external(erlang, "kozo_localfs_ffi", "with_maintenance")
pub fn with_maintenance(
  root: String,
  exclusive: Bool,
  run: fn() -> Result(a, String),
) -> Result(a, String)

/// Build in a private sibling directory and publish to a new path.
@external(erlang, "kozo_localfs_ffi", "with_snapshot")
pub fn with_snapshot(
  target: String,
  run: fn(String) -> Result(a, String),
) -> Result(a, String)

/// Link an already identified immutable object. False asks the caller to copy
/// it when the filesystem cannot create a hard link.
pub fn link_immutable(
  source: String,
  target: String,
  relative: String,
) -> Result(Bool, String) {
  use relative <- result.try(
    path.check_child(relative)
    |> result.map_error(fn(_) { "invalid snapshot object path: " <> relative }),
  )
  link_checked(source, target, relative)
}

@external(erlang, "kozo_localfs_ffi", "link_immutable")
fn link_checked(
  source: String,
  target: String,
  relative: String,
) -> Result(Bool, String)

fn storage(root: String) -> Storage {
  port.Storage(
    list: fn(p) {
      use p <- result.try(path.check(p))
      list(root, p)
    },
    stat: fn(p) {
      use p <- result.try(path.check(p))
      stat(root, p)
    },
    read_range: fn(p, offset, length) {
      use p <- result.try(path.check_child(p))
      read_range(root, p, offset, length)
    },
    read_all: fn(p) {
      use p <- result.try(path.check_child(p))
      read_all(root, p)
    },
    write_atomic: fn(p, data) {
      use p <- result.try(path.check_child(p))
      use _ <- result.try(internal_name(p))
      write_atomic(root, p, data)
    },
    delete: fn(p) {
      use p <- result.try(path.check_child(p))
      use _ <- result.try(internal_name(p))
      delete(root, p)
    },
    mkdir_p: fn(p) {
      use p <- result.try(path.check(p))
      use _ <- result.try(internal_name(p))
      mkdir_p(root, p)
    },
    test_connection: fn() { test_connection(root) },
    publication: port.ConditionalHead,
    read_head: fn(p) {
      use p <- result.try(path.check_child(p))
      use _ <- result.try(internal_name(p))
      read_head(root, p)
    },
    publish: fn(p, expected, data) {
      use p <- result.try(path.check_child(p))
      use _ <- result.try(internal_name(p))
      publish(root, p, expected, data)
    },
    open_temp_write: fn(dir) {
      use dir <- result.try(path.check(dir))
      use h <- result.map(open_temp_write(root, dir))
      port.WriteHandle(
        write: fn(data) { temp_write(h, data) },
        commit: fn(target) {
          let checked = {
            use target <- result.try(path.check_child(target))
            use _ <- result.map(internal_name(target))
            target
          }
          case checked {
            Ok(target) -> temp_commit(h, root, target)
            Error(e) -> {
              temp_abort(h)
              Error(e)
            }
          }
        },
        abort: fn() { temp_abort(h) },
      )
    },
  )
}

type TempFile

@external(erlang, "kozo_localfs_ffi", "open_temp_write")
fn open_temp_write(root: String, dir: String) -> Result(TempFile, StorageError)

@external(erlang, "kozo_localfs_ffi", "temp_write")
fn temp_write(h: TempFile, data: BitArray) -> Result(Nil, StorageError)

@external(erlang, "kozo_localfs_ffi", "temp_commit")
fn temp_commit(
  h: TempFile,
  root: String,
  p: String,
) -> Result(Nil, StorageError)

@external(erlang, "kozo_localfs_ffi", "temp_abort")
fn temp_abort(h: TempFile) -> Nil

/// Names reserved for in-flight writes cannot be written directly.
fn internal_name(p: String) -> Result(Nil, StorageError) {
  case is_internal(base_name(p)) {
    True -> Error(port.InvalidPath("reserved file name: " <> p))
    False -> Ok(Nil)
  }
}

/// The last segment of a path.
@external(erlang, "filename", "basename")
pub fn base_name(p: String) -> String

@external(erlang, "kozo_localfs_ffi", "is_internal")
pub fn is_internal(name: String) -> Bool

@external(erlang, "kozo_localfs_ffi", "open_root")
fn open_root(root: String) -> Result(String, StorageError)

@external(erlang, "kozo_localfs_ffi", "list")
fn list(root: String, p: String) -> Result(List(Entry), StorageError)

@external(erlang, "kozo_localfs_ffi", "stat")
fn stat(root: String, p: String) -> Result(Stat, StorageError)

@external(erlang, "kozo_localfs_ffi", "read_range")
fn read_range(
  root: String,
  p: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, StorageError)

@external(erlang, "kozo_localfs_ffi", "read_all")
fn read_all(root: String, p: String) -> Result(BitArray, StorageError)

@external(erlang, "kozo_localfs_ffi", "write_atomic")
fn write_atomic(
  root: String,
  p: String,
  data: BitArray,
) -> Result(Nil, StorageError)

@external(erlang, "kozo_localfs_ffi", "read_head")
fn read_head(root: String, p: String) -> Result(port.Versioned, StorageError)

@external(erlang, "kozo_localfs_ffi", "publish")
fn publish(
  root: String,
  p: String,
  expected: port.Expected,
  data: BitArray,
) -> Result(Nil, StorageError)

@external(erlang, "kozo_localfs_ffi", "delete")
fn delete(root: String, p: String) -> Result(Nil, StorageError)

@external(erlang, "kozo_localfs_ffi", "mkdir_p")
fn mkdir_p(root: String, p: String) -> Result(Nil, StorageError)

@external(erlang, "kozo_localfs_ffi", "test_connection")
fn test_connection(root: String) -> Result(String, StorageError)
