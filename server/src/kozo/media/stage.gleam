//// Resumable uploads for one actor in one synchronization workspace.
//// Upload metadata and part positions are created once. A successful seal
//// identifies verified bytes, while the engine alone publishes references.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/http/transport.{type Reader}
import kozo/media/asset
import kozo/media/sniff
import kozo/storage/port.{type Storage, type StorageError, type WriteHandle}

pub const part_bytes = 1_048_576

pub const directory = ".kozo/sync-media"

const expired_seal = "!expired"

pub type Kind {
  Asset
  Markdown
  Zip
}

pub type Audience {
  Audience(members_rev: Int, target: Option(#(String, Int)))
}

pub type Plan {
  Plan(kind: Kind, sha256: String, size: Int, audience: Audience)
}

pub type Status {
  Status(plan: Plan, next_offset: Int, seal: Option(Seal))
}

pub type Seal {
  Seal(ext: Option(String))
}

pub type Error {
  Invalid
  Missing
  Expired
  Conflict
  Incomplete
  HashMismatch
  TooLarge(limit: Int)
  BadBody
  Denied(Problem)
  Media(asset.MediaError)
  Store(StorageError)
}

pub opaque type Scope {
  Scope(storage: Storage, prefix: String)
}

pub type Authorize =
  fn(Audience) -> Result(Nil, Problem)

pub type Source {
  Source(size: Int, read: fn(Int, Int) -> Result(BitArray, StorageError))
}

pub fn make(
  root: Storage,
  workspace_id: String,
  actor_id: String,
) -> Result(Scope, Error) {
  case
    workspace_id != "" && actor_id != "",
    string.contains(workspace_id, "/"),
    string.contains(workspace_id, "\\")
  {
    False, _, _ | _, True, _ | _, _, True -> Error(Invalid)
    True, False, False ->
      Ok(Scope(
        storage: port.scoped(root, "workspaces/" <> workspace_id),
        prefix: directory <> "/actors/" <> digest(<<actor_id:utf8>>),
      ))
  }
}

/// Shared bytes are addressed only by verified hash and detected extension.
/// A record's own extension is the one its documents name, and may differ.
/// Authorizing object reads and workspace publication are engine operations.
pub fn payload_path(hash: String, ext: String) -> String {
  directory <> "/" <> asset.path_of(hash, ext)
}

/// Whether `at` holds the bytes of a record with this hash and extension:
/// under its own extension, or under the one detected from the bytes.
pub fn is_payload(at: String, hash: String, ext: String) -> Bool {
  at == payload_path(hash, ext)
  || list.any(sniff.kinds, fn(kind) {
    at == payload_path(hash, sniff.ext(kind))
  })
}

pub fn start(
  scope: Scope,
  id: String,
  plan: Plan,
  max_bytes: Int,
  authorize: Authorize,
) -> Result(Status, Error) {
  use at <- result.try(upload_path(scope, id))
  use _ <- result.try(check_expired(scope.storage, at))
  use _ <- result.try(validate(plan, max_bytes))
  use _ <- result.try(check_audience(plan, authorize))
  use _ <- result.try(store_once(
    scope.storage,
    at <> "/plan",
    encode_plan(plan),
  ))
  inspect(scope.storage, at, plan)
}

pub fn plan(scope: Scope, id: String) -> Result(Plan, Error) {
  use at <- result.try(upload_path(scope, id))
  read_plan(scope.storage, at)
}

pub fn status(scope: Scope, id: String) -> Result(Status, Error) {
  use at <- result.try(upload_path(scope, id))
  use plan <- result.try(read_plan(scope.storage, at))
  inspect(scope.storage, at, plan)
}

pub fn put_part(
  scope: Scope,
  id: String,
  offset: Int,
  reader: Reader,
  authorize: Authorize,
) -> Result(Status, Error) {
  use at <- result.try(upload_path(scope, id))
  let storage = scope.storage
  use _ <- result.try(check_expired(storage, at))
  use plan <- result.try(read_plan(storage, at))
  use _ <- result.try(check_audience(plan, authorize))
  use _ <- result.try(
    case offset >= 0 && offset < plan.size && offset % part_bytes == 0 {
      True -> Ok(Nil)
      False -> Error(Invalid)
    },
  )
  let index = offset / part_bytes
  use _ <- result.try(require_previous(storage, at, index))
  let size = int.min(part_bytes, plan.size - offset)
  use bytes <- result.try(
    transport.read_all(reader, size) |> result.replace_error(BadBody),
  )
  use _ <- result.try(case bit_array.byte_size(bytes) == size {
    True -> Ok(Nil)
    False -> Error(BadBody)
  })
  let hash = digest(bytes)
  case read_part_hash(storage, at, index) {
    Ok(existing) if existing == hash -> inspect(storage, at, plan)
    Ok(_) -> Error(Conflict)
    Error(Missing) -> {
      use _ <- result.try(check_expired(storage, at))
      // Immutable bytes precede the slot. A competing part can only leave
      // inaccessible bytes after losing the conditional write of its slot.
      use _ <- result.try(write_part(storage, at, hash, bytes))
      use _ <- result.try(check_audience(plan, authorize))
      use _ <- result.try(
        store_once(storage, part_slot(at, index), <<hash:utf8>>),
      )
      use _ <- result.try(check_expired(storage, at))
      Ok(Status(plan, offset + size, None))
    }
    Error(error) -> Error(error)
  }
}

pub fn seal(
  scope: Scope,
  id: String,
  authorize: Authorize,
) -> Result(Status, Error) {
  use at <- result.try(upload_path(scope, id))
  let storage = scope.storage
  use _ <- result.try(check_expired(storage, at))
  use plan <- result.try(read_plan(storage, at))
  use _ <- result.try(check_audience(plan, authorize))
  use status <- result.try(inspect(storage, at, plan))
  case status.seal, status.next_offset == plan.size {
    Some(_), _ -> Ok(status)
    None, False -> Error(Incomplete)
    None, True -> {
      use sealed <- result.try(assemble(storage, at, plan))
      use _ <- result.try(check_audience(plan, authorize))
      use _ <- result.try(write_seal(storage, at, sealed))
      Ok(Status(..status, seal: Some(sealed)))
    }
  }
}

fn write_seal(
  storage: Storage,
  at: String,
  sealed: Seal,
) -> Result(Nil, Error) {
  let tag = case sealed.ext {
    Some(ext) -> ext
    None -> "-"
  }
  case store_once(storage, at <> "/seal", <<tag:utf8>>) {
    Error(Conflict) -> {
      use _ <- result.try(check_expired(storage, at))
      Error(Conflict)
    }
    outcome -> outcome
  }
}

/// One raw PUT streams to the same verified content address as multipart
/// uploads. Freeze the measured plan before commit, then seal it for the
/// ordinary PublishAsset transaction. Concurrent retries agree on both.
pub fn put_asset(
  scope: Scope,
  id: String,
  audience: Audience,
  max_bytes: Int,
  reader: Reader,
  authorize: Authorize,
) -> Result(asset.Asset, Error) {
  use at <- result.try(upload_path(scope, id))
  use _ <- result.try(authorize(audience) |> result.map_error(Denied))
  use upload <- result.try(
    asset.begin_at(scope.storage, at, max_bytes) |> result.map_error(Media),
  )
  use upload <- result.try(feed_asset(upload, reader))
  use found <- result.try(
    asset.finish_checked(upload, payload_path, Media, fn(found) {
      let plan = Plan(Asset, found.hash, found.size, audience)
      start(scope, id, plan, max_bytes, authorize) |> result.replace(Nil)
    }),
  )
  use _ <- result.try(authorize(audience) |> result.map_error(Denied))
  use _ <- result.try(write_seal(scope.storage, at, Seal(Some(found.ext))))
  Ok(found)
}

fn feed_asset(
  upload: asset.Upload,
  reader: Reader,
) -> Result(asset.Upload, Error) {
  case reader(transport.read_chunk_bytes) {
    Error(_) -> {
      asset.cancel(upload)
      Error(BadBody)
    }
    Ok(transport.Done) -> Ok(upload)
    Ok(transport.Chunk(bytes, next)) -> {
      use upload <- result.try(
        asset.feed(upload, bytes)
        |> result.map_error(fn(e) {
          case e {
            asset.TooLarge(limit) -> TooLarge(limit)
            _ -> Media(e)
          }
        }),
      )
      feed_asset(upload, next)
    }
  }
}

/// Called by transaction preparation after verifying this upload's intent
/// against the affected documents. Guessing a hash proves no ownership.
/// Documents name a file by the extension it came with (`.jpeg`, a WebP saved
/// as `.jpg`). The answer describes the bytes under their detected extension.
pub fn resolve_asset(
  scope: Scope,
  id: String,
  hash: String,
  ext: String,
) -> Result(asset.Asset, Error) {
  use current <- result.try(status(scope, id))
  case current.plan.kind, current.plan.sha256, current.seal {
    Asset, found, Some(Seal(Some(found_ext)))
      if found == hash
    -> {
      use _ <- result.try(case asset.supported_extension(ext) {
        True -> Ok(Nil)
        False -> Error(Conflict)
      })
      use media <- result.try(
        asset.describe_at(
          scope.storage,
          payload_path(hash, found_ext),
          hash,
          found_ext,
        )
        |> result.map_error(Media),
      )
      case media.size == current.plan.size {
        True -> Ok(media)
        False -> corrupt("invalid sealed asset size")
      }
    }
    _, _, None -> Error(Incomplete)
    _, _, _ -> Error(Conflict)
  }
}

/// The sealed original stays in the actor's stage even if import fails.
pub fn original(scope: Scope, id: String, kind: Kind) -> Result(Source, Error) {
  use at <- result.try(upload_path(scope, id))
  use current <- result.try(status(scope, id))
  case current.plan.kind == kind && kind != Asset, current.seal {
    True, Some(Seal(None)) -> {
      let original = at <> "/original"
      use found <- result.try(
        scope.storage.stat(original) |> result.map_error(Store),
      )
      case !found.is_dir && found.size == current.plan.size {
        True ->
          Ok(
            Source(found.size, fn(offset, length) {
              scope.storage.read_range(original, offset, length)
            }),
          )
        False -> corrupt("invalid sealed original size")
      }
    }
    True, None -> Error(Incomplete)
    _, _ -> Error(Conflict)
  }
}

pub fn kind_name(kind: Kind) -> String {
  case kind {
    Asset -> "asset"
    Markdown -> "markdown"
    Zip -> "zip"
  }
}

pub fn parse_kind(name: String) -> Result(Kind, Error) {
  case name {
    "asset" -> Ok(Asset)
    "markdown" -> Ok(Markdown)
    "zip" -> Ok(Zip)
    _ -> Error(Invalid)
  }
}

fn validate(plan: Plan, max_bytes: Int) -> Result(Nil, Error) {
  let valid_target = case plan.audience.target {
    None -> True
    Some(#(id, rev)) -> id != "" && rev >= 0
  }
  case
    asset.is_hash(plan.sha256)
    && plan.audience.members_rev >= 0
    && valid_target
    && plan.size >= 0
    && { plan.size > 0 || plan.kind == Markdown }
  {
    False -> Error(Invalid)
    True if plan.size > max_bytes -> Error(TooLarge(max_bytes))
    True -> Ok(Nil)
  }
}

fn check_audience(plan: Plan, authorize: Authorize) -> Result(Nil, Error) {
  authorize(plan.audience) |> result.map_error(Denied)
}

fn inspect(storage: Storage, at: String, plan: Plan) -> Result(Status, Error) {
  case read_record(storage, at <> "/seal") {
    Ok(bytes) ->
      case bit_array.to_string(bytes) {
        Ok(found) if found == expired_seal -> Error(Expired)
        Ok("-") if plan.kind != Asset ->
          Ok(Status(plan, plan.size, Some(Seal(None))))
        Ok(ext) if plan.kind == Asset ->
          case asset.supported_extension(ext) {
            True -> Ok(Status(plan, plan.size, Some(Seal(Some(ext)))))
            False -> corrupt("invalid staged asset extension")
          }
        _ -> corrupt("invalid stage seal")
      }
    Error(port.NotFound) -> {
      let part_count = { plan.size + part_bytes - 1 } / part_bytes
      use next <- result.map(available(storage, at, 0, part_count))
      Status(plan, int.min(next * part_bytes, plan.size), None)
    }
    Error(error) -> Error(Store(error))
  }
}

/// Predecessor checks before creating a slot keep the set of slots
/// contiguous. Locate the first missing slot without a directory listing.
fn available(
  storage: Storage,
  at: String,
  low: Int,
  high: Int,
) -> Result(Int, Error) {
  case low == high {
    True -> Ok(low)
    False -> {
      let mid = { low + high } / 2
      case read_part_hash(storage, at, mid) {
        Ok(_) -> available(storage, at, mid + 1, high)
        Error(Missing) -> available(storage, at, low, mid)
        Error(error) -> Error(error)
      }
    }
  }
}

fn require_previous(
  storage: Storage,
  at: String,
  index: Int,
) -> Result(Nil, Error) {
  case index {
    0 -> Ok(Nil)
    _ ->
      case read_part_hash(storage, at, index - 1) {
        Ok(_) -> Ok(Nil)
        Error(Missing) -> Error(Incomplete)
        Error(error) -> Error(error)
      }
  }
}

fn upload_path(scope: Scope, id: String) -> Result(String, Error) {
  case string.length(id) == 32 && asset.is_hash(id <> id) {
    True -> Ok(scope.prefix <> "/uploads/" <> id)
    False -> Error(Invalid)
  }
}

fn part_slot(at: String, index: Int) -> String {
  at <> "/slots/" <> int.to_string(index)
}

fn part_payload(at: String, hash: String) -> String {
  at <> "/parts/" <> hash
}

fn read_part_hash(
  storage: Storage,
  at: String,
  index: Int,
) -> Result(String, Error) {
  use bytes <- result.try(
    read_record(storage, part_slot(at, index)) |> result.map_error(missing),
  )
  case bit_array.to_string(bytes) {
    Ok(hash) ->
      case asset.is_hash(hash) {
        True -> Ok(hash)
        False -> corrupt("invalid staged part hash")
      }
    Error(_) -> corrupt("invalid staged part hash")
  }
}

fn write_part(
  storage: Storage,
  at: String,
  hash: String,
  bytes: BitArray,
) -> Result(Nil, Error) {
  let key = part_payload(at, hash)
  let expected = bit_array.byte_size(bytes)
  case storage.stat(key) {
    Ok(port.Stat(size:, is_dir: False, ..)) if size == expected -> {
      use found <- result.try(
        storage.read_range(key, 0, size) |> result.map_error(Store),
      )
      case found == bytes {
        True -> Ok(Nil)
        False -> corrupt("invalid staged part checksum")
      }
    }
    Ok(_) -> corrupt("invalid staged part size")
    Error(port.NotFound) -> {
      use _ <- result.try(
        storage.mkdir_p(at <> "/parts") |> result.map_error(Store),
      )
      storage.write_atomic(key, bytes) |> result.map_error(Store)
    }
    Error(error) -> Error(Store(error))
  }
}

fn walk_parts(
  storage: Storage,
  at: String,
  size: Int,
  index: Int,
  state: state,
  write: fn(state, BitArray) -> Result(state, Error),
) -> Result(state, Error) {
  case size == 0 {
    True -> Ok(state)
    False -> {
      use hash <- result.try(read_part_hash(storage, at, index))
      let length = int.min(part_bytes, size)
      use bytes <- result.try(
        storage.read_range(part_payload(at, hash), 0, length)
        |> result.map_error(Store),
      )
      case bit_array.byte_size(bytes) == length && digest(bytes) == hash {
        False -> corrupt("staged part checksum mismatch")
        True -> {
          use state <- result.try(write(state, bytes))
          walk_parts(storage, at, size - length, index + 1, state, write)
        }
      }
    }
  }
}

fn assemble(storage: Storage, at: String, plan: Plan) -> Result(Seal, Error) {
  case plan.kind {
    Asset -> {
      use upload <- result.try(
        asset.begin_at(storage, at, plan.size) |> result.map_error(Media),
      )
      case
        walk_parts(storage, at, plan.size, 0, upload, fn(upload, bytes) {
          asset.feed(upload, bytes) |> result.map_error(Media)
        })
      {
        Ok(upload) ->
          asset.finish_as(upload, Some(plan.sha256), payload_path)
          |> result.map(fn(found) { Seal(Some(found.ext)) })
          |> result.map_error(fn(error) {
            case error {
              asset.HashMismatch -> HashMismatch
              _ -> Media(error)
            }
          })
        Error(Media(error)) -> Error(Media(error))
        Error(error) -> {
          asset.cancel(upload)
          Error(error)
        }
      }
    }
    Markdown | Zip -> {
      use handle <- result.try(
        storage.open_temp_write(at) |> result.map_error(Store),
      )
      assemble_original(storage, at, plan, handle)
    }
  }
}

fn assemble_original(
  storage: Storage,
  at: String,
  plan: Plan,
  handle: WriteHandle,
) -> Result(Seal, Error) {
  let hasher = crypto.new_hasher(crypto.Sha256)
  case
    walk_parts(storage, at, plan.size, 0, hasher, fn(hasher, bytes) {
      use _ <- result.try(handle.write(bytes) |> result.map_error(Store))
      Ok(crypto.hash_chunk(hasher, bytes))
    })
  {
    Ok(hasher) -> {
      case hex(crypto.digest(hasher)) == plan.sha256 {
        False -> {
          handle.abort()
          Error(HashMismatch)
        }
        True ->
          handle.commit(at <> "/original")
          |> result.map_error(Store)
          |> result.replace(Seal(None))
      }
    }
    Error(error) -> {
      handle.abort()
      Error(error)
    }
  }
}

fn encode_plan(plan: Plan) -> BitArray {
  let #(target_id, share_rev) = case plan.audience.target {
    None -> #(None, None)
    Some(#(id, rev)) -> #(Some(id), Some(rev))
  }
  json.object([
    #("kind", json.string(kind_name(plan.kind))),
    #("sha256", json.string(plan.sha256)),
    #("size", json.int(plan.size)),
    #("members_rev", json.int(plan.audience.members_rev)),
    #("target_id", json.nullable(target_id, json.string)),
    #("share_rev", json.nullable(share_rev, json.int)),
  ])
  |> json.to_string
  |> bit_array.from_string
}

fn check_expired(storage: Storage, at: String) -> Result(Nil, Error) {
  case read_record(storage, at <> "/seal") {
    Ok(bytes) if bytes == <<expired_seal:utf8>> -> Error(Expired)
    Ok(_) | Error(port.NotFound) -> Ok(Nil)
    Error(reason) -> Error(Store(reason))
  }
}

/// The janitor and seal share one conditional record. Retain the marker so
/// a late part or seal cannot resurrect an expired ID on any replica.
pub fn expire_unsealed(
  storage: Storage,
  at: String,
) -> Result(Bool, StorageError) {
  let key = at <> "/seal"
  let expired = <<expired_seal:utf8>>
  case read_record(storage, key) {
    Ok(bytes) -> Ok(bytes == expired)
    Error(port.NotFound) ->
      case storage.publish(key, port.Absent, expired) {
        Ok(_) -> Ok(True)
        Error(port.PreconditionFailed) | Error(port.OutcomeUnknown(_)) ->
          read_record(storage, key)
          |> result.map(fn(bytes) { bytes == expired })
        Error(reason) -> Error(reason)
      }
    Error(reason) -> Error(reason)
  }
}

fn read_plan(storage: Storage, at: String) -> Result(Plan, Error) {
  use bytes <- result.try(case read_record(storage, at <> "/plan") {
    Error(port.NotFound) -> {
      use _ <- result.try(check_expired(storage, at))
      Error(Missing)
    }
    outcome -> result.map_error(outcome, missing)
  })
  let decoder = {
    use name <- decode.field("kind", decode.string)
    use hash <- decode.field("sha256", decode.string)
    use size <- decode.field("size", decode.int)
    use members <- decode.field("members_rev", decode.int)
    use id <- decode.field("target_id", decode.optional(decode.string))
    use rev <- decode.field("share_rev", decode.optional(decode.int))
    decode.success(#(name, hash, size, members, id, rev))
  }
  case json.parse_bits(bytes, decoder) {
    Ok(#(name, hash, size, members, id, rev)) -> {
      let target = case id, rev {
        Some(id), Some(rev) -> Ok(Some(#(id, rev)))
        None, None -> Ok(None)
        _, _ -> corrupt("invalid stage audience")
      }
      use target <- result.try(target)
      use kind <- result.try(
        parse_kind(name)
        |> result.replace_error(Store(port.IoError("invalid stage kind"))),
      )
      let plan = Plan(kind, hash, size, Audience(members, target))
      use _ <- result.try(
        validate(plan, size)
        |> result.replace_error(Store(port.IoError("invalid stage plan"))),
      )
      Ok(plan)
    }
    Error(_) -> corrupt("invalid stage plan")
  }
}

pub fn store_once(
  storage: Storage,
  key: String,
  bytes: BitArray,
) -> Result(Nil, Error) {
  case read_record(storage, key) {
    Ok(found) if found == bytes -> Ok(Nil)
    Ok(_) -> Error(Conflict)
    Error(port.NotFound) -> {
      let parent = string.split(key, "/") |> list_drop_last |> string.join("/")
      use _ <- result.try(storage.mkdir_p(parent) |> result.map_error(Store))
      case storage.publish(key, port.Absent, bytes) {
        Ok(_) -> Ok(Nil)
        Error(port.PreconditionFailed) ->
          verdict(storage, key, bytes, port.PreconditionFailed)
        Error(port.OutcomeUnknown(_) as error) ->
          verdict(storage, key, bytes, error)
        Error(error) -> Error(Store(error))
      }
    }
    Error(error) -> Error(Store(error))
  }
}

fn list_drop_last(segments: List(String)) -> List(String) {
  case segments {
    [] | [_] -> []
    [segment, ..remaining] -> [segment, ..list_drop_last(remaining)]
  }
}

fn verdict(
  storage: Storage,
  key: String,
  bytes: BitArray,
  error: StorageError,
) -> Result(Nil, Error) {
  case read_record(storage, key) {
    Ok(found) if found == bytes -> Ok(Nil)
    Ok(_) -> Error(Conflict)
    Error(_) -> Error(Store(error))
  }
}

pub fn read_record(
  storage: Storage,
  key: String,
) -> Result(BitArray, StorageError) {
  storage.read_head(key) |> result.map(fn(record) { record.bytes })
}

fn missing(error: StorageError) -> Error {
  case error {
    port.NotFound -> Missing
    _ -> Store(error)
  }
}

fn corrupt(reason: String) -> Result(a, Error) {
  Error(Store(port.IoError(reason)))
}

pub fn digest(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes) |> hex
}

fn hex(bytes: BitArray) -> String {
  bit_array.base16_encode(bytes) |> string.lowercase
}

/// Derived manifest records and transformed Markdown stay with the source.
pub fn import_storage(
  scope: Scope,
  id: String,
  key: String,
) -> Result(Storage, Error) {
  use at <- result.try(upload_path(scope, id))
  case asset.is_hash(key) {
    True -> Ok(port.scoped(scope.storage, at <> "/imports/" <> key))
    False -> Error(Invalid)
  }
}

pub fn begin_import_asset(
  scope: Scope,
  id: String,
  max_bytes: Int,
) -> Result(asset.Upload, Error) {
  use at <- result.try(upload_path(scope, id))
  asset.begin_at(scope.storage, at, max_bytes) |> result.map_error(Media)
}

pub fn put_import_asset(upload: asset.Upload) -> Result(asset.Asset, Error) {
  asset.finish_as(upload, None, payload_path) |> result.map_error(Media)
}

/// Retain completed export bytes under the requesting actor. Scope creation
/// and each download still require the caller's current authorization.
pub fn export_storage(scope: Scope) -> Storage {
  port.scoped(scope.storage, scope.prefix <> "/exports")
}
