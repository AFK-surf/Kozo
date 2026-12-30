//// Sniffing, header sizes, content-addressed storage, Range answers and
//// `asset.import_url`.

import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/doc/service
import kozo/http/mist_adapter
import kozo/http/transport
import kozo/media/asset.{Bytes, From, Reply, Suffix, Whole}
import kozo/media/http as media_http
import kozo/media/sniff
import kozo/media_fixtures as fx
import kozo/mem_storage
import mist

pub fn kinds_come_from_the_first_bytes_test() {
  let cases = [
    #(fx.decode(fx.png_37x21), Ok(sniff.Png)),
    #(fx.decode(fx.jpeg_301x127), Ok(sniff.Jpeg)),
    #(fx.decode(fx.gif_5x9), Ok(sniff.Gif)),
    #(fx.decode(fx.webp_lossy_33x17), Ok(sniff.Webp)),
    #(fx.decode(fx.avif_48x32), Ok(sniff.Avif)),
    #(
      <<24:size(32), "ftypisom":utf8, 512:size(32), "isomiso2":utf8>>,
      Ok(sniff.Mp4),
    ),
    #(<<20:size(32), "ftypmp42":utf8, 0:size(32), "mp42":utf8>>, Ok(sniff.Mp4)),
    #(<<20:size(32), "ftypqt  ":utf8, 0:size(32), "qt  ":utf8>>, Ok(sniff.Mov)),
    #(
      <<24:size(32), "ftypM4A ":utf8, 0:size(32), "M4A mp42":utf8>>,
      Ok(sniff.M4a),
    ),
    // AVIF by a compatible brand.
    #(
      <<24:size(32), "ftypmif1":utf8, 0:size(32), "mif1avif":utf8>>,
      Ok(sniff.Avif),
    ),
    #(
      <<0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x82, 0x84, "webm":utf8>>,
      Ok(sniff.Webm),
    ),
    #(<<"<svg xmlns=\"http://www.w3.org/2000/svg\"/>":utf8>>, Ok(sniff.Svg)),
    #(<<"<?xml version=\"1.0\"?>\n<!-- c -->\n<svg/>":utf8>>, Ok(sniff.Svg)),
    // Not media, whatever it is called.
    #(<<"<html><svg/></html>":utf8>>, Error(Nil)),
    #(<<"<script>alert(1)</script><svg/>":utf8>>, Error(Nil)),
    #(<<"GIF89":utf8>>, Error(Nil)),
    #(<<24:size(32), "ftypheic":utf8, 0:size(32), "mif1heic":utf8>>, Error(Nil)),
    #(
      <<0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x82, 0x88, "matroska":utf8>>,
      Error(Nil),
    ),
    #(<<"%PDF-1.7":utf8>>, Error(Nil)),
    #(<<>>, Error(Nil)),
  ]
  use #(bytes, expected) <- list.each(cases)
  assert sniff.sniff(bytes) == expected
}

pub fn image_sizes_come_from_the_headers_test() {
  let cases = [
    #(sniff.Png, fx.png_37x21, #(37, 21)),
    // A long EXIF segment sits before the frame header.
    #(sniff.Jpeg, fx.jpeg_301x127, #(301, 127)),
    #(sniff.Jpeg, fx.jpeg_progressive_64x48, #(64, 48)),
    #(sniff.Gif, fx.gif_5x9, #(5, 9)),
    #(sniff.Webp, fx.webp_lossy_33x17, #(33, 17)),
    #(sniff.Webp, fx.webp_lossless_29x41, #(29, 41)),
    #(sniff.Webp, fx.webp_extended_50x30, #(50, 30)),
    #(sniff.Avif, fx.avif_48x32, #(48, 32)),
  ]
  use #(kind, base64, size) <- list.each(cases)
  let bytes = fx.decode(base64)
  assert sniff.sniff(bytes) == Ok(kind)
  assert sniff.dimensions(kind, bytes) == Some(size)
  // A header cut short is no size, never a crash.
  let assert Ok(cut) = bit_array.slice(bytes, 0, 8)
  assert sniff.dimensions(kind, cut) == None
}

