//// Keep Kozo's storage metadata and millisecond timestamps at the boundary.

import gleam/list
import gleam/option.{type Option}
import gleam/result
import s3_xml as codec
import utc_time

pub type Object {
  Object(key: String, size: Int, mtime_ms: Int)
}

/// One page of `ListObjectsV2`.
pub type ListPage {
  ListPage(
    contents: List(Object),
    /// `CommonPrefixes`, with their trailing delimiter.
    prefixes: List(String),
    truncated: Bool,
    next_token: Option(String),
  )
}

pub fn parse_list(xml: String) -> Result(ListPage, String) {
  use page <- result.map(codec.parse_list_v2(xml))
  let contents =
    list.map(page.contents, fn(o) { Object(o.key, o.size, o.last_modified_ms) })
  ListPage(contents, page.prefixes, page.is_truncated, page.next_token)
}

pub fn upload_id(xml: String) -> Result(String, String) {
  codec.parse_upload_id(xml)
}

pub fn error(xml: String) -> #(String, String) {
  codec.parse_error(xml)
}

pub fn complete_body(etags: List(String)) -> String {
  etags
  |> list.index_map(fn(etag, i) { codec.CompletedPart(i + 1, etag) })
  |> codec.complete_multipart_body
}

pub fn first(xml: String, tag: String) -> Result(String, Nil) {
  codec.first_tag(xml, tag)
}

pub fn decode_entities(text: String) -> String {
  codec.decode_entities(text)
}

pub fn escape(text: String) -> String {
  codec.escape(text)
}

pub fn iso8601_ms(text: String) -> Result(Int, Nil) {
  utc_time.parse_rfc3339(text)
}

pub fn http_date_ms(text: String) -> Result(Int, Nil) {
  utc_time.parse_http_date(text) |> result.map(fn(seconds) { seconds * 1000 })
}
