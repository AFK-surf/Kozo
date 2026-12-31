//// Bounded exact-length reads for hashing existing stored files.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/result
import gleam/string
import kozo/storage/port.{type Storage, type StorageError}

/// Match the media part size for one bounded storage read. R2 can return
/// this in multiple 64 KiB transport frames.
pub const chunk_bytes = 1_048_576

pub fn digest(
  storage: Storage,
  at: String,
  expected_size: Int,
) -> Result(String, StorageError) {
  stream(storage, at, expected_size, fn(_) { Ok(Nil) })
}

/// Feed only a temporary writer. Verify the returned digest before
/// publishing the result.
pub fn stream(
  storage: Storage,
  at: String,
  expected_size: Int,
  feed: fn(BitArray) -> Result(Nil, StorageError),
) -> Result(String, StorageError) {
  use initial <- result.try(storage.stat(at))
  case initial.is_dir || expected_size < 0 || initial.size != expected_size {
    True -> Error(port.IoError("unexpected file size: " <> at))
    False ->
      read_from(storage, at, initial, 0, crypto.new_hasher(crypto.Sha256), feed)
  }
}

fn read_from(
  storage: Storage,
  at: String,
  initial: port.Stat,
  offset: Int,
  hasher: crypto.Hasher,
  feed: fn(BitArray) -> Result(Nil, StorageError),
) -> Result(String, StorageError) {
  case offset == initial.size {
    True -> {
      use final <- result.try(storage.stat(at))
      case initial == final {
        True ->
          Ok(
            crypto.digest(hasher) |> bit_array.base16_encode |> string.lowercase,
          )
        False -> Error(port.IoError("file changed during read: " <> at))
      }
    }
    False -> {
      let length = int.min(chunk_bytes, initial.size - offset)
      use chunk <- result.try(storage.read_range(at, offset, length))
      case bit_array.byte_size(chunk) == length {
        False -> Error(port.IoError("short read: " <> at))
        True -> {
          use _ <- result.try(feed(chunk))
          read_from(
            storage,
            at,
            initial,
            offset + length,
            crypto.hash_chunk(hasher, chunk),
            feed,
          )
        }
      }
    }
  }
}