pub fn extensions_map_to_kinds_test() {
  use kind <- list.each(sniff.kinds)
  assert sniff.of_ext(sniff.ext(kind)) == Ok(kind)
  assert sniff.of_ext(string.uppercase(sniff.ext(kind))) == Ok(kind)
  assert sniff.of_ext("html") == Error(Nil)
  assert sniff.of_ext("jpeg") == Ok(sniff.Jpeg)
}

pub fn put_stores_by_content_and_ignores_the_name_test() {
  let #(tree, storage) = mem_storage.new()
  let png = fx.decode(fx.png_37x21)
  let assert Ok(stored) = asset.put(storage, png)
  let hash = service.rev_of(png)
  assert stored
    == asset.Asset(hash, "png", "image/png", 113, Some(37), Some(21))
  let at = "assets/" <> string.slice(hash, 0, 2) <> "/" <> hash <> ".png"
  assert asset.path_of(hash, "png") == at
  assert storage.read_all(at) == Ok(png)
  assert asset.markdown(stored, "图") == "![图](" <> at <> ")"
  // The same bytes again: found, not written.
  let writes = mem_storage.writes(tree)
  assert asset.put(storage, png) == Ok(stored)
  assert mem_storage.writes(tree) == writes
  assert asset.ext_of(storage, hash) == Ok("png")
  assert asset.describe(storage, hash, "png") == Ok(stored)
  assert asset.describe(storage, hash, "gif") == Error(asset.NotFound)
  assert asset.ext_of(storage, string.repeat("0", 64)) == Error(asset.NotFound)
  assert asset.ext_of(storage, "../../etc") == Error(asset.NotFound)

  assert asset.put(storage, <<>>) == Error(asset.Empty)
  assert asset.put(storage, <<"<html>":utf8>>) == Error(asset.Unsupported)
  let video = <<
    24:size(32),
    "ftypisom":utf8,
    512:size(32),
    "isomiso2":utf8,
    0:size(800),
  >>
  let assert Ok(v) = asset.put(storage, video)
  assert v.ext == "mp4" && v.mime == "video/mp4" && v.width == None
}

