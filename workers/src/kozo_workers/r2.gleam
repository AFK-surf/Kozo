//// The instance storage on Workers: an R2 bucket through the host driver
//// `kozo:r2/1` (`kozo_r2_ffi`, workers/host/r2-driver.ts).  It behaves as the
//// S3 storage (`kozo/storage/s3`, DESIGN.md D9a) does on a bucket: files are
//// objects under the prefix, directories only key prefixes, `write_atomic` one
//// `put`, `delete` of a non-empty directory an error, and `open_temp_write` a
//// streamed upload that the host turns into one `put` or a multipart upload,
//// visible only at `commit`.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import kozo/storage/path
import kozo/storage/port.{
  type Entry, type Stat, type StorageError, Entry, Stat, WriteHandle,
}

pub type Config {
  Config(
    /// Key prefix without leading or trailing `/`; `""` for the bucket root.
    prefix: String,
  )
}

/// What the driver answers.
pub type R2Error {
  NotFound
  Io(String)
  PreconditionFailed
}

type Handle

@external(erlang, "kozo_r2_ffi", "head")
fn r2_head(key: String) -> Result(#(Int, Int), R2Error)

@external(erlang, "kozo_r2_ffi", "get")
fn r2_get(key: String, offset: Int, length: Int) -> Result(BitArray, R2Error)

@external(erlang, "kozo_r2_ffi", "get_versioned")
fn r2_get_versioned(key: String) -> Result(#(BitArray, String), R2Error)

@external(erlang, "kozo_r2_ffi", "put_conditional")
fn r2_put_conditional(
  key: String,
  header: String,
  version: String,
  bytes: BitArray,
) -> Result(Nil, R2Error)

@external(erlang, "kozo_r2_ffi", "list")
fn r2_list(
  prefix: String,
  delimited: Bool,
  cursor: String,
  limit: Int,
) -> Result(#(List(#(String, Int, Int)), List(String), String), R2Error)

@external(erlang, "kozo_r2_ffi", "put")
fn r2_put(key: String, data: BitArray) -> Result(Nil, R2Error)

@external(erlang, "kozo_r2_ffi", "delete")
fn r2_delete(key: String) -> Result(Nil, R2Error)

@external(erlang, "kozo_r2_ffi", "upload_open")
fn upload_open(tmp: String) -> Result(Handle, R2Error)

@external(erlang, "kozo_r2_ffi", "upload_write")
fn upload_write(handle: Handle, data: BitArray) -> Result(Nil, R2Error)

@external(erlang, "kozo_r2_ffi", "upload_commit")
fn upload_commit(handle: Handle, key: String) -> Result(Nil, R2Error)

@external(erlang, "kozo_r2_ffi", "upload_abort")
fn upload_abort(handle: Handle) -> Nil

fn storage_error(e: R2Error) -> StorageError {
  case e {
    NotFound -> port.NotFound
    Io(message) -> port.IoError(message)
    PreconditionFailed -> port.PreconditionFailed
  }
}

pub fn storage(cfg: Config) -> port.Storage {
  port.Storage(
    list: fn(p) {
      use p <- result.try(path.check(p))
      list(cfg, p)
    },
    stat: fn(p) {
      use p <- result.try(path.check(p))
      stat(cfg, p)
    },
    read_range: fn(p, offset, length) {
      use p <- result.try(path.check_child(p))
      case offset < 0 || length < 0 {
        True -> Error(port.InvalidPath("negative offset or length"))
        False -> read_range(cfg, p, offset, length)
      }
    },
    read_all: fn(p) {
      use p <- result.try(path.check_child(p))
      r2_get(key(cfg, p), 0, -1) |> result.map_error(storage_error)
    },
    publication: port.AppendOnly,
    read_head: fn(p) {
      use p <- result.try(writable(p))
      use #(bytes, etag) <- result.map(
        r2_get_versioned(key(cfg, p)) |> result.map_error(storage_error),
      )
      port.Versioned(bytes, port.version(etag))
    },
    publish: fn(p, expected, data) {
      use p <- result.try(writable(p))
      let #(header, version) = case expected {
        port.Absent -> #("if-none-match", "*")
        port.Matching(version) -> #("if-match", port.version_token(version))
      }
      case r2_put_conditional(key(cfg, p), header, version, data) {
        Ok(_) -> Ok(Nil)
        Error(PreconditionFailed) -> Error(port.PreconditionFailed)
        Error(Io(reason)) -> Error(port.OutcomeUnknown(reason))
        Error(NotFound) ->
          Error(port.OutcomeUnknown("R2 key missing during PUT"))
      }
    },
    write_atomic: fn(p, data) {
      use p <- result.try(writable(p))
      r2_put(key(cfg, p), data) |> result.map_error(storage_error)
    },
    delete: fn(p) {
      use p <- result.try(path.check_child(p))
      delete(cfg, p)
    },
    mkdir_p: fn(p) { path.check(p) |> result.replace(Nil) },
    test_connection: fn() {
      use _ <- result.map(
        r2_list(dir_prefix(cfg, ""), False, "", 1)
        |> result.map_error(storage_error),
      )
      case cfg.prefix {
        "" -> "r2"
        prefix -> "r2/" <> prefix
      }
    },
    open_temp_write: fn(dir) {
      use _ <- result.try(path.check(dir))
      use handle <- result.map(
        upload_open(key(cfg, ".kozo/.uploads"))
        |> result.map_error(storage_error),
      )
      WriteHandle(
        write: fn(data) {
          upload_write(handle, data) |> result.map_error(storage_error)
        },
        commit: fn(target) {
          case writable(target) {
            Ok(target) ->
              upload_commit(handle, key(cfg, target))
              |> result.map_error(storage_error)
            Error(e) -> {
              upload_abort(handle)
              Error(e)
            }
          }
        },
        abort: fn() { upload_abort(handle) },
      )
    },
  )
}

/// A path that may be written: below the root, not a reserved name.
fn writable(p: String) -> Result(String, StorageError) {
  use p <- result.try(path.check_child(p))
  case is_internal(base_name(p)) {
    True -> Error(port.InvalidPath("reserved file name: " <> p))
    False -> Ok(p)
  }
}

/// Names the other storages keep for in-flight writes: refused here too,
/// and hidden from `list`, so every storage behaves the same.
fn is_internal(name: String) -> Bool {
  string.starts_with(name, ".kozo-")
}

fn base_name(p: String) -> String {
  case string.split(p, "/") |> list.last {
    Ok(name) -> name
    Error(_) -> p
  }
}

fn key(cfg: Config, p: String) -> String {
  case cfg.prefix, p {
    "", _ -> p
    prefix, "" -> prefix
    prefix, _ -> prefix <> "/" <> p
  }
}

fn dir_prefix(cfg: Config, p: String) -> String {
  case key(cfg, p) {
    "" -> ""
    k -> k <> "/"
  }
}

fn rel(cfg: Config, k: String) -> String {
  case cfg.prefix {
    "" -> k
    prefix -> string.drop_start(k, string.length(prefix) + 1)
  }
}

fn list(cfg: Config, p: String) -> Result(List(Entry), StorageError) {
  let prefix = dir_prefix(cfg, p)
  use #(objects, prefixes) <- result.try(list_all(prefix, "", [], []))
  let files =
    objects
    |> list.filter(fn(o) { o.0 != prefix && !string.ends_with(o.0, "/") })
    |> list.map(fn(o) { Entry(rel(cfg, o.0), False, o.1, o.2) })
  let dirs =
    list.map(prefixes, fn(d) {
      Entry(rel(cfg, string.drop_end(d, 1)), True, 0, 0)
    })
  let entries =
    list.append(files, dirs)
    |> list.filter(fn(e) { !is_internal(base_name(e.path)) })
    |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
  case p, objects, prefixes {
    "", _, _ -> Ok(entries)
    _, [], [] -> Error(port.NotFound)
    _, _, _ -> Ok(entries)
  }
}

fn list_all(
  prefix: String,
  cursor: String,
  objects: List(List(#(String, Int, Int))),
  prefixes: List(List(String)),
) -> Result(#(List(#(String, Int, Int)), List(String)), StorageError) {
  use #(page_objects, page_prefixes, next) <- result.try(
    r2_list(prefix, True, cursor, 1000) |> result.map_error(storage_error),
  )
  let objects = [page_objects, ..objects]
  let prefixes = [page_prefixes, ..prefixes]
  case next {
    "" ->
      Ok(#(
        objects |> list.reverse |> list.flatten,
        prefixes |> list.reverse |> list.flatten,
      ))
    _ -> list_all(prefix, next, objects, prefixes)
  }
}

fn has_children(cfg: Config, p: String) -> Result(Bool, StorageError) {
  use #(objects, prefixes, _) <- result.map(
    r2_list(dir_prefix(cfg, p), False, "", 1) |> result.map_error(storage_error),
  )
  objects != [] || prefixes != []
}

