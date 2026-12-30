//// Media over HTTP, streamed both ways so that neither an upload nor a
//// download is ever held in memory whole (the transport, `kozo/http/transport`,
//// carries the pieces).

import gleam/bytes_tree
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/http/transport.{type In, type Out, type Reader}
import kozo/media/asset.{type Asset, type MediaError, type Reply}
import kozo/storage/port.{type Storage}

/// How much of an upload's body is asked for at a time (what the storage is fed
/// at once).
pub const upload_read_bytes = 1_048_576

/// Answer with `reply`.  A `Stored` body goes out in pieces read with
/// `read_range`, each one sent before the next is read.
pub fn send(reply: asset.Reply) -> transport.Reply {
  let start =
    list.fold(reply.headers, response.new(reply.status), fn(resp, header) {
      response.set_header(resp, header.0, header.1)
    })
  case reply.body {
    asset.Bytes(bytes) ->
      response.set_body(
        start,
        transport.Bytes(bytes_tree.from_bit_array(bytes)),
      )
    asset.Stored(read:, size:) ->
      response.set_body(
        start,
        transport.Pieces(size:, read: fn(offset, length) {
          read(offset, length) |> result.replace_error(Nil)
        }),
      )
  }
}

pub type UploadError {
  Media(MediaError)
  /// The body could not be read from the connection.
  BadBody
}

/// Store the request body as an asset, reading it piece by piece: memory use
/// does not grow with the upload.
pub fn receive(
  req: In,
  storage: Storage,
  max_bytes: Int,
) -> Result(Asset, UploadError) {
  let declared =
    request.get_header(req, "content-length") |> result.try(int.parse)
  case declared {
    // Said to be too large: refused before a byte is read.
    Ok(length) if length > max_bytes -> Error(Media(asset.TooLarge(max_bytes)))
    _ -> {
      use upload <- result.try(
        asset.begin(storage, max_bytes) |> result.map_error(Media),
      )
      pump(req.body, upload)
    }
  }
}

fn pump(consume: Reader, upload: asset.Upload) -> Result(Asset, UploadError) {
  case consume(upload_read_bytes) {
    Error(_) -> {
      asset.cancel(upload)
      Error(BadBody)
    }
    Ok(transport.Done) -> asset.finish(upload) |> result.map_error(Media)
    Ok(transport.Chunk(data:, next: consume)) ->
      case asset.feed(upload, data) {
        Ok(upload) -> pump(consume, upload)
        Error(e) -> Error(Media(e))
      }
  }
}

pub fn asset_json(found: Asset) -> Json {
  json.object([
    #("hash", json.string(found.hash)),
    #("ext", json.string(found.ext)),
    #("path", json.string(asset.path_of(found.hash, found.ext))),
    #("mime", json.string(found.mime)),
    #("size", json.int(found.size)),
    #("width", json.nullable(found.width, json.int)),
    #("height", json.nullable(found.height, json.int)),
    #("markdown", json.string(asset.markdown(found, ""))),
  ])
}

/// `PUT` of raw bytes: `201` with the asset as JSON, or why not.
pub fn upload(req: In, storage: Storage, max_bytes: Int) -> transport.Reply {
  case receive(req, storage, max_bytes) {
    Ok(found) -> json_response(201, asset_json(found))
    Error(error) -> {
      let #(status, code, message) = case error {
        BadBody -> #(400, "bad_body", "the request body could not be read")
        Media(asset.Unsupported) -> #(
          415,
          "unsupported_media",
          "not a PNG, JPEG, GIF, WebP, AVIF, SVG, MP4, WebM, MOV, MP3 or M4A file",
        )
        Media(asset.Empty) -> #(400, "empty", "the request has no body")
        Media(asset.HashMismatch) -> #(422, "hash_mismatch", "SHA-256 mismatch")
        Media(asset.TooLarge(limit)) -> #(
          413,
          "too_large",
          "larger than " <> int.to_string(limit) <> " bytes",
        )
        Media(asset.NotFound) -> #(404, "not_found", "not found")
        Media(asset.Storage(e)) -> #(502, "storage", string.inspect(e))
      }
      // What is left of the body was not read: this connection is done.
      problem(status, code, message)
      |> response.set_header("connection", "close")
    }
  }
}

/// `GET` of an asset named `<sha256>` or `<sha256>.<ext>`, honouring `Range`
/// and `If-None-Match`.
pub fn download(req: In, storage: Storage, name: String) -> transport.Reply {
  let reply = case string.split_once(name, ".") {
    Ok(#(hash, ext)) -> serve(req, storage, hash, ext)
    Error(_) ->
      case asset.ext_of(storage, name) {
        Ok(ext) -> serve(req, storage, name, ext)
        Error(_) -> asset.not_found()
      }
  }
  send(reply)
}

fn serve(req: In, storage: Storage, hash: String, ext: String) -> Reply {
  asset.serve(
    storage,
    hash:,
    ext:,
    range: header(req, "range"),
    if_none_match: header(req, "if-none-match"),
  )
}

pub fn header(req: Request(body), name: String) -> Option(String) {
  case request.get_header(req, name) {
    Ok(value) -> Some(value)
    Error(_) -> None
  }
}

pub fn json_response(status: Int, body: Json) -> Response(Out) {
  response.new(status)
  |> response.set_header("content-type", "application/json; charset=utf-8")
  |> response.set_body(
    transport.Bytes(bytes_tree.from_string(json.to_string(body))),
  )
}

pub fn problem(status: Int, code: String, message: String) -> Response(Out) {
  json_response(
    status,
    json.object([
      #("code", json.string(code)),
      #("message", json.string(message)),
    ]),
  )
}
