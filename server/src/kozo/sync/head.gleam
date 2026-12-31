//// Storage publication for one synchronized workspace. A format record
//// activates the namespace after its first immutable commit is durable.

import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage, type Version}
import kozo/store/id
import kozo/store/workspace_record.{
  type Format, type Location, Append, Head, Location,
}
import kozo/sync/data
import kozo/sync/model.{type Cursor, Cursor}

// Writers contend only for the next permanent slot. Updating the hint at
// this interval bounds its normal staleness without moving it on every write.
const hint_interval = 64

pub type Pointer {
  Pointer(cursor: Cursor, parent: String, reference: String)
}

pub type Observed {
  Observed(pointer: Pointer, version: Version)
}

pub type Publication {
  Published
  Raced
  Uncertain
}

pub fn content(space: Storage, location: Location) -> Storage {
  port.scoped(space, content_path(location))
}

pub fn content_path(location: Location) -> String {
  ".kozo/sync/" <> location.namespace
}

pub fn payload(publication: Storage, epoch: String) -> Storage {
  port.scoped(publication, payload_path(epoch))
}

pub fn payload_path(epoch: String) -> String {
  "payload/" <> epoch
}

pub fn compatible(storage: Storage, format: Format) -> Result(Nil, Problem) {
  case storage.publication, format {
    port.ConditionalHead, Head | port.AppendOnly, Append -> Ok(Nil)
    _, _ -> Error(data.corrupt("incompatible publication format"))
  }
}

/// Validate the instance's declared capability before serving writes.
pub fn verify_publication(root: Storage) -> Result(Nil, Problem) {
  let probe = ".kozo/.publication-probes/" <> id.random_hex(16)
  use _ <- result.try(data.io(port.verify_publication(root, probe)))
  data.io(root.mkdir_p(".kozo/workspaces"))
}

pub fn prepare(space: Storage) -> Result(Location, Problem) {
  let format = case space.publication {
    port.ConditionalHead -> Ok(Head)
    port.AppendOnly -> Ok(Append)
    port.PublicationUnsupported ->
      Error(problem.Unavailable("storage does not support sync publication"))
  }
  use format <- result.try(format)
  let location = Location(id.random_hex(16), format, None)
  use _ <- result.map(prepare_storage(content(space, location), format))
  location
}

pub fn prepare_storage(
  publication: Storage,
  format: Format,
) -> Result(Nil, Problem) {
  use _ <- result.try(compatible(publication, format))
  use _ <- result.try(data.io(publication.mkdir_p("")))
  case format {
    Append -> data.io(publication.mkdir_p("slots"))
    Head -> Ok(Nil)
  }
}

pub fn publish_initial(
  storage: Storage,
  format: Format,
  pointer: Pointer,
) -> Result(Nil, Problem) {
  let path = case format {
    Head -> "head"
    Append -> slot(1)
  }
  put_initial(storage, path, pointer)
}

/// An empty private publication has no first pointer. Once one exists,
/// resolve it with the same rules as an active workspace.
pub fn observe_candidate(
  storage: Storage,
  format: Format,
) -> Result(Option(Observed), Problem) {
  case format {
    Head -> read(storage, "head")
    Append -> {
      use first <- result.try(read_slot(storage, 1))
      case first {
        Some(first) -> find_tail(storage, Some(first)) |> result.map(Some)
        None -> Ok(None)
      }
    }
  }
}

fn put_initial(
  storage: Storage,
  path: String,
  pointer: Pointer,
) -> Result(Nil, Problem) {
  case storage.publish(path, port.Absent, data.bytes(to_json(pointer))) {
    Ok(_) -> Ok(Nil)
    Error(port.PreconditionFailed) | Error(port.OutcomeUnknown(_)) ->
      case read(storage, path) {
        Ok(Some(observed)) if observed.pointer == pointer -> Ok(Nil)
        Ok(_) ->
          Error(problem.OutcomeUnknown("initial sync head outcome is unknown"))
        Error(error) -> Error(error)
      }
    Error(error) -> Error(problem.storage_problem(error))
  }
}

pub fn observe(storage: Storage, format: Format) -> Result(Observed, Problem) {
  case format {
    Head -> need(storage, "head")
    Append -> find_tail(storage, None)
  }
}

pub fn advance(
  storage: Storage,
  format: Format,
  old: Observed,
  next: Pointer,
) -> Result(Publication, Problem) {
  let #(path, expected) = case format {
    Head -> #("head", port.Matching(old.version))
    Append -> #(slot(next.cursor.seq), port.Absent)
  }
  case storage.publish(path, expected, data.bytes(to_json(next))) {
    Ok(_) -> {
      case format == Append && next.cursor.seq % hint_interval == 1 {
        True -> update_hint(storage, next)
        False -> Nil
      }
      Ok(Published)
    }
    Error(port.PreconditionFailed) -> Ok(Raced)
    Error(port.OutcomeUnknown(_)) -> Ok(Uncertain)
    Error(error) -> Error(problem.storage_problem(error))
  }
}

