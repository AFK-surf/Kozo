//// Candidate import progress in a private publication, using the same
//// conditional head or append slots as the workspace itself.

import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage}
import kozo/store/workspace_record.{type Format}
import kozo/sync/data
import kozo/sync/head.{type Observed, type Pointer}
import kozo/sync/model

pub type Checkpoint {
  Checkpoint(source: String, offset: Int, records: String, observed: Observed)
}

pub fn open(
  storage: Storage,
  format: Format,
  epoch: String,
  source: String,
) -> Result(Checkpoint, Problem) {
  use existing <- result.try(head.observe_candidate(storage, format))
  use observed <- result.try(case existing {
    Some(observed) -> Ok(observed)
    None -> {
      use _ <- result.try(head.prepare_storage(storage, format))
      use initial <- result.try(save(storage, epoch, 1, "", source, 0, ""))
      case head.publish_initial(storage, format, initial) {
        Ok(_) | Error(problem.OutcomeUnknown(_)) ->
          head.observe(storage, format)
        Error(error) -> Error(error)
      }
    }
  })
  use bytes <- result.try(data.get(
    storage,
    "progress",
    observed.pointer.reference,
  ))
  use #(stored, offset, records) <- result.try(data.decode(bytes, decoder()))
  case
    observed.pointer.cursor.epoch == epoch
    && observed.pointer.cursor.commit_id == observed.pointer.reference
    && offset >= observed.pointer.cursor.seq - 1
    && { records == "" || data.is_hash(records) }
    && data.is_hash(stored)
  {
    False -> Error(data.corrupt("invalid migration checkpoint"))
    True if stored != source ->
      Error(problem.Conflict("migration_source_changed"))
    True -> Ok(Checkpoint(source, offset, records, observed))
  }
}

pub fn advance(
  storage: Storage,
  format: Format,
  before: Checkpoint,
  offset: Int,
  records: String,
) -> Result(Checkpoint, Problem) {
  let cursor = before.observed.pointer.cursor
  use next <- result.try(save(
    storage,
    cursor.epoch,
    cursor.seq + 1,
    cursor.commit_id,
    before.source,
    offset,
    records,
  ))
  use _ <- result.try(head.advance(storage, format, before.observed, next))
  use found <- result.try(head.observe(storage, format))
  case found.pointer == next {
    True -> Ok(Checkpoint(before.source, offset, records, found))
    False if found.pointer == before.observed.pointer ->
      Error(problem.OutcomeUnknown("migration checkpoint outcome is unknown"))
    False -> Error(problem.Conflict("migration_checkpoint_advanced"))
  }
}

fn save(
  storage: Storage,
  epoch: String,
  seq: Int,
  parent: String,
  source: String,
  offset: Int,
  records: String,
) -> Result(Pointer, Problem) {
  let bytes =
    data.bytes(
      json.object([
        #("source", json.string(source)),
        #("offset", json.int(offset)),
        #("records", json.string(records)),
      ]),
    )
  use reference <- result.map(data.put(storage, "progress", bytes))
  head.Pointer(model.Cursor(epoch, seq, reference), parent, reference)
}

fn decoder() -> decode.Decoder(#(String, Int, String)) {
  use source <- decode.field("source", decode.string)
  use offset <- decode.field("offset", decode.int)
  use records <- decode.field("records", decode.string)
  decode.success(#(source, offset, records))
}
