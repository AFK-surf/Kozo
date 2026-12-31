//// Read and copy an offline storage tree with bounded data reads.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/doc/path
import kozo/storage/port.{type Entry, type Storage, type StorageError}
import kozo/storage/verified_read

pub type Manifest {
  Manifest(sha256: String, files: Int, directories: Int, bytes: Int)
}

pub fn error(at: String, failure: StorageError) -> String {
  at <> ": " <> string.inspect(failure)
}

pub fn list_at(store: Storage, at: String) -> Result(List(Entry), String) {
  case store.list(at) {
    Ok(entries) ->
      Ok(list.sort(entries, fn(a, b) { string.compare(a.path, b.path) }))
    Error(port.NotFound) if at == "" -> Ok([])
    Error(reason) -> Error(error(at, reason))
  }
}

fn hex(hash: BitArray) -> String {
  hash |> bit_array.base16_encode |> string.lowercase
}

pub fn digest(store: Storage, at: String, size: Int) -> Result(String, String) {
  verified_read.digest(store, at, size) |> result.map_error(error(at, _))
}

pub fn copy_file(
  source: Storage,
  from: String,
  target: Storage,
  to: String,
  size: Int,
  expected: String,
) -> Result(Nil, String) {
  copy_checked(source, from, target, to, size, expected, None)
}

fn copy_checked(
  source: Storage,
  from: String,
  target: Storage,
  to: String,
  size: Int,
  expected: String,
  contents: Option(BitArray),
) -> Result(Nil, String) {
  // An incomplete operation can resume from a verified file. Any other
  // occupant is foreign to the copy and must never be overwritten.
  case target.stat(to), contents {
    Ok(port.Stat(size: found, is_dir: False, ..)), _ if found == size -> {
      use actual <- result.try(digest(target, to, size))
      check_digest(to, actual, expected)
    }
    Ok(_), _ -> Error("destination already occupied: " <> to)
    Error(port.NotFound), Some(bytes) ->
      target.write_atomic(to, bytes) |> result.map_error(error(to, _))
    Error(port.NotFound), None -> {
      use writer <- result.try(
        target.open_temp_write(path.split(to).0)
        |> result.map_error(error(to, _)),
      )
      let written =
        verified_read.stream(source, from, size, writer.write)
        |> result.map_error(error(from <> " -> " <> to, _))
      case written |> result.try(check_digest(from, _, expected)) {
        Error(reason) -> {
          writer.abort()
          Error(reason)
        }
        Ok(_) -> writer.commit(to) |> result.map_error(error(to, _))
      }
    }
    Error(reason), _ -> Error(error(to, reason))
  }
}

fn check_digest(
  path: String,
  found: String,
  expected: String,
) -> Result(Nil, String) {
  case found == expected {
    True -> Ok(Nil)
    False -> Error("SHA-256 mismatch: " <> path)
  }
}

pub fn snapshot(
  source: Storage,
  skip: fn(String) -> Bool,
) -> Result(Manifest, String) {
  inventory(source, None, skip)
}

pub fn copy(
  source: Storage,
  target: Storage,
  skip: fn(String) -> Bool,
) -> Result(Manifest, String) {
  inventory(source, Some(target), skip)
}

fn inventory(
  source: Storage,
  target: Option(Storage),
  skip: fn(String) -> Bool,
) -> Result(Manifest, String) {
  use #(hasher, files, dirs, bytes) <- result.map(
    walk(source, target, "", skip, #(crypto.new_hasher(crypto.Sha256), 0, 0, 0)),
  )
  Manifest(hex(crypto.digest(hasher)), files, dirs, bytes)
}

fn walk(
  source: Storage,
  target: Option(Storage),
  parent: String,
  skip: fn(String) -> Bool,
  current: #(crypto.Hasher, Int, Int, Int),
) -> Result(#(crypto.Hasher, Int, Int, Int), String) {
  use entries <- result.try(list_at(source, parent))
  list.try_fold(entries, current, fn(current, entry) {
    let at = path.child(parent, entry.path)
    case skip(at) {
      True -> Ok(current)
      False -> visit(source, target, entry, at, skip, current)
    }
  })
}

fn visit(
  source: Storage,
  target: Option(Storage),
  entry: Entry,
  at: String,
  skip: fn(String) -> Bool,
  current: #(crypto.Hasher, Int, Int, Int),
) -> Result(#(crypto.Hasher, Int, Int, Int), String) {
  let #(hasher, files, dirs, bytes) = current
  let key = json.string(at) |> json.to_string
  case entry.is_dir {
    True -> {
      use _ <- result.try(case target {
        None -> Ok(Nil)
        Some(dest) -> dest.mkdir_p(at) |> result.map_error(error(at, _))
      })
      let hasher =
        crypto.hash_chunk(hasher, <<"dir ":utf8, key:utf8, "\n":utf8>>)
      walk(source, target, at, skip, #(hasher, files, dirs + 1, bytes))
    }
    False -> {
      use hash <- result.try(inventory_file(source, target, at, entry.size))
      let size = int.to_string(entry.size)
      let hasher =
        crypto.hash_chunk(hasher, <<
          "file ":utf8,
          key:utf8,
          " ":utf8,
          size:utf8,
          " ":utf8,
          hash:utf8,
          "\n":utf8,
        >>)
      Ok(#(hasher, files + 1, dirs, bytes + entry.size))
    }
  }
}

fn inventory_file(
  source: Storage,
  target: Option(Storage),
  at: String,
  size: Int,
) -> Result(String, String) {
  use #(hash, contents) <- result.try(
    case size >= 0 && size < verified_read.chunk_bytes {
      True -> {
        // The extra byte detects growth after listing, even for empty files.
        use bytes <- result.try(
          source.read_range(at, 0, size + 1) |> result.map_error(error(at, _)),
        )
        case bit_array.byte_size(bytes) == size {
          True -> Ok(#(hex(crypto.hash(crypto.Sha256, bytes)), Some(bytes)))
          False ->
            Error(error(at, port.IoError("unexpected file size: " <> at)))
        }
      }
      False ->
        digest(source, at, size) |> result.map(fn(hash) { #(hash, None) })
    },
  )
  use _ <- result.map(case target {
    None -> Ok(Nil)
    Some(dest) -> copy_checked(source, at, dest, at, size, hash, contents)
  })
  hash
}
