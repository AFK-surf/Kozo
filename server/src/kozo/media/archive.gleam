//// Streaming ZIP export of a caller's pinned, authorized view.
//// Only entry metadata stays in memory; bytes go straight to a temp writer.

import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import kozo/media/relink.{portable_name}
import kozo/media/stage.{type Source}
import kozo/media/zip
import kozo/storage/port.{type Storage, type StorageError, type WriteHandle}

const range_bytes = 1_048_576

const export_manifest = ".kozo-export.jsonl"

const max_u32 = 4_294_967_295

const max_u16 = 65_535

pub opaque type Writer {
  Writer(
    handle: WriteHandle,
    offset: Int,
    names: Dict(String, #(String, NameKind)),
    entries: List(Written),
  )
}

type NameKind {
  FileName
  ImplicitDirectory
  DirectoryName
}

type Written {
  Written(name: String, hash: String, size: Int, crc: Int, offset: Int)
}

pub type Error {
  InvalidName(String)
  CollidingNames(String, String)
  Missing(String)
  BadContents(String)
  Storage(StorageError)
}

@external(erlang, "erlang", "crc32")
fn crc32(previous: Int, bytes: BitArray) -> Int

/// A finished file can be opened only after every requested source was copied
/// and verified. The caller supplies an actor-scoped storage and an unused
/// destination. A failed build aborts the hidden writer.
pub fn prepare(
  storage: Storage,
  destination: String,
  build: fn(Writer) -> Result(Writer, Error),
) -> Result(Source, Error) {
  use handle <- result.try(
    storage.open_temp_write("") |> result.map_error(Storage),
  )
  let writer = Writer(handle, 0, dict.new(), [])
  case build(writer) |> result.try(finish) {
    Error(error) -> {
      handle.abort()
      Error(error)
    }
    Ok(size) -> {
      use _ <- result.try(
        handle.commit(destination) |> result.map_error(Storage),
      )
      Ok(
        stage.Source(size, fn(offset, length) {
          storage.read_range(destination, offset, length)
        }),
      )
    }
  }
}

/// A source must belong to the same immutable view used to select its name
/// and expected hash. If a selected object is missing, do not claim a ZIP.
pub fn add(
  writer: Writer,
  name: String,
  hash: String,
  source: Source,
) -> Result(Writer, Error) {
  write_entry(writer, name, hash, source, FileName)
}

/// Include an empty folder in the archive. Parent folders are reserved for
/// name-collision checking even if the caller adds their children first.
pub fn add_directory(writer: Writer, name: String) -> Result(Writer, Error) {
  let empty = stage.Source(0, fn(_, _) { Ok(<<>>) })
  write_entry(writer, name, stage.digest(<<>>), empty, DirectoryName)
}

fn write_entry(
  writer: Writer,
  name: String,
  hash: String,
  source: Source,
  kind: NameKind,
) -> Result(Writer, Error) {
  let entry_name = case kind {
    DirectoryName -> name <> "/"
    _ -> name
  }
  use names <- result.try(
    case
      valid_name(name) && bit_array.byte_size(<<entry_name:utf8>>) <= max_u16
    {
      False -> Error(InvalidName(name))
      True -> reserve(writer.names, "", string.split(name, "/"), kind)
    },
  )
  let initial = crypto.new_hasher(crypto.Sha256)
  use start <- result.try(emit(writer, local_header(entry_name, source.size)))
  use #(crc, hasher) <- result.try(copy(
    start.handle,
    source,
    name,
    0,
    0,
    initial,
  ))
  let actual =
    crypto.digest(hasher) |> bit_array.base16_encode |> string.lowercase
  case hash == actual {
    False -> Error(BadContents(name))
    True -> {
      let written = Written(entry_name, hash, source.size, crc, writer.offset)
      finish_entry(Writer(..start, names:), written)
    }
  }
}

