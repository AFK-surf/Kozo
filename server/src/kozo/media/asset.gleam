//// Content-addressed media: `assets/<sha256[0..2]>/<sha256>.<ext>`, written
//// once, never changed, served by byte range from a published root.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/doc/path
import kozo/media/sniff.{type Kind}
import kozo/storage/port.{type Storage, type StorageError, type WriteHandle}
import kozo/storage/verified_read

pub type Asset {
  Asset(
    /// sha256 of the bytes, lower-case hex.
    hash: String,
    ext: String,
    mime: String,
    size: Int,
    /// Pixels, for the image kinds whose header says.
    width: Option(Int),
    height: Option(Int),
  )
}

pub type MediaError {
  /// Not one of PNG, JPEG, GIF, WebP, AVIF, SVG, MP4, WebM, MOV.
  Unsupported
  Empty
  HashMismatch
  TooLarge(limit: Int)
  NotFound
  Storage(StorageError)
}

/// How much of a file is read to learn its kind and size.
pub const head_bytes = 262_144

pub fn path_of(hash: String, ext: String) -> String {
  path.assets <> "/" <> string.slice(hash, 0, 2) <> "/" <> hash <> "." <> ext
}

/// The Markdown that places the asset: an `Image`, or a `Video` by its
/// extension.
pub fn markdown(asset: Asset, alt: String) -> String {
  "![" <> alt <> "](" <> path_of(asset.hash, asset.ext) <> ")"
}

pub fn json(found: Asset) -> Json {
  json.object(json_fields(found))
}

pub fn json_fields(found: Asset) -> List(#(String, Json)) {
  [
    #("hash", json.string(found.hash)),
    #("ext", json.string(found.ext)),
    #("path", json.string(path_of(found.hash, found.ext))),
    #("mime", json.string(found.mime)),
    #("size", json.int(found.size)),
    #("width", json.nullable(found.width, json.int)),
    #("height", json.nullable(found.height, json.int)),
    #("markdown", json.string(markdown(found, ""))),
  ]
}

pub fn is_hash(text: String) -> Bool {
  string.length(text) == 64
  && list.all(string.to_graphemes(text), string.contains("0123456789abcdef", _))
}

pub fn supported_extension(ext: String) -> Bool {
  ext != "" && result.is_ok(sniff.of_ext(ext))
}

fn asset(hash: String, kind: Kind, size: Int, head: BitArray) -> Asset {
  let dimensions = sniff.dimensions(kind, head)
  Asset(
    hash:,
    ext: sniff.ext(kind),
    mime: sniff.mime(kind),
    size:,
    width: option.map(dimensions, fn(d) { d.0 }),
    height: option.map(dimensions, fn(d) { d.1 }),
  )
}

// --- storing -----------------------------------------------------------------

/// An upload in progress.  It holds the hash state and the first
/// `head_bytes` of the file, never the file: memory stays flat however large
/// the upload is.
pub opaque type Upload {
  Upload(
    storage: Storage,
    handle: WriteHandle,
    hasher: crypto.Hasher,
    size: Int,
    head: BitArray,
    audio_header: BitArray,
    kind: Option(Kind),
    max_bytes: Int,
  )
}

/// With this much of a file every supported kind can be told.
const sniff_bytes = 4096

pub fn begin_at(
  storage: Storage,
  prefix: String,
  max_bytes: Int,
) -> Result(Upload, MediaError) {
  use handle <- result.map(
    storage.open_temp_write(prefix) |> result.map_error(Storage),
  )
  Upload(
    storage:,
    handle:,
    hasher: crypto.new_hasher(crypto.Sha256),
    size: 0,
    head: <<>>,
    audio_header: <<>>,
    kind: None,
    max_bytes:,
  )
}

