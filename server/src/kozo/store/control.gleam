//// Stateless control-plane entities in the instance storage. A supported
//// backend publishes each entity conditionally, independently of every
//// other entity. Ordinary SFTP deployments retain per-node serialization.

import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/io
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/storage/port.{type Expected, type Storage, type StorageError}
import kozo/store/id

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
      case json.parse_bits(b, record_decoder(decoder)) {
        Ok(v) -> Ok(v)
        Error(e) ->
          Error(port.IoError("corrupt " <> path <> ": " <> string.inspect(e)))
      }
  }
}

fn record_decoder(entity: Decoder(a)) -> Decoder(Option(a)) {
  let record = {
    // The marker makes each publication unique, including a tombstone.
    use _ <- decode.field("_kozo_revision", decode.string)
    use value <- decode.field("entity", decode.optional(entity))
    decode.success(value)
  }
  decode.one_of(record, [decode.map(entity, Some)])
}

fn revision(value: Option(Json)) -> BitArray {
  json.object([
    #("v", json.int(1)),
    #("_kozo_revision", json.string(id.new("rev"))),
    #("entity", json.nullable(value, fn(value) { value })),
  ])
  |> json.to_string
  |> bit_array.from_string
}

fn fresh_bytes(
  c: Control,
  path: String,
) -> Result(Option(BitArray), StorageError) {
  case c.storage.publication {
    port.PublicationUnsupported ->
      case c.storage.read_all(path) {
        Ok(b) -> Ok(Some(b))
        Error(port.NotFound) -> Ok(None)
        Error(e) -> Error(e)
      }
    _ -> read_revision(c, path) |> result.map(fn(record) { record.1 })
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

/// Initialize a fresh entity through the same publication path as updates.
pub fn create(
  c: Control,
  path: String,
  decoder: Decoder(a),
  encode: fn(a) -> Json,
  value: a,
) -> Result(Nil, StorageError) {
  update(c, path, decoder, encode, fn(error) { error }, fn(current) {
    case current {
      None -> Ok(#(Put(value), Nil))
      Some(_) -> Error(port.AlreadyExists)
    }
  })
}

/// Read, decide, and publish one entity. A known conditional-write loss
/// reruns the decision with the winner's current state. A callback may
/// prepare durable side effects only if losing leaves them unreachable.
pub fn update(
  c: Control,
  path: String,
  decoder: Decoder(a),
  encode: fn(a) -> Json,
  storage_error: fn(StorageError) -> e,
  decide: fn(Option(a)) -> Result(#(Change(a), b), e),
) -> Result(b, e) {
  case c.storage.publication {
    port.PublicationUnsupported -> {
      use <- with_lock(path)
      use bytes <- result.try(
        fresh_bytes(c, path) |> result.map_error(storage_error),
      )
      use _ <- result.try(
        require_legacy(bytes) |> result.map_error(storage_error),
      )
      use current <- result.try(
        decode_bytes(path, bytes, decoder) |> result.map_error(storage_error),
      )
      use #(change, answer) <- result.try(decide(current))
      let written = case change {
        Keep -> Ok(Nil)
        Put(v) -> write(c, path, encode(v))
        Remove -> remove(c, path)
      }
      written |> result.map_error(storage_error) |> result.replace(answer)
    }
    _ -> conditional_update(c, path, decoder, encode, storage_error, decide, 32)
  }
}

fn require_legacy(bytes: Option(BitArray)) -> Result(Nil, StorageError) {
  case bytes {
    None -> Ok(Nil)
    Some(bytes) ->
      case
        json.parse_bits(bytes, decode.at(["_kozo_revision"], decode.string))
      {
        Ok(_) -> Error(port.UnsupportedPublication)
        Error(_) -> Ok(Nil)
      }
  }
}

fn read_revision(
  c: Control,
  path: String,
) -> Result(#(Expected, Option(BitArray)), StorageError) {
  case c.storage.read_head(path) {
    Ok(current) -> Ok(#(port.Matching(current.version), Some(current.bytes)))
    Error(port.NotFound) -> Ok(#(port.Absent, None))
    Error(err) -> Error(err)
  }
}

fn conditional_update(
  c: Control,
  path: String,
  decoder: Decoder(a),
  encode: fn(a) -> Json,
  storage_error: fn(StorageError) -> e,
  decide: fn(Option(a)) -> Result(#(Change(a), b), e),
  attempts: Int,
) -> Result(b, e) {
  use #(expected, bytes) <- result.try(
    read_revision(c, path) |> result.map_error(storage_error),
  )
  use current <- result.try(
    decode_bytes(path, bytes, decoder) |> result.map_error(storage_error),
  )
  use #(change, answer) <- result.try(decide(current))
  case change {
    Keep -> Ok(answer)
    Remove if current == None -> Ok(answer)
    Put(_) | Remove -> {
      let next = case change {
        Put(entity) -> revision(Some(encode(entity)))
        _ -> revision(None)
      }
      use _ <- result.try(
        c.storage.mkdir_p(parent(path)) |> result.map_error(storage_error),
      )
      let publication = c.storage.publish(path, expected, next)
      case verify_publication(c, path, next, publication) {
        Ok(Nil) -> Ok(answer)
        Error(port.PreconditionFailed) if attempts > 1 ->
          conditional_update(
            c,
            path,
            decoder,
            encode,
            storage_error,
            decide,
            attempts - 1,
          )
        Error(port.PreconditionFailed) ->
          Error(storage_error(port.IoError("control entity is busy: " <> path)))
        Error(err) -> Error(storage_error(err))
      }
    }
  }
}

/// Treat our exact durable bytes as confirmation even when the adapter
/// reported a failed precondition. Some HTTP transports can resend a PUT.
fn verify_publication(
  c: Control,
  path: String,
  bytes: BitArray,
  publication: Result(Nil, StorageError),
) -> Result(Nil, StorageError) {
  case publication {
    Error(port.PreconditionFailed) | Error(port.OutcomeUnknown(_)) ->
      case c.storage.read_head(path) {
        Ok(winner) if winner.bytes == bytes -> Ok(Nil)
        Ok(_) | Error(port.NotFound) -> publication
        // An unknown outcome stays unknown if verification also failed.
        Error(error) ->
          case publication {
            Error(port.OutcomeUnknown(_)) -> publication
            _ -> Error(error)
          }
      }
    _ -> publication
  }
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
