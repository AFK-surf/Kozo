//// `Storage` over an in-memory tree, for tests.  It behaves
//// like a file system where it matters: paths are checked, a file needs its
//// directory, and every write moves the clock.

import gleam/result
import kozo/storage/port.{type Entry, type Stat, type Storage, type StorageError}

pub type Tree

@external(erlang, "kozo_mem_storage_ffi", "new")
pub fn new_tree() -> Tree

@external(erlang, "kozo_mem_storage_ffi", "list")
fn list(tree: Tree, dir: String) -> Result(List(Entry), StorageError)

@external(erlang, "kozo_mem_storage_ffi", "stat")
fn stat(tree: Tree, path: String) -> Result(Stat, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "read_range")
fn read_range(
  tree: Tree,
  path: String,
  start: Int,
  length: Int,
) -> Result(BitArray, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "read_all")
fn read_all(tree: Tree, path: String) -> Result(BitArray, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "write")
fn write(tree: Tree, path: String, bytes: BitArray) -> Result(Nil, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "delete")
fn delete(tree: Tree, path: String) -> Result(Nil, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "mkdir_p")
fn mkdir_p(tree: Tree, path: String) -> Result(Nil, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "read_head")
fn read_head(tree: Tree, path: String) -> Result(port.Versioned, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "publish")
fn publish(
  tree: Tree,
  path: String,
  expected: port.Expected,
  bytes: BitArray,
) -> Result(Nil, StorageError)

type Temp

@external(erlang, "kozo_mem_storage_ffi", "temp_open")
fn temp_open(tree: Tree) -> Result(Temp, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "temp_write")
fn temp_write(
  tree: Tree,
  temp: Temp,
  chunk: BitArray,
) -> Result(Nil, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "temp_commit")
fn temp_commit(
  tree: Tree,
  temp: Temp,
  path: String,
) -> Result(Nil, StorageError)

@external(erlang, "kozo_mem_storage_ffi", "temp_abort")
fn temp_abort(tree: Tree, temp: Temp) -> Nil

/// How many streamed writes are neither committed nor aborted.
@external(erlang, "kozo_mem_storage_ffi", "temps")
pub fn temps(tree: Tree) -> Int

/// The largest piece any streamed write was handed.
@external(erlang, "kozo_mem_storage_ffi", "largest_chunk")
pub fn largest_chunk(tree: Tree) -> Int

/// How many writes and deletes the tree has seen: a test that reads must
/// leave it where it was.
@external(erlang, "kozo_mem_storage_ffi", "writes")
pub fn writes(tree: Tree) -> Int

/// Give a file a new mtime without changing its bytes.
@external(erlang, "kozo_mem_storage_ffi", "touch")
pub fn touch(tree: Tree, path: String) -> Nil

pub fn storage(tree: Tree) -> Storage {
  port.Storage(
    list: list(tree, _),
    stat: stat(tree, _),
    read_range: fn(path, start, length) {
      read_range(tree, path, start, length)
    },
    read_all: read_all(tree, _),
    write_atomic: fn(path, bytes) { write(tree, path, bytes) },
    delete: delete(tree, _),
    mkdir_p: mkdir_p(tree, _),
    test_connection: fn() { Ok("memory") },
    publication: port.ConditionalHead,
    read_head: read_head(tree, _),
    publish: fn(p, expected, bytes) { publish(tree, p, expected, bytes) },
    open_temp_write: fn(prefix) {
      use _ <- result.try(mkdir_p(tree, prefix))
      use temp <- result.map(temp_open(tree))
      port.WriteHandle(
        write: temp_write(tree, temp, _),
        commit: temp_commit(tree, temp, _),
        abort: fn() { temp_abort(tree, temp) },
      )
    },
  )
}

pub fn new() -> #(Tree, Storage) {
  let tree = new_tree()
  #(tree, storage(tree))
}

/// Put a file there as an external tool would, creating its folders.
pub fn plant(tree: Tree, path: String, content: String) -> Nil {
  let assert Ok(_) = case parent(path) {
    "" -> Ok(Nil)
    dir -> mkdir_p(tree, dir)
  }
  let assert Ok(_) = write(tree, path, <<content:utf8>>)
  Nil
}

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

fn parent(path: String) -> String {
  case dirname(path) {
    "." -> ""
    dir -> dir
  }
}