pub fn range_headers_test() {
  assert asset.parse_range("bytes=0-") == From(0, None)
  assert asset.parse_range("bytes=5-9") == From(5, Some(9))
  assert asset.parse_range(" bytes=-3 ") == Suffix(3)
  // Anything else is answered with the whole file.
  assert asset.parse_range("bytes=9-5") == Whole
  assert asset.parse_range("bytes=0-1,4-5") == Whole
  assert asset.parse_range("bytes=a-b") == Whole
  assert asset.parse_range("bytes=-") == Whole
  assert asset.parse_range("items=0-1") == Whole
  assert asset.parse_range("bytes=+1-2") == Whole

  assert asset.resolve_range(From(0, None), 10) == Ok(#(0, 10))
  assert asset.resolve_range(From(9, None), 10) == Ok(#(9, 1))
  assert asset.resolve_range(From(2, Some(4)), 10) == Ok(#(2, 3))
  assert asset.resolve_range(From(2, Some(99)), 10) == Ok(#(2, 8))
  assert asset.resolve_range(From(10, None), 10) == Error(Nil)
  assert asset.resolve_range(From(0, None), 0) == Error(Nil)
  assert asset.resolve_range(Suffix(3), 10) == Ok(#(7, 3))
  assert asset.resolve_range(Suffix(30), 10) == Ok(#(0, 10))
  assert asset.resolve_range(Suffix(0), 10) == Error(Nil)
  // One answer never carries more than max_range_bytes.
  let big = asset.max_range_bytes * 3
  assert asset.resolve_range(From(5, None), big)
    == Ok(#(5, asset.max_range_bytes))
  assert asset.resolve_range(Suffix(big), big)
    == Ok(#(0, asset.max_range_bytes))
}

fn header(reply: asset.Reply, name: String) -> Result(String, Nil) {
  list.key_find(reply.headers, name)
}

pub fn serve_answers_200_206_304_416_404_test() {
  let #(_, storage) = mem_storage.new()
  let bytes = <<
    24:size(32),
    "ftypisom":utf8,
    512:size(32),
    "isomiso2":utf8,
    "0123456789":utf8,
  >>
  let size = bit_array.byte_size(bytes)
  assert size == 34
  let assert Ok(a) = asset.put(storage, bytes)
  let get = fn(range, etag) { asset.serve(storage, a.hash, a.ext, range, etag) }

  let whole = get(None, None)
  assert whole.status == 200 && whole.body == Bytes(bytes)
  assert header(whole, "content-type") == Ok("video/mp4")
  assert header(whole, "accept-ranges") == Ok("bytes")
  assert header(whole, "etag") == Ok("\"" <> a.hash <> "\"")
  assert header(whole, "cache-control")
    == Ok("public, max-age=31536000, immutable")
  assert header(whole, "x-content-type-options") == Ok("nosniff")
  assert header(whole, "content-range") == Error(Nil)

  let part = get(Some("bytes=24-27"), None)
  assert part.status == 206 && part.body == Bytes(<<"0123":utf8>>)
  assert header(part, "content-range") == Ok("bytes 24-27/34")
  assert header(part, "etag") == Ok("\"" <> a.hash <> "\"")
  // The first and the last byte, an open end, a suffix, an end past the file.
  let assert Reply(206, _, Bytes(<<0>>)) = get(Some("bytes=0-0"), None)
  let last = get(Some("bytes=33-33"), None)
  assert last.body == Bytes(<<"9":utf8>>)
  assert header(last, "content-range") == Ok("bytes 33-33/34")
  let open = get(Some("bytes=30-"), None)
  assert open.body == Bytes(<<"6789":utf8>>)
  assert header(open, "content-range") == Ok("bytes 30-33/34")
  let suffix = get(Some("bytes=-2"), None)
  assert suffix.body == Bytes(<<"89":utf8>>)
  assert header(suffix, "content-range") == Ok("bytes 32-33/34")
  let over = get(Some("bytes=30-999"), None)
  assert over.status == 206 && over.body == Bytes(<<"6789":utf8>>)
  assert header(get(Some("bytes=0-"), None), "content-range")
    == Ok("bytes 0-33/34")

  let past = get(Some("bytes=34-"), None)
  assert past.status == 416 && past.body == Bytes(<<>>)
  assert header(past, "content-range") == Ok("bytes */34")
  // A malformed or multi-part Range is ignored.
  assert get(Some("bytes=5-1"), None).status == 200
  assert get(Some("bytes=0-1,3-4"), None).status == 200

  let cached = get(None, Some("\"" <> a.hash <> "\""))
  assert cached.status == 304 && cached.body == Bytes(<<>>)
  assert get(Some("bytes=0-1"), Some("W/\"" <> a.hash <> "\", \"x\"")).status
    == 304
  assert get(None, Some("\"other\"")).status == 200

  assert asset.serve(storage, a.hash, "png", None, None).status == 404
  assert asset.serve(storage, string.repeat("0", 64), "mp4", None, None).status
    == 404
  assert asset.serve(storage, "../../../etc/passwd", "mp4", None, None).status
    == 404
}

pub fn an_svg_is_served_inert_and_nothing_as_html_test() {
  let #(tree, storage) = mem_storage.new()
  let svg = <<
    "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>":utf8,
  >>
  let assert Ok(a) = asset.put(storage, svg)
  assert a.ext == "svg"
  let reply = asset.serve(storage, a.hash, "svg", None, None)
  assert header(reply, "content-type") == Ok("image/svg+xml")
  assert header(reply, "content-security-policy")
    == Ok("sandbox; default-src 'none'")
  assert header(reply, "x-content-type-options") == Ok("nosniff")
  // A file put into assets/ by hand under an extension Kozo does not know.
  let hash = service.rev_of(<<"<html>":utf8>>)
  mem_storage.plant(tree, asset.path_of(hash, "html"), "<html>")
  let reply = asset.serve(storage, hash, "html", None, None)
  assert reply.status == 200
  assert header(reply, "content-type") == Ok("application/octet-stream")
  assert header(reply, "x-content-type-options") == Ok("nosniff")
}

// --- streamed uploads ----------------------------------------------------------

/// An MP4 header followed by `size` patterned bytes.
fn video(megabytes: Int) -> BitArray {
  let block = <<0:size(8192), 1:size(8192), 2:size(8192), 3:size(8192)>>
  let megabyte = bit_array.concat(list.repeat(block, 256))
  bit_array.concat([
    <<24:size(32), "ftypisom":utf8, 512:size(32), "isomiso2":utf8>>,
    ..list.repeat(megabyte, megabytes)
  ])
}

fn pieces(bytes: BitArray, size: Int) -> List(BitArray) {
  case bit_array.byte_size(bytes) <= size {
    True -> [bytes]
    False -> {
      let assert Ok(first) = bit_array.slice(bytes, 0, size)
      let assert Ok(rest) =
        bit_array.slice(bytes, size, bit_array.byte_size(bytes) - size)
      [first, ..pieces(rest, size)]
    }
  }
}

pub fn an_upload_is_hashed_and_sniffed_piece_by_piece_test() {
  let #(tree, storage) = mem_storage.new()
  let jpeg = fx.decode(fx.jpeg_301x127)
  // Fed 100 bytes at a time: the kind and the size are found all the same.
  let assert Ok(upload) = asset.begin(storage, 10_000)
  let assert Ok(upload) = list.try_fold(pieces(jpeg, 100), upload, asset.feed)
  assert mem_storage.temps(tree) == 1
  let assert Ok(stored) = asset.finish(upload)
  assert stored
    == asset.Asset(
      service.rev_of(jpeg),
      "jpg",
      "image/jpeg",
      bit_array.byte_size(jpeg),
      Some(301),
      Some(127),
    )
  assert storage.read_all(asset.path_of(stored.hash, "jpg")) == Ok(jpeg)
  assert mem_storage.temps(tree) == 0 && mem_storage.largest_chunk(tree) == 100

  // Refused as soon as it is known, with nothing left behind.
  let assert Ok(upload) = asset.begin(storage, 10_000)
  let assert Ok(upload) = asset.feed(upload, <<"<html>":utf8>>)
  let assert Error(asset.Unsupported) = asset.feed(upload, <<0:size(40_000)>>)
  let assert Ok(upload) = asset.begin(storage, 1000)
  let assert Error(asset.TooLarge(1000)) = asset.feed(upload, jpeg)
  let assert Ok(upload) = asset.begin(storage, 1000)
  let assert Error(asset.Empty) = asset.finish(upload)
  let assert Ok(upload) = asset.begin(storage, 1000)
  let assert Ok(upload) = asset.feed(upload, <<"short text":utf8>>)
  let assert Error(asset.Unsupported) = asset.finish(upload)
  let assert Ok(upload) = asset.begin(storage, 1000)
  asset.cancel(upload)
  assert mem_storage.temps(tree) == 0
  let assert Ok([_]) = storage.list("assets")
}

@external(erlang, "kozo_media_test_ffi", "http")
fn http_call(
  method: http.Method,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> #(Int, List(#(String, String)), BitArray)

/// Uploads and downloads over a real socket, through the handlers.
pub fn media_streams_both_ways_over_http_test() {
  let #(tree, storage) = mem_storage.new()
  let port_inbox = process.new_subject()
  let assert Ok(_) =
    mist.new(
      mist_adapter.handler(fn(req) {
        case req.method, request.path_segments(req) {
          http.Put, ["assets"] -> media_http.upload(req, storage, 12_000_000)
          http.Get, ["assets", name] -> media_http.download(req, storage, name)
          _, _ ->
            response.new(404)
            |> response.set_body(transport.Bytes(bytes_tree.new()))
        }
      }),
    )
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(port_inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(port_inbox, 2000)
  let base = "http://127.0.0.1:" <> int.to_string(port) <> "/assets"

  // 10 MiB up: it reaches storage in pieces of at most 1 MiB.
  let movie = video(10)
  let hash = service.rev_of(movie)
  let #(status, _, body) = http_call(http.Put, base, [], movie)
  assert status == 201
  let assert Ok(text) = bit_array.to_string(body)
  assert string.contains(text, "\"hash\":\"" <> hash <> "\"")
  assert string.contains(text, "\"ext\":\"mp4\"")
  assert string.contains(text, "\"mime\":\"video/mp4\"")
  assert string.contains(
    text,
    "\"markdown\":\"![](" <> asset.path_of(hash, "mp4") <> ")\"",
  )
  assert mem_storage.largest_chunk(tree) <= media_http.upload_read_bytes
  assert mem_storage.temps(tree) == 0
  let assert Ok(stat) = storage.stat(asset.path_of(hash, "mp4"))
  assert stat.size == bit_array.byte_size(movie)

  // The whole of it back without Range: sent in pieces, byte for byte.
  let #(status, headers, body) =
    http_call(http.Get, base <> "/" <> hash, [], <<>>)
  assert status == 200
  let assert asset.Stored(read:, size:) =
    asset.serve(storage, hash, "mp4", None, None).body
  let assert Ok(piece) = read(24, 10)
  assert size == stat.size && Ok(piece) == bit_array.slice(movie, 24, 10)
  assert list.key_find(headers, "content-type") == Ok("video/mp4")
  assert list.key_find(headers, "accept-ranges") == Ok("bytes")
  assert service.rev_of(body) == hash
  // A range, by hash with and without the extension.
  let #(status, headers, body) =
    http_call(
      http.Get,
      base <> "/" <> hash <> ".mp4",
      [#("range", "bytes=24-33")],
      <<>>,
    )
  assert status == 206
  assert list.key_find(headers, "content-range")
    == Ok("bytes 24-33/" <> int.to_string(stat.size))
  assert bit_array.slice(movie, 24, 10) == Ok(body)
  // An open range is cut to what one answer may hold.
  let #(status, headers, body) =
    http_call(http.Get, base <> "/" <> hash, [#("range", "bytes=0-")], <<>>)
  assert status == 206 && bit_array.byte_size(body) == asset.max_range_bytes
  assert list.key_find(headers, "content-range")
    == Ok(
      "bytes 0-"
      <> int.to_string(asset.max_range_bytes - 1)
      <> "/"
      <> int.to_string(stat.size),
    )
  let #(status, _, _) =
    http_call(
      http.Get,
      base <> "/" <> hash,
      [#("if-none-match", "\"" <> hash <> "\"")],
      <<>>,
    )
  assert status == 304
  let #(status, _, _) =
    http_call(http.Get, base <> "/" <> string.repeat("0", 64), [], <<>>)
  assert status == 404

  // Refusals: not media, too large (declared), nothing.
  let #(status, _, body) =
    http_call(http.Put, base, [], <<"<html>hello</html>":utf8>>)
  assert status == 415
  let assert Ok(text) = bit_array.to_string(body)
  assert string.contains(text, "\"code\":\"unsupported_media\"")
  // Declared too large: answered before the body is sent at all.
  let socket =
    raw_open(
      port,
      "PUT /assets HTTP/1.1\r\nhost: localhost\r\ncontent-length: 12000001\r\n\r\n",
    )
  let assert Ok(answer) = raw_read_until(socket, "\r\n\r\n", 2000)
  assert string.starts_with(answer, "HTTP/1.1 413")
  assert string.contains(string.lowercase(answer), "connection: close")
  raw_close(socket)
  let #(status, _, _) = http_call(http.Put, base, [], <<>>)
  assert status == 400
  assert mem_storage.temps(tree) == 0
  // A small image the usual way.
  let png = fx.decode(fx.png_37x21)
  let #(status, _, body) = http_call(http.Put, base, [], png)
  assert status == 201
  let assert Ok(text) = bit_array.to_string(body)
  assert string.contains(text, "\"width\":37,\"height\":21")
  let #(_, headers, body) =
    http_call(http.Get, base <> "/" <> service.rev_of(png), [], <<>>)
  assert body == png
  assert list.key_find(headers, "content-length") == Ok("113")
}

type Socket

@external(erlang, "kozo_events_test_ffi", "open")
fn raw_open(port: Int, request: String) -> Socket

@external(erlang, "kozo_events_test_ffi", "read_until")
fn raw_read_until(
  socket: Socket,
  marker: String,
  timeout_ms: Int,
) -> Result(String, String)

@external(erlang, "kozo_events_test_ffi", "close")
fn raw_close(socket: Socket) -> Nil