/// Append a piece.  After an `Error` the upload is over and its temporary
/// file is gone: a file that is too large or not media is refused as soon as
/// that is known, not after it was written.
pub fn feed(upload: Upload, chunk: BitArray) -> Result(Upload, MediaError) {
  let size = upload.size + bit_array.byte_size(chunk)
  let room = head_bytes - bit_array.byte_size(upload.head)
  let head = case room > 0 {
    True -> {
      let take = int.min(room, bit_array.byte_size(chunk))
      let assert Ok(start) = bit_array.slice(chunk, 0, take)
      <<upload.head:bits, start:bits>>
    }
    False -> upload.head
  }
  let tagged_audio_at = sniff.mp3_offset(head)
  let audio_header = case tagged_audio_at, upload.kind {
    Ok(at), None -> capture_header(at, chunk, upload.size, upload.audio_header)
    _, _ -> upload.audio_header
  }
  let kind = case upload.kind, tagged_audio_at {
    Some(kind), _ -> Ok(Some(kind))
    None, Ok(at) if size < at + 4 -> Ok(None)
    None, Ok(_) ->
      case sniff.mp3_frame(audio_header) {
        True -> Ok(Some(sniff.Mp3))
        False -> Error(Nil)
      }
    None, Error(_) if size >= sniff_bytes ->
      sniff.sniff(head) |> result.map(Some)
    None, Error(_) -> Ok(None)
  }
  let failed = fn(error) {
    upload.handle.abort()
    Error(error)
  }
  case kind, size > upload.max_bytes {
    _, True -> failed(TooLarge(upload.max_bytes))
    Error(_), _ -> failed(Unsupported)
    Ok(kind), False ->
      case upload.handle.write(chunk) {
        Error(e) -> failed(Storage(e))
        Ok(_) ->
          Ok(
            Upload(
              ..upload,
              hasher: crypto.hash_chunk(upload.hasher, chunk),
              size:,
              head:,
              audio_header:,
              kind:,
            ),
          )
      }
  }
}

fn capture_header(
  at: Int,
  chunk: BitArray,
  offset: Int,
  previous: BitArray,
) -> BitArray {
  // Previous short transport reads may have split the frame's four bytes.
  let first = int.max(at, offset)
  let last = int.min(at + 4, offset + bit_array.byte_size(chunk))
  case last > first {
    True -> {
      let assert Ok(bytes) =
        bit_array.slice(chunk, first - offset, last - first)
      <<previous:bits, bytes:bits>>
    }
    False -> previous
  }
}

/// Commit a verified asset to a caller-selected content address. The caller
/// owns the authorization of that address; it need not be a public asset path.
pub fn finish_as(
  upload: Upload,
  expected_hash: Option(String),
  destination: fn(String, String) -> String,
) -> Result(Asset, MediaError) {
  finish_checked(upload, destination, fn(e) { e }, fn(found) {
    case expected_hash {
      Some(expected) if expected != found.hash -> Error(HashMismatch)
      _ -> Ok(Nil)
    }
  })
}

/// Check the measured identity before committing any permanent bytes.
/// A direct upload uses this point to bind its stage to exactly one file.
pub fn finish_checked(
  upload: Upload,
  destination: fn(String, String) -> String,
  wrap: fn(MediaError) -> e,
  check: fn(Asset) -> Result(Nil, e),
) -> Result(Asset, e) {
  let failed = fn(error) {
    upload.handle.abort()
    Error(error)
  }
  let kind = case upload.kind {
    Some(kind) -> Ok(kind)
    None -> sniff.sniff(upload.head)
  }
  case upload.size, kind {
    0, _ -> failed(wrap(Empty))
    _, Error(_) -> failed(wrap(Unsupported))
    _, Ok(kind) -> {
      let hash =
        crypto.digest(upload.hasher)
        |> bit_array.base16_encode
        |> string.lowercase
      let found = asset(hash, kind, upload.size, upload.head)
      case check(found) {
        Error(e) -> failed(e)
        Ok(_) -> {
          let at = destination(hash, found.ext)
          case upload.storage.stat(at) {
            Ok(port.Stat(is_dir: False, size:, ..)) if size == found.size -> {
              upload.handle.abort()
              verify(upload.storage, at, found.size, hash)
              |> result.map_error(wrap)
              |> result.replace(found)
            }
            Ok(_) -> failed(wrap(HashMismatch))
            Error(port.NotFound) ->
              upload.handle.commit(at)
              |> result.map_error(fn(e) { wrap(Storage(e)) })
              |> result.replace(found)
            Error(error) -> failed(wrap(Storage(error)))
          }
        }
      }
    }
  }
}

/// Compare the exact bytes at an immutable address, in bounded reads.
pub fn verify(
  storage: Storage,
  at: String,
  size: Int,
  hash: String,
) -> Result(Nil, MediaError) {
  use actual <- result.try(
    verified_read.digest(storage, at, size) |> result.map_error(missing),
  )
  case actual == hash {
    True -> Ok(Nil)
    False -> Error(HashMismatch)
  }
}

pub fn cancel(upload: Upload) -> Nil {
  upload.handle.abort()
}

fn guard(
  ok: Bool,
  then: fn() -> Result(a, MediaError),
) -> Result(a, MediaError) {
  case ok {
    True -> then()
    False -> Error(NotFound)
  }
}

