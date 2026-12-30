//// Verified Markdown stored directly in the index or in immutable chunks.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage}
import kozo/sync/data
import kozo/sync/tree

pub const chunk_bytes = 49_152

pub const inline_bytes = 4096

const inline_prefix = "inline:"

pub fn inline(
  index: String,
  digest: String,
) -> Result(option.Option(BitArray), Problem) {
  case string.starts_with(index, inline_prefix) {
    False -> Ok(option.None)
    True -> {
      let encoded = string.drop_start(index, string.length(inline_prefix))
      use bytes <- result.try(
        bit_array.base64_decode(encoded)
        |> result.replace_error(data.corrupt("invalid inline Markdown")),
      )
      case
        bit_array.byte_size(bytes) <= inline_bytes && data.hash(bytes) == digest
      {
        True -> Ok(option.Some(bytes))
        False -> Error(data.corrupt("inline Markdown digest differs"))
      }
    }
  }
}

pub fn sequence(number: Int) -> String {
  int.to_string(number) |> string.pad_start(20, "0")
}

pub fn put(
  storage: Storage,
  size: Int,
  digest: String,
  read: fn(Int, Int) -> Result(BitArray, Problem),
) -> Result(String, Problem) {
  case size <= inline_bytes {
    True -> {
      use bytes <- result.try(case size {
        0 -> Ok(<<>>)
        _ -> read(0, size)
      })
      case bit_array.byte_size(bytes) == size && data.hash(bytes) == digest {
        True -> Ok(inline_prefix <> bit_array.base64_encode(bytes, True))
        False -> Error(problem.Conflict("staged body size or digest differs"))
      }
    }
    False -> put_chunks(storage, size, digest, read)
  }
}

fn put_chunks(
  storage: Storage,
  size: Int,
  digest: String,
  read: fn(Int, Int) -> Result(BitArray, Problem),
) -> Result(String, Problem) {
  let hasher = crypto.new_hasher(crypto.Sha256)
  use #(hasher, edits) <- result.try(
    write_chunks(storage, size, read, 0, hasher, []),
  )
  let actual =
    crypto.digest(hasher) |> bit_array.base16_encode |> string.lowercase
  case actual == digest {
    True -> tree.update(storage, tree.empty, edits)
    False -> Error(problem.Conflict("staged body digest differs"))
  }
}

fn write_chunks(
  storage: Storage,
  size: Int,
  read: fn(Int, Int) -> Result(BitArray, Problem),
  offset: Int,
  hasher: crypto.Hasher,
  edits: List(tree.Edit),
) -> Result(#(crypto.Hasher, List(tree.Edit)), Problem) {
  case offset >= size {
    True -> Ok(#(hasher, edits))
    False -> {
      let count = int.min(chunk_bytes, size - offset)
      use bytes <- result.try(read(offset, count))
      use _ <- result.try(case bit_array.byte_size(bytes) == count {
        True -> Ok(Nil)
        False -> Error(data.corrupt("truncated staged body"))
      })
      use reference <- result.try(data.put(storage, "body", bytes))
      let key = "chunk/" <> sequence(offset / chunk_bytes)
      write_chunks(
        storage,
        size,
        read,
        offset + count,
        crypto.hash_chunk(hasher, bytes),
        [tree.Edit(key, option.Some(reference)), ..edits],
      )
    }
  }
}

pub fn range(
  storage: Storage,
  root: String,
  digest: String,
  size: Int,
  offset: Int,
  length: Int,
) -> Result(BitArray, Problem) {
  case offset >= 0 && length >= 0 && offset <= size && length <= size - offset {
    True -> {
      use bytes <- result.try(inline(root, digest))
      case bytes {
        option.Some(bytes) -> {
          case bit_array.byte_size(bytes) == size {
            True ->
              bit_array.slice(bytes, offset, length)
              |> result.replace_error(data.corrupt(
                "invalid inline Markdown range",
              ))
            False -> Error(data.corrupt("inline Markdown size differs"))
          }
        }
        option.None -> {
          use bytes <- result.try(
            read_chunks(storage, root, offset, length, []),
          )
          case length != size || data.hash(bytes) == digest {
            True -> Ok(bytes)
            False -> Error(data.corrupt("stored Markdown digest differs"))
          }
        }
      }
    }
    False -> Error(problem.Invalid("body range outside document"))
  }
}

fn read_chunks(
  storage: Storage,
  root: String,
  offset: Int,
  remaining: Int,
  acc: List(BitArray),
) -> Result(BitArray, Problem) {
  case remaining {
    0 -> Ok(bit_array.concat(list.reverse(acc)))
    _ -> {
      let key = "chunk/" <> sequence(offset / chunk_bytes)
      use reference <- result.try(tree.get(storage, root, key))
      use reference <- result.try(option.to_result(
        reference,
        data.corrupt("missing body chunk"),
      ))
      use bytes <- result.try(data.get(storage, "body", reference))
      let skip = offset % chunk_bytes
      let count = int.min(chunk_bytes - skip, remaining)
      use piece <- result.try(
        bit_array.slice(bytes, skip, count)
        |> result.replace_error(data.corrupt("invalid body chunk size")),
      )
      read_chunks(storage, root, offset + count, remaining - count, [
        piece,
        ..acc
      ])
    }
  }
}
