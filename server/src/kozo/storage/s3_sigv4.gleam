//// AWS Signature Version 4 (the request signing S3, Cloudflare R2 and MinIO
//// accept), in Gleam on `:crypto` only.  `sign` turns a request into the
//// headers to send: the canonical request (RFC 3986 encoded path and query,
//// sorted lower-case headers, the payload's SHA-256), the string to sign
//// and the `Authorization` header from the derived signing key.

import gleam/bit_array
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string

pub type Credentials {
  Credentials(
    access_key_id: String,
    secret_access_key: String,
    /// Temporary credentials (STS): sent as `x-amz-security-token`, signed.
    session_token: Option(String),
  )
}

/// A request to sign.  `path` and `query` are not encoded yet.
pub type Request {
  Request(
    method: String,
    /// `host[:port]` exactly as the `Host` header carries it.
    host: String,
    path: String,
    query: List(#(String, String)),
    /// Headers besides `host`, `x-amz-date`, `x-amz-content-sha256` and
    /// `x-amz-security-token`, which `sign` adds; all of them are signed.
    headers: List(#(String, String)),
    /// Lower-case hex SHA-256 of the body (`payload_hash`).
    payload_hash: String,
  )
}

/// `20130524T000000Z`, the time of signing.
pub type AmzDate =
  String

/// The headers to send (all lower-case): the request's own plus `host`,
/// `x-amz-date`, `x-amz-content-sha256`, the session token if any and
/// `authorization`.
pub fn sign(
  r: Request,
  creds: Credentials,
  region: String,
  service: String,
  amz_date: AmzDate,
) -> List(#(String, String)) {
  let headers =
    [
      #("host", r.host),
      #("x-amz-date", amz_date),
      #("x-amz-content-sha256", r.payload_hash),
      ..list.map(r.headers, fn(h) { #(string.lowercase(h.0), h.1) })
    ]
    |> list.append(case creds.session_token {
      Some(token) -> [#("x-amz-security-token", token)]
      None -> []
    })
  let #(canonical, signed) =
    canonical_request(
      r.method,
      encode_path(r.path),
      r.query,
      headers,
      r.payload_hash,
    )
  let date = string.slice(amz_date, 0, 8)
  let scope = credential_scope(date, region, service)
  let signature =
    signature(
      string_to_sign(amz_date, scope, canonical),
      signing_key(creds.secret_access_key, date, region, service),
    )
  let authorization =
    "AWS4-HMAC-SHA256 Credential="
    <> creds.access_key_id
    <> "/"
    <> scope
    <> ", SignedHeaders="
    <> signed
    <> ", Signature="
    <> signature
  list.append(headers, [#("authorization", authorization)])
}

/// The canonical request and its `SignedHeaders`.  `canonical_uri` is
/// already encoded (`encode_path`); query keys and values are not.
pub fn canonical_request(
  method: String,
  canonical_uri: String,
  query: List(#(String, String)),
  headers: List(#(String, String)),
  payload_hash: String,
) -> #(String, String) {
  let headers =
    headers
    |> list.map(fn(h) { #(string.lowercase(h.0), trim_value(h.1)) })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let signed = headers |> list.map(fn(h) { h.0 }) |> string.join(";")
  let canonical_headers =
    headers |> list.map(fn(h) { h.0 <> ":" <> h.1 <> "\n" }) |> string.concat
  #(
    string.join(
      [
        method,
        canonical_uri,
        canonical_query(query),
        canonical_headers,
        signed,
        payload_hash,
      ],
      "\n",
    ),
    signed,
  )
}

/// `key=value` pairs, each encoded, sorted by key then value, joined by `&`.
pub fn canonical_query(query: List(#(String, String))) -> String {
  query
  |> list.map(fn(q) { #(uri_encode(q.0, False), uri_encode(q.1, False)) })
  |> list.sort(fn(a, b) {
    case string.compare(a.0, b.0) {
      order.Eq -> string.compare(a.1, b.1)
      other -> other
    }
  })
  |> list.map(fn(q) { q.0 <> "=" <> q.1 })
  |> string.join("&")
}

pub fn string_to_sign(
  amz_date: AmzDate,
  scope: String,
  canonical_request: String,
) -> String {
  "AWS4-HMAC-SHA256\n"
  <> amz_date
  <> "\n"
  <> scope
  <> "\n"
  <> hex(crypto.hash(crypto.Sha256, <<canonical_request:utf8>>))
}

pub fn credential_scope(
  date: String,
  region: String,
  service: String,
) -> String {
  date <> "/" <> region <> "/" <> service <> "/aws4_request"
}

pub fn signing_key(
  secret: String,
  date: String,
  region: String,
  service: String,
) -> BitArray {
  <<"AWS4":utf8, secret:utf8>>
  |> hmac(date)
  |> hmac(region)
  |> hmac(service)
  |> hmac("aws4_request")
}

pub fn signature(string_to_sign: String, key: BitArray) -> String {
  hex(hmac(key, string_to_sign))
}

fn hmac(key: BitArray, data: String) -> BitArray {
  crypto.hmac(<<data:utf8>>, crypto.Sha256, key)
}

/// Lower-case hex SHA-256 of a body.
pub fn payload_hash(body: BitArray) -> String {
  hex(crypto.hash(crypto.Sha256, body))
}

pub fn hex(bytes: BitArray) -> String {
  string.lowercase(bit_array.base16_encode(bytes))
}

/// The path as S3 signs and receives it: every segment encoded, `/` kept.
pub fn encode_path(path: String) -> String {
  uri_encode(path, True)
}

/// RFC 3986 percent-encoding of the UTF-8 bytes: `A-Z a-z 0-9 - . _ ~` stay,
/// `/` stays when `keep_slash`, everything else becomes `%XX`.
pub fn uri_encode(text: String, keep_slash: Bool) -> String {
  encode_bytes(<<text:utf8>>, keep_slash, [])
}

fn encode_bytes(
  bytes: BitArray,
  keep_slash: Bool,
  acc: List(String),
) -> String {
  case bytes {
    <<>> -> acc |> list.reverse |> string.concat
    <<b, rest:bytes>> -> {
      let piece = case b {
        _ if b >= 0x41 && b <= 0x5A -> unreserved(b)
        _ if b >= 0x61 && b <= 0x7A -> unreserved(b)
        _ if b >= 0x30 && b <= 0x39 -> unreserved(b)
        0x2D | 0x2E | 0x5F | 0x7E -> unreserved(b)
        0x2F if keep_slash -> "/"
        _ -> "%" <> string.pad_start(int.to_base16(b), 2, "0")
      }
      encode_bytes(rest, keep_slash, [piece, ..acc])
    }
    _ -> acc |> list.reverse |> string.concat
  }
}

fn unreserved(b: Int) -> String {
  let assert Ok(s) = bit_array.to_string(<<b>>)
  s
}

/// Header values are trimmed and inner runs of spaces become one.
fn trim_value(value: String) -> String {
  value
  |> string.trim
  |> string.split(" ")
  |> list.filter(fn(s) { s != "" })
  |> string.join(" ")
}

/// `x-amz-date` of a Unix time in seconds: `YYYYMMDDTHHMMSSZ`.
pub fn amz_date(unix_seconds: Int) -> AmzDate {
  let #(#(y, mo, d), #(h, mi, s)) = civil_from_unix(unix_seconds)
  pad(y, 4)
  <> pad(mo, 2)
  <> pad(d, 2)
  <> "T"
  <> pad(h, 2)
  <> pad(mi, 2)
  <> pad(s, 2)
  <> "Z"
}

fn pad(n: Int, width: Int) -> String {
  string.pad_start(int.to_string(n), width, "0")
}

/// UTC calendar date and time of a Unix time (Howard Hinnant's algorithm).
pub fn civil_from_unix(t: Int) -> #(#(Int, Int, Int), #(Int, Int, Int)) {
  let days = floor_div(t, 86_400)
  let secs = t - days * 86_400
  let z = days + 719_468
  let era = floor_div(z, 146_097)
  let doe = z - era * 146_097
  let yoe = { doe - doe / 1460 + doe / 36_524 - doe / 146_096 } / 365
  let doy = doe - { 365 * yoe + yoe / 4 - yoe / 100 }
  let mp = { 5 * doy + 2 } / 153
  let d = doy - { 153 * mp + 2 } / 5 + 1
  let m = case mp < 10 {
    True -> mp + 3
    False -> mp - 9
  }
  let y = yoe + era * 400
  let y = case m <= 2 {
    True -> y + 1
    False -> y
  }
  #(#(y, m, d), #(secs / 3600, secs % 3600 / 60, secs % 60))
}

/// Days since 1970-01-01 of a calendar date (the inverse of the above).
pub fn days_from_civil(y: Int, m: Int, d: Int) -> Int {
  let y = case m <= 2 {
    True -> y - 1
    False -> y
  }
  let era = floor_div(y, 400)
  let yoe = y - era * 400
  let mp = case m > 2 {
    True -> m - 3
    False -> m + 9
  }
  let doy = { 153 * mp + 2 } / 5 + d - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146_097 + doe - 719_468
}

fn floor_div(a: Int, b: Int) -> Int {
  case a >= 0 {
    True -> a / b
    False -> { a - b + 1 } / b
  }
}
