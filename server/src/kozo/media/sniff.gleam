//// What a media file is, from its first bytes and nothing else: the name and
//// the Content-Type a client sent are never believed.  Image sizes come from
//// the same headers, without decoding (DESIGN.md D11: no ffmpeg).

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Kind {
  Png
  Jpeg
  Gif
  Webp
  Avif
  Svg
  Mp4
  Webm
  Mov
  Mp3
  M4a
}

pub const kinds = [Png, Jpeg, Gif, Webp, Avif, Svg, Mp4, Webm, Mov, Mp3, M4a]

/// The extension an asset of this kind is stored under.
pub fn ext(kind: Kind) -> String {
  case kind {
    Png -> "png"
    Jpeg -> "jpg"
    Gif -> "gif"
    Webp -> "webp"
    Avif -> "avif"
    Svg -> "svg"
    Mp4 -> "mp4"
    Webm -> "webm"
    Mov -> "mov"
    Mp3 -> "mp3"
    M4a -> "m4a"
  }
}

pub fn mime(kind: Kind) -> String {
  case kind {
    Png -> "image/png"
    Jpeg -> "image/jpeg"
    Gif -> "image/gif"
    Webp -> "image/webp"
    Avif -> "image/avif"
    Svg -> "image/svg+xml"
    Mp4 -> "video/mp4"
    Webm -> "video/webm"
    Mov -> "video/quicktime"
    Mp3 -> "audio/mpeg"
    M4a -> "audio/mp4"
  }
}

/// The kind a stored extension stands for (any case; `jpeg` and `m4v` too).
pub fn of_ext(extension: String) -> Result(Kind, Nil) {
  case string.lowercase(extension) {
    "jpeg" -> Ok(Jpeg)
    "m4v" -> Ok(Mp4)
    lower -> list.find(kinds, fn(kind) { ext(kind) == lower })
  }
}

@external(erlang, "kozo_media_ffi", "find")
fn find(bytes: BitArray, pattern: BitArray) -> Result(Int, Nil)

const mp4_brands = [
  "isom", "iso2", "iso3", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "M4V ",
  "M4VH", "M4VP", "MSNV", "dash", "mmp4", "3gp4", "3gp5", "3gp6", "f4v ",
]

pub fn is_audio(kind: Kind) -> Bool {
  case kind {
    Mp3 | M4a -> True
    _ -> False
  }
}

/// The existing playable Markdown block covers both audio and video.
pub fn is_playable(kind: Kind) -> Bool {
  case kind {
    Mp3 | M4a | Mp4 | Webm | Mov -> True
    _ -> False
  }
}

/// The kind of the file starting with `head` (its first 4 KiB are enough).
pub fn sniff(head: BitArray) -> Result(Kind, Nil) {
  case head {
    <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, _:bits>> -> Ok(Png)
    <<0xFF, 0xD8, 0xFF, _:bits>> -> Ok(Jpeg)
    <<"GIF87a":utf8, _:bits>> | <<"GIF89a":utf8, _:bits>> -> Ok(Gif)
    <<"RIFF":utf8, _:size(32), "WEBP":utf8, _:bits>> -> Ok(Webp)
    <<size:size(32), "ftyp":utf8, brand:bytes-size(4), _:size(32), rest:bits>> -> {
      // The compatible brands that follow the major one, inside the box.
      let compatible =
        bit_array.slice(
          rest,
          0,
          int.clamp(size - 16, 0, bit_array.byte_size(rest)),
        )
        |> result.unwrap(<<>>)
      let has = fn(wanted: String) {
        brand == <<wanted:utf8>> || has_brand(compatible, <<wanted:utf8>>)
      }
      case has("avif") || has("avis"), has("M4A ") {
        True, _ -> Ok(Avif)
        False, True -> Ok(M4a)
        False, False ->
          case brand {
            <<"qt  ":utf8>> -> Ok(Mov)
            _ ->
              case list.any(mp4_brands, fn(b) { brand == <<b:utf8>> }) {
                True -> Ok(Mp4)
                False -> Error(Nil)
              }
          }
      }
    }
    <<0x1A, 0x45, 0xDF, 0xA3, _:bits>> -> {
      // EBML: WebM says so in its DocType, right in the header.
      let header =
        bit_array.slice(head, 0, int.min(64, bit_array.byte_size(head)))
        |> result.unwrap(<<>>)
      find(header, <<"webm":utf8>>) |> result.replace(Webm)
    }
    _ ->
      case mp3_frame(head) || tagged_mp3(head) {
        True -> Ok(Mp3)
        False -> sniff_svg(head)
      }
  }
}

