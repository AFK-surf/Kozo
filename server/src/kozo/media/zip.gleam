//// Bounded ZIP directory and member reads from a verified storage source.

import gleam/list
import gleam/result
import gleam/string
import kozo/media/stage.{type Source}
import kozo/storage/port.{type StorageError}

pub type Entry {
  Entry(
    /// As stored: `/`-separated, a directory ends in `/`.
    name: String,
    method: Int,
    crc: Int,
    compressed_size: Int,
    /// What the directory claims; the real size is known after reading.
    size: Int,
    offset: Int,
  )
}

pub type ZipError {
  /// Not a ZIP, or an unsupported archive format such as encrypted or split.
  NotZip(reason: String)
  /// An entry would be written outside the archive root.
  UnsafePath(name: String)
  /// More than the allowed number of entries or of uncompressed bytes.
  TooLarge
  Damaged(name: String)
}

pub type Limits {
  Limits(max_entries: Int, max_total_bytes: Int)
}

/// Whether a member name stays inside the directory it is unpacked into: no
/// absolute path, no drive, no `..`, no backslash, no NUL.
pub fn is_safe(name: String) -> Bool {
  let segments = string.split(name, "/")
  !string.starts_with(name, "/")
  && !string.contains(name, "\\")
  && !string.contains(name, "\u{0}")
  && string.slice(name, 1, 1) != ":"
  && !list.contains(segments, "..")
  && name != ""
}

pub opaque type Directory {
  Directory(source: Source, central_offset: Int, central_end: Int, count: Int)
}

pub type RangeError(sink_error) {
  Broken(ZipError)
  ReadStorage(StorageError)
  Sink(sink_error)
}

type DirectoryError {
  InvalidZip(String)
  ReadStorageError(StorageError)
}

@external(erlang, "kozo_media_ffi", "zip_range_directory")
fn range_directory(
  size: Int,
  read: fn(Int, Int) -> Result(BitArray, StorageError),
  max_entries: Int,
) -> Result(#(Int, Int, Int), DirectoryError)

@external(erlang, "kozo_media_ffi", "zip_range_fold")
fn range_fold(
  read: fn(Int, Int) -> Result(BitArray, StorageError),
  central_offset: Int,
  entry: Entry,
  max_bytes: Int,
  initial: state,
  sink: fn(state, BitArray) -> Result(state, error),
) -> Result(state, RangeError(error))

@external(erlang, "kozo_media_ffi", "zip_fold_directory")
fn read_directory(
  read: fn(Int, Int) -> Result(BitArray, StorageError),
  start: Int,
  end: Int,
  count: Int,
  initial: state,
  sink: fn(state, Int, Entry) -> Result(state, e),
) -> Result(state, RangeError(e))

/// Validate the paths and advertised unpacked size with a bounded directory
/// window. Only the storage locator, offsets and count survive the pass.
pub fn open_source(
  source: Source,
  limits: Limits,
) -> Result(Directory, RangeError(a)) {
  use #(start, end, count) <- result.try(
    range_directory(source.size, source.read, limits.max_entries)
    |> result.map_error(fn(error) {
      case error {
        InvalidZip("too many entries") -> Broken(TooLarge)
        InvalidZip(reason) -> Broken(NotZip(reason))
        ReadStorageError(error) -> ReadStorage(error)
      }
    }),
  )
  let directory = Directory(source, start, end, count)
  let checked =
    fold_entries(directory, 0, fn(total, _, entry) {
      case is_safe(entry.name), total + entry.size > limits.max_total_bytes {
        False, _ -> Error(UnsafePath(entry.name))
        True, True -> Error(TooLarge)
        True, False -> Ok(total + entry.size)
      }
    })
  case checked {
    Ok(_) -> Ok(directory)
    Error(Sink(error)) | Error(Broken(error)) -> Error(Broken(error))
    Error(ReadStorage(error)) -> Error(ReadStorage(error))
  }
}

/// Each entry's central offset is unique even if a malformed archive points
/// multiple directory records at the same local header.
pub fn fold_entries(
  directory: Directory,
  initial: state,
  visit: fn(state, Int, Entry) -> Result(state, e),
) -> Result(state, RangeError(e)) {
  read_directory(
    directory.source.read,
    directory.central_offset,
    directory.central_end,
    directory.count,
    initial,
    visit,
  )
}

/// Deliver a single member in bounded pieces and verify its declared
/// length and CRC. The sink must keep work private until this returns Ok.
pub fn fold_entry(
  directory: Directory,
  entry: Entry,
  max_bytes: Int,
  initial: state,
  sink: fn(state, BitArray) -> Result(state, e),
) -> Result(state, RangeError(e)) {
  range_fold(
    directory.source.read,
    directory.central_offset,
    entry,
    max_bytes,
    initial,
    sink,
  )
}
