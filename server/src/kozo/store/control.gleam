//// The control plane's persistence (DESIGN.md D7): JSON entity files under
//// `.kozo/` of the instance `Storage`, written with `write_atomic`.  The
//// server keeps no state of its own and caches nothing: every read goes to
//// the storage, so replicas sharing it always see each other's writes
//// (revocations included).  Per-entity locks serialize this node's
//// read-modify-write cycles; two replicas changing the same entity at the
//// same moment is last-writer-wins (the storage has no compare-and-swap).
//// Audit events are JSON lines on stdout (12-factor), never files.

import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/io
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/storage/port.{type Storage, type StorageError}

pub opaque type Control {
  Control(storage: Storage)
}

pub fn new(storage: Storage) -> Control {
  Control(storage:)
}

pub fn storage(c: Control) -> Storage {
  c.storage
}

/// What `update` does with the entity.
pub type Change(a) {
  Keep
  Put(a)
  Remove
}

/// An entity, `None` if its file does not exist.
pub fn read(
  c: Control,
  path: String,
  decoder: Decoder(a),
) -> Result(Option(a), StorageError) {
  use bytes <- result.try(fresh_bytes(c, path))
  decode_bytes(path, bytes, decoder)
}

fn decode_bytes(
  path: String,
  bytes: Option(BitArray),
  decoder: Decoder(a),
) -> Result(Option(a), StorageError) {
  case bytes {
    None -> Ok(None)
    Some(b) ->
      case json.parse_bits(b, decoder) {
        Ok(v) -> Ok(Some(v))
        Error(e) ->
          Error(port.IoError("corrupt " <> path <> ": " <> string.inspect(e)))
      }
  }
}

fn fresh_bytes(
  c: Control,
  path: String,
) -> Result(Option(BitArray), StorageError) {
  case c.storage.read_all(path) {
    Ok(b) -> Ok(Some(b))
    Error(port.NotFound) -> Ok(None)
    Error(e) -> Error(e)
  }
}

pub fn write(
  c: Control,
  path: String,
  value: Json,
) -> Result(Nil, StorageError) {
  let bytes = bit_array.from_string(json.to_string(value))
  use _ <- result.try(c.storage.mkdir_p(parent(path)))
  c.storage.write_atomic(path, bytes)
}

pub fn remove(c: Control, path: String) -> Result(Nil, StorageError) {
  case c.storage.delete(path) {
    Ok(Nil) | Error(port.NotFound) -> Ok(Nil)
    Error(e) -> Error(e)
  }
}

/// Read the entity fresh from storage, decide, and write the decision, with
/// no other `update` of the same path in this node in between.  `decide`'s
/// own errors pass through; storage errors go through `storage_error`.
pub fn update(
  c: Control,
  path: String,
  decoder: Decoder(a),
  encode: fn(a) -> Json,
  storage_error: fn(StorageError) -> e,
  decide: fn(Option(a)) -> Result(#(Change(a), b), e),
) -> Result(b, e) {
  use <- with_lock(path)
  use current <- result.try(
    read(c, path, decoder)
    |> result.map_error(storage_error),
  )
  use #(change, answer) <- result.try(decide(current))
  let written = case change {
    Keep -> Ok(Nil)
    Put(v) -> write(c, path, encode(v))
    Remove -> remove(c, path)
  }
  written |> result.map_error(storage_error) |> result.replace(answer)
}

/// The names (without `.json`) of the entities in a directory.
pub fn names(c: Control, dir: String) -> Result(List(String), StorageError) {
  case c.storage.list(dir) {
    Ok(entries) ->
      Ok(
        list.filter_map(entries, fn(e) {
          case e.is_dir, string.ends_with(e.path, ".json") {
            False, True -> Ok(e.path |> base_name |> string.drop_end(5))
            _, _ -> Error(Nil)
          }
        }),
      )
    Error(port.NotFound) -> Ok([])
    Error(e) -> Error(e)
  }
}

/// Emit an audit event: one JSON line on stdout, `{"audit": ...}`.
pub fn audit(_c: Control, event: Json) -> Nil {
  io.println(json.to_string(json.object([#("audit", event)])))
}

fn parent(path: String) -> String {
  case list.reverse(string.split(path, "/")) {
    [_] | [] -> ""
    [_, ..rest] -> string.join(list.reverse(rest), "/")
  }
}

@external(erlang, "filename", "basename")
fn base_name(p: String) -> String

@external(erlang, "kozo_control_ffi", "with_lock")
fn with_lock(key: String, run: fn() -> a) -> a