fn reserve(
  names: Dict(String, #(String, NameKind)),
  prefix: String,
  parts: List(String),
  intended: NameKind,
) -> Result(Dict(String, #(String, NameKind)), Error) {
  case parts {
    [] -> Ok(names)
    [part, ..tail] -> {
      let path = prefix <> part
      let key = portable_name(path)
      let kind = case tail {
        [] -> intended
        _ -> ImplicitDirectory
      }
      let assign = fn() {
        reserve(
          dict.insert(names, key, #(path, kind)),
          path <> "/",
          tail,
          intended,
        )
      }
      case dict.get(names, key) {
        Error(_) -> assign()
        Ok(#(prior, ImplicitDirectory))
          if prior == path && kind == DirectoryName
        -> assign()
        Ok(#(prior, previous))
          if prior == path && kind == ImplicitDirectory && previous != FileName
        -> reserve(names, path <> "/", tail, intended)
        Ok(#(prior, _)) -> Error(CollidingNames(prior, path))
      }
    }
  }
}

fn valid_name(name: String) -> Bool {
  zip.is_safe(name)
  && bit_array.byte_size(<<name:utf8>>) <= max_u16
  && portable_name(name) != portable_name(export_manifest)
  && list.all(string.split(name, "/"), fn(part) { part != "" && part != "." })
}

fn copy(
  handle: WriteHandle,
  source: Source,
  name: String,
  offset: Int,
  crc: Int,
  hasher: crypto.Hasher,
) -> Result(#(Int, crypto.Hasher), Error) {
  case source.size - offset {
    0 -> Ok(#(crc, hasher))
    remaining if remaining > 0 -> {
      let length = int.min(range_bytes, remaining)
      use bytes <- result.try(
        source.read(offset, length)
        |> result.map_error(fn(error) {
          case error {
            port.NotFound -> Missing(name)
            other -> Storage(other)
          }
        }),
      )
      case bit_array.byte_size(bytes) == length {
        False -> Error(BadContents(name))
        True -> {
          use _ <- result.try(handle.write(bytes) |> result.map_error(Storage))
          copy(
            handle,
            source,
            name,
            offset + length,
            crc32(crc, bytes),
            crypto.hash_chunk(hasher, bytes),
          )
        }
      }
    }
    _ -> Error(BadContents(name))
  }
}

fn emit(writer: Writer, bytes: BitArray) -> Result(Writer, Error) {
  use _ <- result.map(writer.handle.write(bytes) |> result.map_error(Storage))
  Writer(..writer, offset: writer.offset + bit_array.byte_size(bytes))
}

fn finish_entry(writer: Writer, entry: Written) -> Result(Writer, Error) {
  let writer =
    Writer(..writer, offset: writer.offset + entry.size, entries: [
      entry,
      ..writer.entries
    ])
  emit(writer, data_descriptor(entry))
}

fn finish(writer: Writer) -> Result(Int, Error) {
  let entries = list.reverse(writer.entries)
  use writer <- result.try(write_manifest(writer, entries))
  let central_offset = writer.offset
  let entries = list.reverse(writer.entries)
  use central <- result.try(
    list.try_fold(entries, writer, fn(writer, entry) {
      emit(writer, central_header(entry))
    }),
  )
  let count = list.length(entries)
  let size = central.offset - central_offset
  end_record(central.offset, central_offset, size, count)
  |> emit(central, _)
  |> result.map(fn(writer) { writer.offset })
}

fn manifest_line(item: Written) -> BitArray {
  let line =
    json.object([
      #("path", json.string(item.name)),
      #("sha256", json.string(item.hash)),
      #("size", json.int(item.size)),
    ])
    |> json.to_string
  <<line:utf8, 10>>
}

fn write_manifest(
  writer: Writer,
  entries: List(Written),
) -> Result(Writer, Error) {
  let header = <<"{\"format\":\"kozo-export-v1\"}\n":utf8>>
  let size =
    list.fold(entries, bit_array.byte_size(header), fn(size, entry) {
      size + bit_array.byte_size(manifest_line(entry))
    })
  use start <- result.try(emit(writer, local_header(export_manifest, size)))
  use _ <- result.try(start.handle.write(header) |> result.map_error(Storage))
  use crc <- result.try(
    list.try_fold(entries, crc32(0, header), fn(crc, entry) {
      let line = manifest_line(entry)
      use _ <- result.map(start.handle.write(line) |> result.map_error(Storage))
      crc32(crc, line)
    }),
  )
  finish_entry(start, Written(export_manifest, "", size, crc, writer.offset))
}

fn local_header(name: String, size: Int) -> BitArray {
  let name_size = bit_array.byte_size(<<name:utf8>>)
  let #(version, reported_size, extra) = case size >= max_u32 {
    True -> #(45, max_u32, <<
      1:little-size(16),
      16:little-size(16),
      size:little-size(64),
      size:little-size(64),
    >>)
    False -> #(20, 0, <<>>)
  }
  let extra_size = bit_array.byte_size(extra)
  <<
    0x04034b50:little-size(32), version:little-size(16), 0x0808:little-size(16),
    0:16, 0:16, 33:little-size(16), 0:32, reported_size:little-size(32),
    reported_size:little-size(32), name_size:little-size(16),
    extra_size:little-size(16), name:utf8, extra:bits,
  >>
}

fn data_descriptor(file: Written) -> BitArray {
  let size = file.size
  let crc = file.crc
  let sizes = case size >= max_u32 {
    True -> <<size:little-size(64), size:little-size(64)>>
    False -> <<size:little-size(32), size:little-size(32)>>
  }
  <<0x08074b50:little-size(32), crc:little-size(32), sizes:bits>>
}

fn central_header(file: Written) -> BitArray {
  let Written(name, _, size, crc, offset) = file
  let name_size = bit_array.byte_size(<<name:utf8>>)
  let #(version, reported_size, reported_offset, extra) = case
    size >= max_u32 || offset >= max_u32
  {
    True -> #(45, max_u32, max_u32, <<
      1:little-size(16),
      24:little-size(16),
      size:little-size(64),
      size:little-size(64),
      offset:little-size(64),
    >>)
    False -> #(20, size, offset, <<>>)
  }
  let extra_size = bit_array.byte_size(extra)
  <<
    0x02014b50:little-size(32), version:little-size(16), version:little-size(16),
    0x0808:little-size(16), 0:16, 0:16, 33:little-size(16), crc:little-size(32),
    reported_size:little-size(32), reported_size:little-size(32),
    name_size:little-size(16), extra_size:little-size(16), 0:16, 0:16, 0:16,
    0:32, reported_offset:little-size(32), name:utf8, extra:bits,
  >>
}

fn end_record(after: Int, offset: Int, size: Int, count: Int) -> BitArray {
  let zip64 = case count >= max_u16 || offset >= max_u32 || size >= max_u32 {
    True -> <<
      0x06064b50:little-size(32), 44:little-size(64), 45:little-size(16),
      45:little-size(16), 0:32, 0:32, count:little-size(64),
      count:little-size(64), size:little-size(64), offset:little-size(64),
      0x07064b50:little-size(32), 0:32, after:little-size(64), 1:little-size(32),
    >>
    False -> <<>>
  }
  let shown_count = int.min(count, max_u16)
  let shown_size = int.min(size, max_u32)
  let shown_offset = int.min(offset, max_u32)
  <<
    zip64:bits, 0x06054b50:little-size(32), 0:32, shown_count:little-size(16),
    shown_count:little-size(16), shown_size:little-size(32),
    shown_offset:little-size(32), 0:16,
  >>
}
