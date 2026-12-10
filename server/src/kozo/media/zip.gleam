//// ZIP archives in memory.  Writing uses OTP's `zip`.  Reading is our own,
//// because an import is untrusted: it reads the directory first, refuses a
//// path that leaves the archive, and inflates each member only up to a limit.

import gleam/list
import gleam/result
import gleam/string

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

/// The files of an archive as `#(name, bytes)`, directories left out.
/// One unsafe name refuses the whole archive: nothing of it is trusted then.
pub fn read(
  archive: BitArray,
  limits: Limits,
) -> Result(List(#(String, BitArray)), ZipError) {
  use checked <- result.map(open(archive, limits))
  list.map(checked.files, fn(file) { #(file.name, contents(file)) })
}

/// An archive every file of which has been read once and found whole: what
/// `read` answers, without holding every file's bytes at once.
pub opaque type Checked {
  Checked(files: List(File))
}

/// A file of a `Checked` archive, read again when its bytes are asked for.
pub opaque type File {
  File(name: String, archive: BitArray, entry: Entry, size: Int)
}

/// Check an archive as `read` does (the same errors for the same archive),
/// keeping only where each file is.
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
