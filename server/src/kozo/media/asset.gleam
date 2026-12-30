//// Content-addressed media: `assets/<sha256[0..2]>/<sha256>.<ext>`, written
//// once, never changed, served by byte range straight from storage.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/doc/path
import kozo/media/sniff.{type Kind}
import kozo/storage/port.{type Storage, type StorageError, type WriteHandle}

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
  TooLarge(limit: Int)
  NotFound
  Storage(StorageError)
}

/// The largest asset accepted unless the caller says otherwise: 2 GiB.
pub const max_bytes = 2_147_483_648

/// How much of a file is read to learn its kind and size.
const head_bytes = 262_144

pub fn path_of(hash: String, ext: String) -> String {
  path.assets <> "/" <> string.slice(hash, 0, 2) <> "/" <> hash <> "." <> ext
}

/// The Markdown that places the asset: an `Image`, or a `Video` by its
/// extension.
pub fn markdown(asset: Asset, alt: String) -> String {
  "![" <> alt <> "](" <> path_of(asset.hash, asset.ext) <> ")"
}

pub fn is_hash(text: String) -> Bool {
  string.length(text) == 64
  && list.all(string.to_graphemes(text), string.contains("0123456789abcdef", _))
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
    kind: Option(Kind),
    max_bytes: Int,
  )
}

/// With this much of a file every supported kind can be told.
const sniff_bytes = 4096

pub fn begin(storage: Storage, max_bytes: Int) -> Result(Upload, MediaError) {
  use handle <- result.map(
    // Beside where it will land, so that committing is a rename.
    storage.open_temp_write(path.assets) |> result.map_error(Storage),
  )
  Upload(
    storage:,
    handle:,
    hasher: crypto.new_hasher(crypto.Sha256),
    size: 0,
    head: <<>>,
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
  let kind = case upload.kind, bit_array.byte_size(head) >= sniff_bytes {
    Some(kind), _ -> Ok(Some(kind))
    None, True -> sniff.sniff(head) |> result.map(Some)
    None, False -> Ok(None)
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
              kind:,
            ),
          )
      }
  }
}

/// Move the upload to `assets/<h0..2>/<sha256>.<ext>`, the extension being
/// what the content is.  Bytes that are already stored are left as they are.
pub fn finish(upload: Upload) -> Result(Asset, MediaError) {
  let failed = fn(error) {
    upload.handle.abort()
    Error(error)
  }
  let kind = case upload.kind {
    Some(kind) -> Ok(kind)
    None -> sniff.sniff(upload.head)
  }
  case upload.size, kind {
    0, _ -> failed(Empty)
    _, Error(_) -> failed(Unsupported)
    _, Ok(kind) -> {
      let hash =
        crypto.digest(upload.hasher)
        |> bit_array.base16_encode
        |> string.lowercase
      let found = asset(hash, kind, upload.size, upload.head)
      let at = path_of(hash, found.ext)
      case upload.storage.stat(at) {
        Ok(port.Stat(size:, ..)) if size == found.size -> {
          upload.handle.abort()
          Ok(found)
        }
        _ ->
          // `commit` creates the directory and ends the handle either way.
          upload.handle.commit(at)
          |> result.map_error(Storage)
          |> result.replace(found)
      }
    }
  }
}

pub fn cancel(upload: Upload) -> Nil {
  upload.handle.abort()
}

/// Store bytes that are already in memory (a member of an imported archive).
pub fn put(storage: Storage, bytes: BitArray) -> Result(Asset, MediaError) {
  begin(storage, max_bytes)
  |> result.try(feed(_, bytes))
  |> result.try(finish)
}

/// The extension a hash is stored under, by listing its directory.
pub fn ext_of(storage: Storage, hash: String) -> Result(String, MediaError) {
  use <- guard(is_hash(hash))
  let dir = path.assets <> "/" <> string.slice(hash, 0, 2)
  case storage.list(dir) {
    Error(port.NotFound) -> Error(NotFound)
    Error(e) -> Error(Storage(e))
    Ok(entries) ->
      list.find_map(entries, fn(entry) {
        let name = path.split(path.child(dir, entry.path)).1
        case string.split_once(name, ".") {
          Ok(#(stem, ext)) if stem == hash && !entry.is_dir -> Ok(ext)
          _ -> Error(Nil)
        }
      })
      |> result.replace_error(NotFound)
  }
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

/// A stored asset's kind and size, read from its first bytes.
pub fn describe(
  storage: Storage,
  hash: String,
  ext: String,
) -> Result(Asset, MediaError) {
  use <- guard(is_hash(hash))
  use kind <- result.try(sniff.of_ext(ext) |> result.replace_error(NotFound))
  let at = path_of(hash, ext)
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
    Suffix(0) -> Error(Nil)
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

/// GET of one asset: `200` whole, `206` for a `Range`, `304` when the client
/// has it, `416` for a range past the end, `404` otherwise.  The kind comes
/// from the stored extension; nothing is ever sent as HTML.
pub fn serve(
  storage: Storage,
  hash hash: String,
  ext ext: String,
  range range: Option(String),
  if_none_match if_none_match: Option(String),
) -> Reply {
  let at = path_of(hash, ext)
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
          #("cache-control", "public, max-age=31536000, immutable"),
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
        False, Whole, _ if size > max_range_bytes ->
          Reply(
            200,
            headers,
            Stored(
              fn(offset, length) { storage.read_range(at, offset, length) },
              size,
            ),
          )
        False, Whole, _ -> body(storage.read_all(at), 200, headers)
        False, _, Error(_) ->
          Reply(
            416,
            [#("content-range", "bytes */" <> int.to_string(size)), ..headers],
            Bytes(<<>>),
          )
        False, _, Ok(#(first, length)) ->
          body(storage.read_range(at, first, length), 206, [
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
          ])
      }
    }
    True, Error(e) -> failure(missing(e))
    _, _ -> not_found()
  }
}

/// Why there is no file to send: it is not there, or the storage failed.
pub fn failure(error: MediaError) -> Reply {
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

fn body(
  read: Result(BitArray, StorageError),
  status: Int,
  headers: List(#(String, String)),
) -> Reply {
  case read {
    Ok(bytes) -> Reply(status, headers, Bytes(bytes))
    Error(e) -> failure(missing(e))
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

/// Delete the stored file of a hash.  Whether a document still shows it is
/// for the caller to check first.
pub fn delete(storage: Storage, hash: String) -> Result(Nil, MediaError) {
  use ext <- result.try(ext_of(storage, hash))
  storage.delete(path_of(hash, ext)) |> result.map_error(missing)
}
