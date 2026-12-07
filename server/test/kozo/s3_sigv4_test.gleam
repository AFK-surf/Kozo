//// SigV4 against AWS's published vectors (the SigV4 test suite and the S3
//// "signature calculation" examples), RFC 3986 encoding, dates, the S3 XML
//// answers and how `s3://` settings resolve (R2 `auto`, path- and
//// virtual-hosted-style, session tokens).

import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/storage/instance
import kozo/storage/s3
import kozo/storage/s3_sigv4.{Credentials, Request}
import kozo/storage/s3_xml

const suite_secret = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"

const empty_hash =
  "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

/// A request of the SigV4 test suite (`service`, us-east-1, 2015-08-30).
fn suite_signature(path: String, query: List(#(String, String))) -> String {
  let #(canonical, signed) =
    s3_sigv4.canonical_request(
      "GET",
      s3_sigv4.encode_path(path),
      query,
      [#("Host", "example.amazonaws.com"), #("X-Amz-Date", "20150830T123600Z")],
      empty_hash,
    )
  assert signed == "host;x-amz-date"
  let scope = s3_sigv4.credential_scope("20150830", "us-east-1", "service")
  s3_sigv4.signature(
    s3_sigv4.string_to_sign("20150830T123600Z", scope, canonical),
    s3_sigv4.signing_key(suite_secret, "20150830", "us-east-1", "service"),
  )
}

pub fn sigv4_test_suite_test() {
  // get-vanilla
  let #(canonical, _) =
    s3_sigv4.canonical_request(
      "GET",
      "/",
      [],
      [#("Host", "example.amazonaws.com"), #("X-Amz-Date", "20150830T123600Z")],
      empty_hash,
    )
  assert canonical
    == "GET\n/\n\nhost:example.amazonaws.com\nx-amz-date:20150830T123600Z\n\nhost;x-amz-date\n"
    <> empty_hash
  assert suite_signature("/", [])
    == "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"
  // get-vanilla-query-order-key: parameters are sorted.
  assert suite_signature("/", [#("Param2", "value2"), #("Param1", "value1")])
    == "b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500"
  // get-utf8: the path's UTF-8 bytes are percent-encoded.
  assert suite_signature("/ሴ", [])
    == "8318018e0b0f223aa2bbf98705b62bb787dc9c0e678f255a891fd03141be5d85"
}

const example_creds =
  Credentials(
    access_key_id: "AKIAIOSFODNN7EXAMPLE",
    secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
    session_token: None,
  )

fn example(
  method: String,
  path: String,
  query: List(#(String, String)),
  headers: List(#(String, String)),
  payload_hash: String,
) -> List(#(String, String)) {
  s3_sigv4.sign(
    Request(
      method:,
      host: "examplebucket.s3.amazonaws.com",
      path:,
      query:,
      headers:,
      payload_hash:,
    ),
    example_creds,
    "us-east-1",
    "s3",
    s3_sigv4.amz_date(1_369_353_600),
  )
}

fn signature_of(headers: List(#(String, String))) -> String {
  let assert Ok(auth) = list.key_find(headers, "authorization")
  let assert Ok(#(_, sig)) = string.split_once(auth, "Signature=")
  sig
}

pub fn s3_documented_examples_test() {
  // GET Object with a Range.
  let get =
    example("GET", "/test.txt", [], [#("Range", "bytes=0-9")], empty_hash)
  let assert Ok(auth) = list.key_find(get, "authorization")
  assert auth
    == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
  assert list.key_find(get, "x-amz-date") == Ok("20130524T000000Z")
  assert list.key_find(get, "host") == Ok("examplebucket.s3.amazonaws.com")
  // PUT Object: `$` in the key is encoded, the payload hashed.
  let body = <<"Welcome to Amazon S3.":utf8>>
  let hash = s3_sigv4.payload_hash(body)
  assert hash
    == "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
  assert signature_of(example(
      "PUT",
      "/test$file.text",
      [],
      [
        #("Date", "Fri, 24 May 2013 00:00:00 GMT"),
        #("x-amz-storage-class", "REDUCED_REDUNDANCY"),
      ],
      hash,
    ))
    == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"
  // GET Bucket Lifecycle: a subresource without a value.
  assert signature_of(example("GET", "/", [#("lifecycle", "")], [], empty_hash))
    == "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"
  // List objects: query sorted and encoded.
  assert signature_of(example(
      "GET",
      "/",
      [#("max-keys", "2"), #("prefix", "J")],
      [],
      empty_hash,
    ))
    == "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"
}

pub fn session_token_is_sent_and_signed_test() {
  let headers =
    s3_sigv4.sign(
      Request("GET", "h:9000", "/b/k", [], [], empty_hash),
      Credentials("AK", "SK", Some("token/with+chars")),
      "auto",
      "s3",
      "20261207T000000Z",
    )
  assert list.key_find(headers, "x-amz-security-token")
    == Ok("token/with+chars")
  let assert Ok(auth) = list.key_find(headers, "authorization")
  assert string.contains(
    auth,
    "Credential=AK/20261207/auto/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token,",
  )
  // Without one, nothing is sent.
  let plain =
    s3_sigv4.sign(
      Request("GET", "h", "/", [], [], empty_hash),
      Credentials("AK", "SK", None),
      "auto",
      "s3",
      "20261207T000000Z",
    )
  assert list.key_find(plain, "x-amz-security-token") == Error(Nil)
}

pub fn uri_encoding_test() {
  assert s3_sigv4.uri_encode("AZaz09-._~", False) == "AZaz09-._~"
  assert s3_sigv4.uri_encode("a b+c=d&e/f", False) == "a%20b%2Bc%3Dd%26e%2Ff"
  assert s3_sigv4.encode_path("/bucket/笔记/a b.md")
    == "/bucket/%E7%AC%94%E8%AE%B0/a%20b.md"
  assert s3_sigv4.encode_path("/k/%2F*") == "/k/%252F%2A"
  assert s3_sigv4.canonical_query([
      #("prefix", "笔记/"),
      #("delimiter", "/"),
      #("list-type", "2"),
      #("continuation-token", "a+b=="),
    ])
    == "continuation-token=a%2Bb%3D%3D&delimiter=%2F&list-type=2&prefix=%E7%AC%94%E8%AE%B0%2F"
}

pub fn dates_test() {
  assert s3_sigv4.amz_date(0) == "19700101T000000Z"
  assert s3_sigv4.amz_date(1_796_640_710) == "20261207T105150Z"
  assert s3_sigv4.amz_date(951_782_400) == "20000229T000000Z"
  assert s3_xml.http_date_ms("Fri, 24 May 2013 00:00:00 GMT")
    == Ok(1_369_353_600_000)
  assert s3_xml.iso8601_ms("2013-05-24T00:00:01.250Z") == Ok(1_369_353_601_250)
  assert s3_xml.iso8601_ms("2013-05-24T00:00:01Z") == Ok(1_369_353_601_000)
  let assert Error(_) = s3_xml.http_date_ms("yesterday")
}

pub fn list_xml_test() {
  let xml =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Name>b</Name><Prefix>p/</Prefix><KeyCount>3</KeyCount><MaxKeys>2</MaxKeys><Delimiter>/</Delimiter><IsTruncated>true</IsTruncated>
<Contents><Key>p/a &amp; b &lt;1&gt;.md</Key><LastModified>2013-05-24T00:00:01.000Z</LastModified><ETag>&quot;x&quot;</ETag><Size>12</Size><StorageClass>STANDARD</StorageClass></Contents>
<Contents><Key>p/&#x7B14;&#35760;.md</Key><LastModified>2013-05-24T00:00:02.000Z</LastModified><Size>0</Size></Contents>
<CommonPrefixes><Prefix>p/sub/</Prefix></CommonPrefixes><NextContinuationToken>1ueGcxLPRx1Tr/XYExHnhbYLgveDs2J/wm36Hy4vbOwM=</NextContinuationToken></ListBucketResult>"
  assert s3_xml.parse_list(xml)
    == Ok(s3_xml.ListPage(
      contents: [
        s3_xml.Object("p/a & b <1>.md", 12, 1_369_353_601_000),
        s3_xml.Object("p/笔记.md", 0, 1_369_353_602_000),
      ],
      prefixes: ["p/sub/"],
      truncated: True,
      next_token: Some("1ueGcxLPRx1Tr/XYExHnhbYLgveDs2J/wm36Hy4vbOwM="),
    ))
  assert s3_xml.parse_list(
      "<ListBucketResult><IsTruncated>false</IsTruncated><NextContinuationToken/></ListBucketResult>",
    )
    == Ok(s3_xml.ListPage([], [], False, None))
  let assert Error(_) = s3_xml.parse_list("<Error><Code>X</Code></Error>")
  assert s3_xml.upload_id(
      "<InitiateMultipartUploadResult><Bucket>b</Bucket><Key>k</Key><UploadId>VXBsb2FkIElE&amp;1</UploadId></InitiateMultipartUploadResult>",
    )
    == Ok("VXBsb2FkIElE&1")
  assert s3_xml.error(
      "<Error><Code>NoSuchKey</Code><Message>The resource you requested does not exist</Message></Error>",
    )
    == #("NoSuchKey", "The resource you requested does not exist")
  assert s3_xml.decode_entities("&amp;lt; &#38; &unknown; & tail")
    == "&lt; & &unknown; & tail"
  assert s3_xml.complete_body(["\"e1\"", "\"e2\""])
    == "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>&quot;e1&quot;</ETag></Part><Part><PartNumber>2</PartNumber><ETag>&quot;e2&quot;</ETag></Part></CompleteMultipartUpload>"
}

fn settings(endpoint, region, path_style) -> s3.Settings {
  s3.Settings(
    ..s3.no_settings,
    endpoint:,
    region:,
    path_style:,
    access_key_id: Some("AK"),
    secret_access_key: Some("SK"),
  )
}

pub fn settings_resolve_test() {
  // Cloudflare R2: a custom endpoint, region `auto`, path-style.
  let assert Ok(r2) =
    s3.config(
      "kozo-data",
      "prod",
      settings(Some("https://acc.r2.cloudflarestorage.com/"), None, None),
    )
  assert r2.endpoint == "https://acc.r2.cloudflarestorage.com"
  assert r2.region == "auto"
  assert r2.path_style
  assert r2.part_size == 8_388_608
  assert s3.describe(r2) == "s3://kozo-data/prod"
  // AWS: us-east-1 by default, virtual-hosted unless the bucket has a dot.
  let assert Ok(aws) = s3.config("kozo-data", "", settings(None, None, None))
  assert aws.endpoint == "https://s3.us-east-1.amazonaws.com"
  assert aws.region == "us-east-1"
  assert !aws.path_style
  let assert Ok(eu) =
    s3.config("kozo.data", "", settings(None, Some("eu-west-1"), None))
  assert eu.endpoint == "https://s3.eu-west-1.amazonaws.com"
  assert eu.path_style
  let assert Ok(forced) =
    s3.config("kozo-data", "", settings(None, None, Some("true")))
  assert forced.path_style
  let assert Ok(minio) =
    s3.config(
      "b",
      "",
      settings(Some("http://127.0.0.1:9000"), Some("us-east-1"), Some("false")),
    )
  assert minio.region == "us-east-1" && !minio.path_style
  // What is wrong stops the start.
  let assert Error(_) =
    s3.config(
      "b",
      "",
      s3.Settings(..settings(None, None, None), access_key_id: None),
    )
  let assert Error(_) =
    s3.config(
      "b",
      "",
      s3.Settings(..settings(None, None, None), secret_access_key: None),
    )
  let assert Error(_) = s3.config("b", "", settings(None, None, Some("maybe")))
  let assert Error(_) =
    s3.config("b", "", settings(Some("ftp://x"), None, None))
  let assert Error(_) =
    s3.config("b", "", settings(Some("https://x/path"), None, None))
  let assert Error(_) =
    s3.config(
      "b",
      "",
      s3.Settings(..settings(None, None, None), part_size: Some("1024")),
    )
  let assert Ok(small) =
    s3.config(
      "b",
      "",
      s3.Settings(..settings(None, None, None), part_size: Some("5242880")),
    )
  assert small.part_size == 5_242_880
}

pub fn instance_s3_urls_test() {
  assert instance.parse("s3://kozo-data") == Ok(instance.S3("kozo-data", ""))
  assert instance.parse("s3://kozo-data/") == Ok(instance.S3("kozo-data", ""))
  assert instance.parse("s3://kozo-data/prod/eu/")
    == Ok(instance.S3("kozo-data", "prod/eu"))
  assert instance.spec_text(instance.S3("kozo-data", "prod"))
    == "s3://kozo-data/prod"
  let assert Error(_) = instance.parse("s3://")
  let assert Error(_) = instance.parse("s3:///prefix")
  let assert Error(_) = instance.parse("s3://b/../x")
  let assert Error(_) = instance.parse("s3://b/a//c")
  let assert Error(_) = instance.parse("s3://b a/x")
}