/// ID3's tag can be far larger than the media sniff prefix, for example
/// when it carries album art. Return the byte where the audio must begin;
/// the upload validates the actual frame at that offset as it goes by.
pub fn mp3_offset(head: BitArray) -> Result(Int, Nil) {
  case head {
    <<
      "ID3":utf8,
      version,
      revision,
      flags,
      0:size(1),
      a:size(7),
      0:size(1),
      b:size(7),
      0:size(1),
      c:size(7),
      0:size(1),
      d:size(7),
      _:bits,
    >>
      if version >= 2 && version <= 4 && revision != 255
    -> {
      let length = a * 2_097_152 + b * 16_384 + c * 128 + d
      let footer = case version == 4 && int.bitwise_and(flags, 16) != 0 {
        True -> 10
        False -> 0
      }
      Ok(10 + length + footer)
    }
    _ -> Error(Nil)
  }
}

/// MPEG Layer III sync and non-reserved frame settings (ISO/IEC 11172-3).
/// Unlike an ID3 signature, these bits describe actual audio data.
pub fn mp3_frame(bytes: BitArray) -> Bool {
  case bytes {
    <<
      2047:size(11),
      version:size(2),
      1:size(2),
      _:size(1),
      rate:size(4),
      sampling:size(2),
      _:size(6),
      emphasis:size(2),
      _:bits,
    >>
      if version != 1 && rate > 0 && rate < 15 && sampling != 3 && emphasis != 2
    -> True
    _ -> False
  }
}

fn tagged_mp3(bytes: BitArray) -> Bool {
  case mp3_offset(bytes) {
    Ok(at) ->
      bit_array.slice(bytes, at, 4)
      |> result.map(mp3_frame)
      |> result.unwrap(False)
    Error(_) -> False
  }
}

fn has_brand(brands: BitArray, wanted: BitArray) -> Bool {
  case brands {
    <<brand:bytes-size(4), rest:bits>> ->
      brand == wanted || has_brand(rest, wanted)
    _ -> False
  }
}

/// SVG is text: an `<svg` element first, after at most an XML declaration,
/// a doctype and comments.
fn sniff_svg(head: BitArray) -> Result(Kind, Nil) {
  let size = int.min(4096, bit_array.byte_size(head))
  let start = bit_array.slice(head, 0, size) |> result.unwrap(<<>>)
  use at <- result.try(find(start, <<"<svg":utf8>>))
  let before = bit_array.slice(start, 0, at) |> result.unwrap(<<>>)
  case svg_preamble(before) {
    True -> Ok(Svg)
    False -> Error(Nil)
  }
}

/// Only whitespace, a BOM, `<?...?>`, `<!...>` before the root element.
fn svg_preamble(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<0xEF, 0xBB, 0xBF, rest:bits>> -> svg_preamble(rest)
    <<c, rest:bits>> if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D ->
      svg_preamble(rest)
    <<"<?":utf8, rest:bits>> | <<"<!":utf8, rest:bits>> ->
      case find(rest, <<">":utf8>>) {
        Ok(at) ->
          svg_preamble(
            bit_array.slice(rest, at + 1, bit_array.byte_size(rest) - at - 1)
            |> result.unwrap(<<>>),
          )
        Error(_) -> False
      }
    _ -> False
  }
}

