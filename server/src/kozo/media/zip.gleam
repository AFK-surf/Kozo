//// ZIP archives in memory.  Writing uses OTP's `zip`.  Reading is our own,
//// because an import is untrusted: it reads the directory first, refuses a
//// path that leaves the archive, and inflates each member only up to a limit.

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
  /// Not a ZIP, or one this reader does not take (ZIP64, encrypted, split).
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

pub const default_limits =
  Limits(max_entries: 5000, max_total_bytes: 536_870_912)

@external(erlang, "kozo_media_ffi", "zip_entries")
fn zip_entries(
  archive: BitArray,
  max_entries: Int,
) -> Result(List(Entry), String)

type ReadError {
  TooLargeEntry
  DamagedEntry
  Unsupported
}

@external(erlang, "kozo_media_ffi", "zip_read")
fn zip_read(
  archive: BitArray,
  entry: Entry,
  max_bytes: Int,
) -> Result(BitArray, ReadError)

@external(erlang, "kozo_media_ffi", "zip_create")
fn zip_create(files: List(#(String, BitArray))) -> Result(BitArray, String)

/// An archive of `files` (`#(path, bytes)`).
pub fn create(files: List(#(String, BitArray))) -> Result(BitArray, String) {
  zip_create(files)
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

/// An archive every file of which has been read once and found whole,
/// without holding every file's bytes at once.
pub opaque type Checked {
  Checked(files: List(File))
}

/// A file of a `Checked` archive, read again when its bytes are asked for.
pub opaque type File {
  File(name: String, archive: BitArray, entry: Entry, size: Int)
}

/// Check an archive, keeping only where each file is: directories are left
/// out, and one unsafe name refuses the whole archive (nothing of it is
/// trusted then).
pub fn open(archive: BitArray, limits: Limits) -> Result(Checked, ZipError) {
  use entries <- result.try(
    zip_entries(archive, limits.max_entries)
    |> result.map_error(fn(reason) {
      case reason {
        "too many entries" -> TooLarge
        _ -> NotZip(reason)
      }
    }),
  )
  use _ <- result.try(case list.find(entries, fn(e) { !is_safe(e.name) }) {
    Ok(bad) -> Error(UnsafePath(bad.name))
    Error(_) -> Ok(Nil)
  })
  let files = list.filter(entries, fn(e) { !string.ends_with(e.name, "/") })
  // The claimed sizes first, so an honest oversized archive costs nothing.
  let claimed = list.fold(files, 0, fn(sum, e) { sum + e.size })
  case claimed > limits.max_total_bytes {
    True -> Error(TooLarge)
    False ->
      list.try_fold(files, #([], limits.max_total_bytes), fn(acc, entry) {
        let #(done, budget) = acc
        case zip_read(archive, entry, budget) {
          Ok(bytes) -> {
            let size = byte_size(bytes)
            Ok(#(
              [File(entry.name, archive, entry, size), ..done],
              budget - size,
            ))
          }
          Error(TooLargeEntry) -> Error(TooLarge)
          Error(DamagedEntry) | Error(Unsupported) -> Error(Damaged(entry.name))
        }
      })
      |> result.map(fn(acc) { Checked(list.reverse(acc.0)) })
  }
}

pub fn files(checked: Checked) -> List(File) {
  checked.files
}

pub fn name(file: File) -> String {
  file.name
}

/// The file's bytes, inflated again (a stored file is a slice of the
/// archive).  `open` read these very bytes already and found them whole.
///
/// CPU for memory, on purpose: a deflated file is inflated twice (by `open`
/// and here), and once more each further time it is asked for (an image a
/// document links N times is inflated N times), so that no more than one
/// file's bytes are held at once.
pub fn contents(file: File) -> BitArray {
  let assert Ok(bytes) = zip_read(file.archive, file.entry, file.size)
  bytes
}

@external(erlang, "erlang", "byte_size")
fn byte_size(bytes: BitArray) -> Int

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
