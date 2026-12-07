//// The few S3 XML answers `kozo/storage/s3` reads (`ListObjectsV2`,
//// `InitiateMultipartUpload`, errors) and the dates S3 writes, in plain
//// Gleam: these documents are flat, their elements have no attributes and
//// never nest in themselves, so finding `<Tag>…</Tag>` and decoding the
//// standard entities is all the parsing they need.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/storage/s3_sigv4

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
  use contents <- result.try(
    blocks(xml, "Contents")
    |> list.try_map(fn(block) {
      use key <- result.try(required(block, "Key"))
      let size = first(block, "Size") |> result.try(int.parse)
      let mtime =
        first(block, "LastModified")
        |> result.try(iso8601_ms)
        |> result.unwrap(0)
      case size {
        Ok(size) -> Ok(Object(key:, size:, mtime_ms: mtime))
        Error(_) -> Error("ListObjectsV2: bad <Size> of " <> key)
      }
    }),
  )
  let prefixes =
    blocks(xml, "CommonPrefixes")
    |> list.filter_map(fn(block) { first(block, "Prefix") })
  let truncated = first(xml, "IsTruncated") == Ok("true")
  let next_token = case first(xml, "NextContinuationToken") {
    Ok("") | Error(_) -> None
    Ok(token) -> Some(token)
  }
  case truncated, next_token, string.contains(xml, "<ListBucketResult") {
    _, _, False ->
      Error("not a ListBucketResult: " <> string.slice(xml, 0, 200))
    True, None, _ ->
      Error("ListObjectsV2: truncated without a continuation token")
    _, _, True -> Ok(ListPage(contents:, prefixes:, truncated:, next_token:))
  }
}

/// The `UploadId` of `InitiateMultipartUploadResult`.
pub fn upload_id(xml: String) -> Result(String, String) {
  required(xml, "UploadId")
}

/// `Code` and `Message` of an S3 error document (empty when absent).
pub fn error(xml: String) -> #(String, String) {
  #(
    first(xml, "Code") |> result.unwrap(""),
    first(xml, "Message") |> result.unwrap(""),
  )
}

/// The body of `CompleteMultipartUpload`.
pub fn complete_body(etags: List(String)) -> String {
  "<CompleteMultipartUpload>"
  <> {
    etags
    |> list.index_map(fn(etag, i) {
      "<Part><PartNumber>"
      <> int.to_string(i + 1)
      <> "</PartNumber><ETag>"
      <> escape(etag)
      <> "</ETag></Part>"
    })
    |> string.concat
  }
  <> "</CompleteMultipartUpload>"
}

// --- elements ----------------------------------------------------------------