fn stat(cfg: Config, p: String) -> Result(Stat, StorageError) {
  case p {
    "" -> Ok(Stat(size: 0, mtime_ms: 0, is_dir: True))
    _ ->
      case r2_head(key(cfg, p)) {
        Ok(#(size, mtime_ms)) -> Ok(Stat(size:, mtime_ms:, is_dir: False))
        Error(NotFound) ->
          case has_children(cfg, p) {
            Ok(True) -> Ok(Stat(size: 0, mtime_ms: 0, is_dir: True))
            Ok(False) -> Error(port.NotFound)
            Error(e) -> Error(e)
          }
        Error(e) -> Error(storage_error(e))
      }
  }
}

fn read_range(
  cfg: Config,
  p: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, StorageError) {
  case length {
    0 -> stat(cfg, p) |> result.replace(<<>>)
    _ -> {
      let k = key(cfg, p)
      case r2_get(k, offset, length) {
        Ok(bytes) -> shorten(bytes, length)
        Error(e) -> {
          // Some R2 endpoints reject ranges crossing EOF. Recheck only
          // on failure so ordinary frame reads avoid another round trip.
          case r2_head(k) {
            Ok(#(size, _)) if offset >= size -> Ok(<<>>)
            Ok(#(size, _)) if offset + length > size -> {
              let length = int.min(length, size - offset)
              r2_get(k, offset, length)
              |> result.map_error(storage_error)
              |> result.try(shorten(_, length))
            }
            _ -> Error(storage_error(e))
          }
        }
      }
    }
  }
}

fn shorten(bytes: BitArray, length: Int) -> Result(BitArray, StorageError) {
  case bit_array.byte_size(bytes) > length {
    True ->
      bit_array.slice(bytes, 0, length)
      |> result.replace_error(port.IoError("invalid R2 range length"))
    False -> Ok(bytes)
  }
}

fn delete(cfg: Config, p: String) -> Result(Nil, StorageError) {
  let k = key(cfg, p)
  case r2_head(k) {
    Ok(_) -> r2_delete(k) |> result.map_error(storage_error)
    Error(NotFound) ->
      case has_children(cfg, p) {
        Ok(True) -> Error(port.IoError("directory not empty: " <> p))
        Ok(False) -> Error(port.NotFound)
        Error(e) -> Error(e)
      }
    Error(e) -> Error(storage_error(e))
  }
}

/// `KOZO_STORAGE=r2://[prefix]` (the bucket is the Worker's `KOZO_BUCKET`
/// binding).
pub fn parse(url: String) -> Result(Config, String) {
  case string.trim(url) {
    "r2://" <> rest -> {
      let prefix = trim_slashes(rest)
      case path.check(prefix) {
        Ok(prefix) -> Ok(Config(prefix:))
        Error(_) -> Error("KOZO_STORAGE: bad r2:// key prefix " <> rest)
      }
    }
    other ->
      Error("KOZO_STORAGE must be r2://[prefix] on Workers, not " <> other)
  }
}

fn trim_slashes(p: String) -> String {
  case string.starts_with(p, "/"), string.ends_with(p, "/") {
    True, _ -> trim_slashes(string.drop_start(p, 1))
    _, True -> trim_slashes(string.drop_end(p, 1))
    False, False -> p
  }
}
