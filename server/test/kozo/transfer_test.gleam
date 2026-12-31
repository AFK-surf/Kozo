//// Archive validation through the same bounded reader as a staged import.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/result
import gleam/string
import kozo/media/stage
import kozo/media/zip
import kozo/storage/port

pub const fixture_limits =
  zip.Limits(max_entries: 5000, max_total_bytes: 536_870_912)

type ZipOption {
  Memory
}

@external(erlang, "unicode", "characters_to_list")
fn characters_to_list(name: String) -> List(Int)

@external(erlang, "zip", "create")
fn zip_create(
  name: List(Int),
  files: List(#(List(Int), BitArray)),
  options: List(ZipOption),
) -> Result(#(List(Int), BitArray), Dynamic)

/// Generate independent ZIP fixtures, including deflated members.
pub fn fixture_zip(
  files: List(#(String, BitArray)),
) -> Result(BitArray, Dynamic) {
  let entries =
    list.map(files, fn(file) { #(characters_to_list(file.0), file.1) })
  use #(_, bytes) <- result.map(
    zip_create(characters_to_list("fixture.zip"), entries, [Memory]),
  )
  bytes
}

/// Unpack small test fixtures using production ZIP validation and member reads.
pub fn unpack(
  archive: BitArray,
  limits: zip.Limits,
) -> Result(List(#(String, BitArray)), zip.ZipError) {
  let source =
    stage.Source(bit_array.byte_size(archive), fn(offset, length) {
      bit_array.slice(archive, offset, length)
      |> result.replace_error(port.NotFound)
    })
  use directory <- result.try(
    zip.open_source(source, limits) |> result.map_error(zip_error),
  )
  use files <- result.map(
    zip.fold_entries(directory, [], fn(files, _, entry) {
      use chunks <- result.try(
        zip.fold_entry(directory, entry, entry.size, [], fn(chunks, chunk) {
          Ok([chunk, ..chunks])
        })
        |> result.map_error(zip_error),
      )
      case string.ends_with(entry.name, "/") {
        True -> Ok(files)
        False ->
          Ok([#(entry.name, bit_array.concat(list.reverse(chunks))), ..files])
      }
    })
    |> result.map_error(zip_error),
  )
  list.reverse(files)
}

fn zip_error(error: zip.RangeError(zip.ZipError)) -> zip.ZipError {
  case error {
    zip.Broken(error) | zip.Sink(error) -> error
    zip.ReadStorage(_) -> zip.NotZip("cannot read supplied archive bytes")
  }
}

/// An archive with a local header and a directory entry written by hand, so a
/// name or a size can be anything.
fn stored_zip(name: String, body: BitArray, claimed_size: Int) -> BitArray {
  let name_size = bit_array.byte_size(<<name:utf8>>)
  let size = bit_array.byte_size(body)
  let crc = crc32(body)
  let local = <<
    0x04034b50:little-size(32), 20:little-size(16), 0x0800:little-size(16),
    0:little-size(16), 0:size(32), crc:little-size(32), size:little-size(32),
    claimed_size:little-size(32), name_size:little-size(16), 0:size(16),
    name:utf8, body:bits,
  >>
  let central = <<
    0x02014b50:little-size(32), 20:little-size(16), 20:little-size(16),
    0x0800:little-size(16), 0:little-size(16), 0:size(32), crc:little-size(32),
    size:little-size(32), claimed_size:little-size(32),
    name_size:little-size(16), 0:size(16), 0:size(16), 0:size(16), 0:size(16),
    0:size(32), 0:little-size(32), name:utf8,
  >>
  <<
    local:bits,
    central:bits,
    0x06054b50:little-size(32),
    0:size(32),
    1:little-size(16),
    1:little-size(16),
    { bit_array.byte_size(central) }:little-size(32),
    { bit_array.byte_size(local) }:little-size(32),
    0:size(16),
  >>
}

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

pub fn zip_round_trips_names_in_any_script_test() {
  let files = [
    #("笔记/晨间.md", <<"# 晨间\n":utf8>>),
    #("assets/x.bin", <<0:size(80_000)>>),
    #("empty.md", <<>>),
  ]
  let assert Ok(archive) = fixture_zip(files)
  // Deflated: ten thousand zero bytes take far less.
  assert bit_array.byte_size(archive) < 2000
  assert unpack(archive, fixture_limits) == Ok(files)
  assert unpack(stored_zip("a.md", <<"hi":utf8>>, 2), fixture_limits)
    == Ok([#("a.md", <<"hi":utf8>>)])
}

pub fn zip_refuses_paths_that_leave_the_archive_test() {
  assert zip.is_safe("notes/a.md") && zip.is_safe("a..b/c.md")
  use name <- list.each([
    "../evil.md", "notes/../../evil.md", "/etc/passwd", "C:/Windows/x.md",
    "a\\..\\b.md", "..",
  ])
  assert !zip.is_safe(name)
  assert unpack(stored_zip(name, <<"x":utf8>>, 1), fixture_limits)
    == Error(zip.UnsafePath(name))
}

pub fn zip_stops_at_its_limits_test() {
  let limits = zip.Limits(max_entries: 2, max_total_bytes: 1000)
  // Honest and too large: refused from the directory alone.
  let assert Ok(big) = fixture_zip([#("a.bin", <<0:size(16_000)>>)])
  assert unpack(big, limits) == Error(zip.TooLarge)
  // A member that lies about its size is stopped while inflating.
  assert unpack(lie_about_size(big, 2000, 10), limits)
    == Error(zip.Damaged("a.bin"))
  // Two honest members fit alone but not together.
  let assert Ok(two) =
    fixture_zip([#("a", <<0:size(4800)>>), #("b", <<0:size(4800)>>)])
  assert unpack(two, limits) == Error(zip.TooLarge)
  let assert Ok(three) = fixture_zip([#("a", <<>>), #("b", <<>>), #("c", <<>>)])
  assert unpack(three, limits) == Error(zip.TooLarge)
  let assert Error(zip.NotZip(_)) = unpack(<<"not a zip at all":utf8>>, limits)
  let assert Error(zip.NotZip(_)) = unpack(<<>>, limits)
  // A flipped byte in the data fails the checksum.
  let assert Error(zip.Damaged("a.md")) =
    unpack(stored_zip("a.md", <<"hi":utf8>>, 2) |> flip(34), limits)
}

/// Replace the first little-endian 32-bit `size` in the archive's directory
/// (after the last local header) with `claimed`.
@external(erlang, "kozo_media_test_ffi", "lie_about_size")
fn lie_about_size(archive: BitArray, size: Int, claimed: Int) -> BitArray

@external(erlang, "kozo_media_test_ffi", "flip")
fn flip(bytes: BitArray, at: Int) -> BitArray
