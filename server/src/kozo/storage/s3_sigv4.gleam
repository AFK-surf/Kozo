//// Kozo's SigV4 API. The shared signer handles S3. The general AWS
//// canonical request and key helpers also support other service scopes.

import crypto_kit
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import s3_sigv4 as aws
import utc_time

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
  case service {
    "s3" ->
      aws.sign(
        aws.Request(
          r.method,
          r.host,
          r.path,
          r.query,
          r.headers,
          r.payload_hash,
        ),
        aws.Credentials(
          creds.access_key_id,
          creds.secret_access_key,
          creds.session_token,
        ),
        region,
        amz_date,
      )
    _ -> sign_service(r, creds, region, service, amz_date)
  }
}

fn sign_service(
  r: Request,
  creds: Credentials,
  region: String,
  service: String,
  amz_date: AmzDate,
) {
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
  aws.canonical_query(query)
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
  <> crypto_kit.sha256_hex(<<canonical_request:utf8>>)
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
  crypto_kit.hmac_sha256(key, <<data:utf8>>)
}

/// Lower-case hex SHA-256 of a body.
pub fn payload_hash(body: BitArray) -> String {
  crypto_kit.sha256_hex(body)
}

pub fn hex(bytes: BitArray) -> String {
  crypto_kit.hex_encode(bytes)
}

/// The path as S3 signs and receives it: every segment encoded, `/` kept.
pub fn encode_path(path: String) -> String {
  aws.encode_path(path)
}

/// RFC 3986 percent-encoding of the UTF-8 bytes: `A-Z a-z 0-9 - . _ ~` stay,
/// `/` stays when `keep_slash`, everything else becomes `%XX`.
pub fn uri_encode(text: String, keep_slash: Bool) -> String {
  case keep_slash {
    True -> aws.encode_path(text)
    False -> aws.encode_component(text)
  }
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
  utc_time.format_amz_date(unix_seconds)
}

pub fn civil_from_unix(t: Int) -> #(#(Int, Int, Int), #(Int, Int, Int)) {
  let dt = utc_time.from_unix_ms(t * 1000)
  #(#(dt.year, dt.month, dt.day), #(dt.hour, dt.minute, dt.second))
}

pub fn days_from_civil(y: Int, m: Int, d: Int) -> Int {
  utc_time.days_from_civil(y, m, d)
}