fn update_hint(storage: Storage, pointer: Pointer) -> Nil {
  case read(storage, "hint") {
    Ok(None) -> {
      let _ = storage.publish("hint", port.Absent, data.bytes(to_json(pointer)))
      Nil
    }
    Ok(Some(hint)) if hint.pointer.cursor.seq < pointer.cursor.seq -> {
      let _ =
        storage.publish(
          "hint",
          port.Matching(hint.version),
          data.bytes(to_json(pointer)),
        )
      Nil
    }
    _ -> Nil
  }
}

fn find_tail(
  storage: Storage,
  first: Option(Observed),
) -> Result(Observed, Problem) {
  use hint <- result.try(read(storage, "hint"))
  let start = case hint {
    None ->
      case first {
        Some(first) -> Ok(first)
        None -> at(storage, 1)
      }
    Some(hint) -> {
      use slot <- result.try(at(storage, hint.pointer.cursor.seq))
      case slot.pointer == hint.pointer {
        True -> Ok(slot)
        False -> Error(data.corrupt("publication hint differs from its slot"))
      }
    }
  }
  use start <- result.try(start)
  use tail <- result.try(exponential(storage, start, 1))
  validate_parent(storage, tail)
}

fn exponential(
  storage: Storage,
  low: Observed,
  distance: Int,
) -> Result(Observed, Problem) {
  let seq = low.pointer.cursor.seq + distance
  use record <- result.try(read_slot(storage, seq))
  case record {
    Some(high) -> exponential(storage, high, distance * 2)
    None -> binary(storage, low, seq)
  }
}

fn binary(
  storage: Storage,
  low: Observed,
  high: Int,
) -> Result(Observed, Problem) {
  case high - low.pointer.cursor.seq {
    1 -> Ok(low)
    _ -> {
      let seq = low.pointer.cursor.seq + { high - low.pointer.cursor.seq } / 2
      use record <- result.try(read_slot(storage, seq))
      case record {
        Some(next) -> binary(storage, next, high)
        None -> binary(storage, low, seq)
      }
    }
  }
}

fn validate_parent(
  storage: Storage,
  tail: Observed,
) -> Result(Observed, Problem) {
  case tail.pointer.cursor.seq {
    1 if tail.pointer.parent == "" -> Ok(tail)
    seq if seq > 1 -> {
      use parent <- result.try(at(storage, seq - 1))
      case tail.pointer.parent == parent.pointer.cursor.commit_id {
        True -> Ok(tail)
        False -> Error(data.corrupt("publication slot parent mismatch"))
      }
    }
    _ -> Error(data.corrupt("invalid first publication slot"))
  }
}

fn slot(seq: Int) -> String {
  "slots/" <> int.to_string(seq)
}

fn at(storage: Storage, seq: Int) -> Result(Observed, Problem) {
  use record <- result.try(read_slot(storage, seq))
  option.to_result(record, data.corrupt("missing publication slot"))
}

fn read_slot(storage: Storage, seq: Int) -> Result(Option(Observed), Problem) {
  use observed <- result.try(read(storage, slot(seq)))
  case observed {
    Some(value) if value.pointer.cursor.seq != seq ->
      Error(data.corrupt("publication slot sequence mismatch"))
    _ -> Ok(observed)
  }
}

fn need(storage: Storage, path: String) -> Result(Observed, Problem) {
  use record <- result.try(read(storage, path))
  option.to_result(record, data.corrupt("missing published pointer"))
}

fn read(storage: Storage, path: String) -> Result(Option(Observed), Problem) {
  case storage.read_head(path) {
    Error(port.NotFound) -> Ok(None)
    Error(error) -> Error(problem.storage_problem(error))
    Ok(record) -> {
      use pointer <- result.try(data.decode(record.bytes, pointer_decoder()))
      case
        pointer.cursor.seq > 0
        && data.is_hash(pointer.reference)
        && valid_epoch(pointer.cursor.epoch)
      {
        True -> Ok(Some(Observed(pointer, record.version)))
        False -> Error(data.corrupt("invalid published pointer"))
      }
    }
  }
}

fn valid_epoch(value: String) -> Bool {
  case value {
    "epoch_" <> suffix ->
      string.code_unit_size(suffix) == 26
      && list.all(string.to_graphemes(suffix), string.contains(
        "0123456789ABCDEFGHJKMNPQRSTVWXYZ",
        _,
      ))
    _ -> False
  }
}

pub fn cursor_json(cursor: Cursor) -> json.Json {
  json.object([
    #("epoch", json.string(cursor.epoch)),
    #("seq", json.int(cursor.seq)),
    #("commit_id", json.string(cursor.commit_id)),
  ])
}

pub fn cursor_decoder() -> Decoder(Cursor) {
  use epoch <- decode.field("epoch", decode.string)
  use seq <- decode.field("seq", decode.int)
  use commit_id <- decode.field("commit_id", decode.string)
  decode.success(Cursor(epoch, seq, commit_id))
}

pub fn to_json(pointer: Pointer) -> json.Json {
  json.object([
    #("cursor", cursor_json(pointer.cursor)),
    #("parent", json.string(pointer.parent)),
    #("ref", json.string(pointer.reference)),
  ])
}

pub fn pointer_decoder() -> Decoder(Pointer) {
  use cursor <- decode.field("cursor", cursor_decoder())
  use parent <- decode.field("parent", decode.string)
  use reference <- decode.field("ref", decode.string)
  decode.success(Pointer(cursor, parent, reference))
}