/// `#(width, height)` in pixels of a PNG, JPEG, GIF, WebP or AVIF, read from
/// the headers in `head`; `None` when they are not all there or for a kind
/// that has no such header.  A JPEG's EXIF rotation is not applied.
pub fn dimensions(kind: Kind, head: BitArray) -> Option(#(Int, Int)) {
  let found = case kind, head {
    Png, <<_:bytes-size(12), "IHDR":utf8, w:size(32), h:size(32), _:bits>> ->
      Some(#(w, h))
    Gif, <<_:bytes-size(6), w:little-size(16), h:little-size(16), _:bits>> ->
      Some(#(w, h))
    Jpeg, <<0xFF, 0xD8, rest:bits>> -> jpeg_frame(rest)
    Webp, <<_:bytes-size(12), chunk:bits>> -> webp(chunk)
    Avif, _ ->
      // The image spatial extents property: box type, version and flags, then
      // width and height.
      case find(head, <<"ispe":utf8>>) {
        Ok(at) ->
          case head {
            <<_:bytes-size(at), _:size(64), w:size(32), h:size(32), _:bits>> ->
              Some(#(w, h))
            _ -> None
          }
        Error(_) -> None
      }
    _, _ -> None
  }
  case found {
    Some(#(w, h)) if w > 0 && h > 0 -> found
    _ -> None
  }
}

/// Walk the JPEG segments to the start-of-frame, which holds the size.
fn jpeg_frame(bytes: BitArray) -> Option(#(Int, Int)) {
  case bytes {
    // Fill bytes before a marker.
    <<0xFF, 0xFF, rest:bits>> -> jpeg_frame(<<0xFF, rest:bits>>)
    // SOF0..SOF15, except DHT (C4), JPG (C8) and DAC (CC).
    <<
      0xFF,
      marker,
      _length:size(16),
      _precision,
      h:size(16),
      w:size(16),
      _:bits,
    >>
      if marker >= 0xC0
      && marker <= 0xCF
      && marker != 0xC4
      && marker != 0xC8
      && marker != 0xCC
    -> Some(#(w, h))
    // Markers that stand alone: TEM, RSTn, SOI.
    <<0xFF, marker, rest:bits>>
      if marker == 0x01 || { marker >= 0xD0 && marker <= 0xD8 }
    -> jpeg_frame(rest)
    <<0xFF, _marker, length:size(16), rest:bits>> if length >= 2 -> {
      let skip = length - 2
      case rest {
        <<_:bytes-size(skip), rest:bits>> -> jpeg_frame(rest)
        _ -> None
      }
    }
    _ -> None
  }
}

fn webp(chunk: BitArray) -> Option(#(Int, Int)) {
  case chunk {
    // Lossy: frame tag, start code, then 14-bit sizes.
    <<
      "VP8 ":utf8,
      _:size(32),
      _:size(24),
      0x9D,
      0x01,
      0x2A,
      w:little-size(16),
      h:little-size(16),
      _:bits,
    >> -> Some(#(int.bitwise_and(w, 0x3FFF), int.bitwise_and(h, 0x3FFF)))
    // Lossless: 14 bits of width - 1, 14 of height - 1, packed from the low bit.
    <<"VP8L":utf8, _:size(32), 0x2F, packed:little-size(32), _:bits>> ->
      Some(#(
        int.bitwise_and(packed, 0x3FFF) + 1,
        int.bitwise_and(int.bitwise_shift_right(packed, 14), 0x3FFF) + 1,
      ))
    // Extended: the canvas size.
    <<
      "VP8X":utf8,
      _:size(32),
      _:size(32),
      w:little-size(24),
      h:little-size(24),
      _:bits,
    >> -> Some(#(w + 1, h + 1))
    _ -> None
  }
}