pub fn describe_at(
  storage: Storage,
  at: String,
  hash: String,
  ext: String,
) -> Result(Asset, MediaError) {
  use <- guard(is_hash(hash))
  use kind <- result.try(sniff.of_ext(ext) |> result.replace_error(NotFound))
  use stat <- result.try(storage.stat(at) |> result.map_error(missing))
  use head <- result.map(
    storage.read_range(at, 0, int.min(head_bytes, stat.size))
    |> result.map_error(missing),
  )
  Asset(..asset(hash, kind, stat.size, head), ext:)
}

fn missing(error: StorageError) -> MediaError {
  case error {
    port.NotFound -> NotFound
    other -> Storage(other)
  }
}

// --- serving -----------------------------------------------------------------

/// An HTTP answer, whichever server sends it.
pub type Reply {
  Reply(status: Int, headers: List(#(String, String)), body: Body)
}

pub type Body {
  Bytes(BitArray)
  /// A whole stored file, too large to hold: whoever sends it calls
  /// `read(offset, length)` piece by piece.
  Stored(read: fn(Int, Int) -> Result(BitArray, StorageError), size: Int)
}

/// Recheck the authorization of this fixed source before every storage
/// piece. The transport may send that piece in smaller frames.
pub fn guard_read(
  read: fn(Int, Int) -> Result(BitArray, error),
  authorize: fn() -> Result(Nil, error),
) -> fn(Int, Int) -> Result(BitArray, error) {
  fn(offset, length) {
    use _ <- result.try(authorize())
    read(offset, length)
  }
}

/// Attach continuing authorization to an already authorized reply. Once
/// a stream has started any error closes it with the remaining bytes unsent.
pub fn with_authorized_read(
  reply: Reply,
  authorize: fn() -> Result(Nil, StorageError),
) -> Reply {
  case reply.body {
    Stored(read:, size:) ->
      Reply(..reply, body: Stored(guard_read(read, authorize), size))
    Bytes(_) -> reply
  }
}

/// The most one answer holds in memory.  A player asking for `bytes=0-` gets
/// this much and asks again; a request without `Range` for a larger file is
/// answered as `Stored`.
pub const max_range_bytes = 8_388_608

pub type Range {
  /// Not a single satisfiable-looking `bytes=` range: answer with the whole.
  Whole
  /// `bytes=<first>-` or `bytes=<first>-<last>`.
  From(first: Int, last: Option(Int))
  /// `bytes=-<n>`: the last n bytes.
  Suffix(length: Int)
}

pub fn parse_range(header: String) -> Range {
  let number = fn(text) {
    case list.all(string.to_graphemes(text), string.contains("0123456789", _)) {
      True -> int.parse(text)
      False -> Error(Nil)
    }
  }
  case string.trim(header) {
    "bytes=" <> spec ->
      case
        string.contains(spec, ","),
        string.split_once(string.trim(spec), "-")
      {
        False, Ok(#("", last)) ->
          number(last) |> result.map(Suffix) |> result.unwrap(Whole)
        False, Ok(#(first, "")) ->
          number(first) |> result.map(From(_, None)) |> result.unwrap(Whole)
        False, Ok(#(first, last)) ->
          case number(first), number(last) {
            Ok(first), Ok(last) if last >= first -> From(first, Some(last))
            _, _ -> Whole
          }
        _, _ -> Whole
      }
    _ -> Whole
  }
}

/// `#(first, length)` of the bytes to send from a file of `size`, at most
/// `max_range_bytes`; `Error` when the range starts past the end (416).
pub fn resolve_range(range: Range, size: Int) -> Result(#(Int, Int), Nil) {
  case range {
    Whole -> Ok(#(0, size))
    Suffix(length) if length <= 0 || size <= 0 -> Error(Nil)
    Suffix(length) -> {
      let length = int.min(length, size)
      Ok(#(size - length, int.min(length, max_range_bytes)))
    }
    From(first, _) if first >= size -> Error(Nil)
    From(first, last) -> {
      let last = int.min(option.unwrap(last, size - 1), size - 1)
      Ok(#(first, int.min(last - first + 1, max_range_bytes)))
    }
  }
}

/// Stream an already authorized media address in the published workspace
/// view. Shared HTTP caches must never stand in for a fresh authorization.
pub fn serve_published(
  storage: Storage,
  at: String,
  hash: String,
  ext: String,
  range: Option(String),
  if_none_match: Option(String),
) -> Reply {
  let kind = sniff.of_ext(ext)
  case is_hash(hash), storage.stat(at) {
    True, Ok(port.Stat(is_dir: False, size:, ..)) -> {
      let etag = "\"" <> hash <> "\""
      let content_type =
        result.map(kind, sniff.mime)
        |> result.unwrap("application/octet-stream")
      let headers =
        [
          #("content-type", content_type),
          #("accept-ranges", "bytes"),
          #("etag", etag),
          #("cache-control", "no-store"),
          #("x-content-type-options", "nosniff"),
        ]
        |> list.append(case kind {
          // An SVG opened on its own is a document that can run script.
          Ok(sniff.Svg) -> [
            #("content-security-policy", "sandbox; default-src 'none'"),
          ]
          _ -> []
        })
      let has_it = case if_none_match {
        Some(tags) ->
          string.split(tags, ",")
          |> list.map(string.trim)
          |> list.any(fn(tag) {
            tag == etag || tag == "W/" <> etag || tag == "*"
          })
        None -> False
      }
      let wanted = option.map(range, parse_range) |> option.unwrap(Whole)
      case has_it, wanted, resolve_range(wanted, size) {
        True, _, _ -> Reply(304, headers, Bytes(<<>>))
        False, Whole, _ -> stream(storage, at, 0, size, 200, headers)
        False, _, Error(_) ->
          Reply(
            416,
            [#("content-range", "bytes */" <> int.to_string(size)), ..headers],
            Bytes(<<>>),
          )
        False, _, Ok(#(first, length)) -> {
          let headers = [
            #(
              "content-range",
              "bytes "
                <> int.to_string(first)
                <> "-"
                <> int.to_string(first + length - 1)
                <> "/"
                <> int.to_string(size),
            ),
            ..headers
          ]
          stream(storage, at, first, length, 206, headers)
        }
      }
    }
    True, Error(e) -> failure(missing(e))
    _, _ -> not_found()
  }
}

fn stream(
  storage: Storage,
  at: String,
  start: Int,
  size: Int,
  status: Int,
  headers: List(#(String, String)),
) -> Reply {
  Reply(
    status,
    headers,
    Stored(
      fn(offset, length) {
        let requested = int.min(length, size - offset)
        use bytes <- result.try(storage.read_range(
          at,
          start + offset,
          requested,
        ))
        case bit_array.byte_size(bytes) == requested {
          True -> Ok(bytes)
          False -> Error(port.IoError("short media response"))
        }
      },
      size,
    ),
  )
}

/// Why there is no file to send: it is not there, or the storage failed.
fn failure(error: MediaError) -> Reply {
  case error {
    Storage(_) ->
      Reply(
        502,
        [#("content-type", "text/plain; charset=utf-8")],
        Bytes(<<"storage unavailable":utf8>>),
      )
    _ -> not_found()
  }
}

pub fn not_found() -> Reply {
  Reply(
    404,
    [
      #("content-type", "text/plain; charset=utf-8"),
      #("cache-control", "no-store"),
    ],
    Bytes(<<"not found":utf8>>),
  )
}

// --- housekeeping ------------------------------------------------------------

pub type Stored {
  StoredAsset(hash: String, ext: String, size: Int, mtime_ms: Int)
}

/// Every stored asset, by hash: one listing per `assets/<h0..2>/` directory,
/// no file is read.
pub fn all(storage: Storage) -> Result(List(Stored), MediaError) {
  case storage.list(path.assets) {
    Error(port.NotFound) -> Ok([])
    Error(e) -> Error(Storage(e))
    Ok(dirs) ->
      list.filter(dirs, fn(d) { d.is_dir })
      |> list.try_map(fn(d) {
        let dir = path.child(path.assets, d.path)
        case storage.list(dir) {
          Error(port.NotFound) -> Ok([])
          Error(e) -> Error(Storage(e))
          Ok(files) ->
            Ok(
              list.filter_map(files, fn(f) {
                let name = path.split(path.child(dir, f.path)).1
                case string.split_once(name, ".") {
                  Ok(#(hash, ext)) if !f.is_dir ->
                    case is_hash(hash) {
                      True -> Ok(StoredAsset(hash, ext, f.size, f.mtime_ms))
                      False -> Error(Nil)
                    }
                  _ -> Error(Nil)
                }
              }),
            )
        }
      })
      |> result.map(list.flatten)
      |> result.map(list.sort(_, fn(a, b) { string.compare(a.hash, b.hash) }))
  }
}