/// The raw inner text of every `<tag>…</tag>`.
fn blocks(xml: String, tag: String) -> List(String) {
  case string.split(xml, "<" <> tag <> ">") {
    [] | [_] -> []
    [_, ..rest] ->
      list.map(rest, fn(piece) {
        case string.split_once(piece, "</" <> tag <> ">") {
          Ok(#(inner, _)) -> inner
          Error(_) -> piece
        }
      })
  }
}

/// The decoded text of the first `<tag>…</tag>` (or `<tag/>`, empty).
pub fn first(xml: String, tag: String) -> Result(String, Nil) {
  case blocks(xml, tag) {
    [inner, ..] -> Ok(decode_entities(inner))
    [] ->
      case string.contains(xml, "<" <> tag <> "/>") {
        True -> Ok("")
        False -> Error(Nil)
      }
  }
}

fn required(xml: String, tag: String) -> Result(String, String) {
  first(xml, tag) |> result.replace_error("missing <" <> tag <> ">")
}

// --- entities ----------------------------------------------------------------

/// `&amp; &lt; &gt; &quot; &apos;` and numeric `&#…;` / `&#x…;` references.
pub fn decode_entities(text: String) -> String {
  case string.split(text, "&") {
    [] -> ""
    [plain] -> plain
    [head, ..rest] ->
      list.fold(rest, [head], fn(acc, piece) { [entity(piece), ..acc] })
      |> list.reverse
      |> string.concat
  }
}

/// `piece` follows an `&`: its reference, decoded, and the text after it.
fn entity(piece: String) -> String {
  case string.split_once(piece, ";") {
    Error(_) -> "&" <> piece
    Ok(#(name, rest)) ->
      case reference(name) {
        Ok(text) -> text <> rest
        Error(_) -> "&" <> piece
      }
  }
}

fn reference(name: String) -> Result(String, Nil) {
  case name {
    "amp" -> Ok("&")
    "lt" -> Ok("<")
    "gt" -> Ok(">")
    "quot" -> Ok("\"")
    "apos" -> Ok("'")
    "#x" <> hex | "#X" <> hex -> int.base_parse(hex, 16) |> result.try(char)
    "#" <> dec -> int.parse(dec) |> result.try(char)
    _ -> Error(Nil)
  }
}

fn char(code: Int) -> Result(String, Nil) {
  string.utf_codepoint(code)
  |> result.map(fn(c) { string.from_utf_codepoints([c]) })
}

/// Text made safe inside an element.
pub fn escape(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
  |> string.replace("\"", "&quot;")
  |> string.replace("'", "&apos;")
}

// --- dates -------------------------------------------------------------------

/// `2009-10-12T17:50:30.000Z` (ListObjectsV2 `LastModified`) in Unix ms.
pub fn iso8601_ms(text: String) -> Result(Int, Nil) {
  case string.split_once(text, "T") {
    Ok(#(date, time)) -> {
      use #(y, mo, d) <- result.try(case string.split(date, "-") {
        [y, mo, d] -> ints3(y, mo, d)
        _ -> Error(Nil)
      })
      let time = string.drop_end(time, 1)
      let #(hms, frac) = case string.split_once(time, ".") {
        Ok(#(hms, frac)) -> #(hms, frac)
        Error(_) -> #(time, "")
      }
      use #(h, mi, s) <- result.try(case string.split(hms, ":") {
        [h, mi, s] -> ints3(h, mi, s)
        _ -> Error(Nil)
      })
      let ms =
        string.pad_end(string.slice(frac, 0, 3), 3, "0")
        |> int.parse
        |> result.unwrap(0)
      Ok(unix_ms(y, mo, d, h, mi, s) + ms)
    }
    Error(_) -> Error(Nil)
  }
}

/// An HTTP date (RFC 7231 IMF-fixdate, `Sun, 06 Nov 1994 08:49:37 GMT`,
/// the `Last-Modified` header) in Unix ms.
pub fn http_date_ms(text: String) -> Result(Int, Nil) {
  case string.split(string.trim(text), " ") {
    [_, d, mon, y, time, _] -> {
      use mo <- result.try(month(mon))
      use #(d, y, _) <- result.try(ints3(d, y, "0"))
      use #(h, mi, s) <- result.try(case string.split(time, ":") {
        [h, mi, s] -> ints3(h, mi, s)
        _ -> Error(Nil)
      })
      Ok(unix_ms(y, mo, d, h, mi, s))
    }
    _ -> Error(Nil)
  }
}

fn month(name: String) -> Result(Int, Nil) {
  [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
    "Dec",
  ]
  |> list.index_map(fn(m, i) { #(m, i + 1) })
  |> list.key_find(name)
}

fn ints3(a: String, b: String, c: String) -> Result(#(Int, Int, Int), Nil) {
  use a <- result.try(int.parse(a))
  use b <- result.try(int.parse(b))
  use c <- result.map(int.parse(c))
  #(a, b, c)
}

fn unix_ms(y: Int, mo: Int, d: Int, h: Int, mi: Int, s: Int) -> Int {
  { s3_sigv4.days_from_civil(y, mo, d) * 86_400 + h * 3600 + mi * 60 + s }
  * 1000
}
