//// Adapter from media and share replies to the HTTP transport.

import gleam/bytes_tree
import gleam/http/response
import gleam/list
import gleam/result
import kozo/http/transport
import kozo/media/asset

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
