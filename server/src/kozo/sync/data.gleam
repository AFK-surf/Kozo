//// Immutable, content-addressed records in one workspace namespace.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/list
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage}

pub fn hash(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes)
  |> bit_array.base16_encode
  |> string.lowercase
}

pub fn is_hash(value: String) -> Bool {
  string.code_unit_size(value) == 64
  && list.all(string.to_graphemes(value), string.contains("0123456789abcdef", _))
}

pub fn bytes(record: Json) -> BitArray {
  json.to_string(record) |> bit_array.from_string
}

pub fn corrupt(message: String) -> Problem {
  problem.Unavailable("sync storage: " <> message)
}

pub fn decode(bytes: BitArray, decoder: Decoder(a)) -> Result(a, Problem) {
  use text <- result.try(
    bit_array.to_string(bytes) |> result.replace_error(corrupt("invalid UTF-8")),
  )
  json.parse(text, decoder) |> result.replace_error(corrupt("invalid record"))
}

pub fn io(value: Result(a, port.StorageError)) -> Result(a, Problem) {
  case value {
    Error(port.NotFound) -> Error(corrupt("missing dependency"))
    Error(error) -> Error(problem.storage_problem(error))
    Ok(value) -> Ok(value)
  }
}

pub fn key(domain: String, digest: String) -> String {
  domain <> "/" <> string.slice(digest, 0, 2) <> "/" <> digest
}

pub fn put(
  storage: Storage,
  domain: String,
  value: BitArray,
) -> Result(String, Problem) {
  let digest = hash(value)
  let parent = domain <> "/" <> string.slice(digest, 0, 2)
  let path = key(domain, digest)
  case storage.publication {
    port.AppendOnly -> put_append(storage, parent, path, value, digest)
    _ -> write(storage, parent, path, value, digest)
  }
}

fn write(
  storage: Storage,
  parent: String,
  path: String,
  value: BitArray,
  digest: String,
) -> Result(String, Problem) {
  use _ <- result.try(io(storage.mkdir_p(parent)))
  use _ <- result.map(io(storage.write_atomic(path, value)))
  digest
}

fn put_append(
  storage: Storage,
  parent: String,
  path: String,
  value: BitArray,
  digest: String,
) -> Result(String, Problem) {
  case storage.read_all(path) {
    Ok(old) -> reuse(old, value, digest)
    Error(port.NotFound) -> {
      use _ <- result.try(io(storage.mkdir_p(parent)))
      case storage.write_atomic(path, value) {
        Ok(_) -> Ok(digest)
        Error(error) ->
          case storage.read_all(path) {
            Ok(old) -> reuse(old, value, digest)
            Error(_) -> Error(problem.storage_problem(error))
          }
      }
    }
    Error(error) -> Error(problem.storage_problem(error))
  }
}

fn reuse(
  old: BitArray,
  value: BitArray,
  digest: String,
) -> Result(String, Problem) {
  case old == value {
    True -> Ok(digest)
    False -> Error(corrupt("immutable record differs from its digest"))
  }
}

pub fn get(
  storage: Storage,
  domain: String,
  digest: String,
) -> Result(BitArray, Problem) {
  case is_hash(digest) {
    False -> Error(corrupt("bad reference"))
    True -> {
      use value <- result.try(io(storage.read_all(key(domain, digest))))
      case hash(value) == digest {
        True -> Ok(value)
        False -> Error(corrupt("record digest mismatch"))
      }
    }
  }
}
