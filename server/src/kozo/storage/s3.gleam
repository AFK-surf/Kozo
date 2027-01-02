//// `S3`: a `Storage` in an S3-compatible bucket (AWS S3, Cloudflare R2,
//// MinIO) over plain HTTPS: OTP `httpc` + `ssl` for transport, requests
//// signed with AWS SigV4 (`s3_sigv4`) and answers read by `s3_xml`; no SDK,
//// no extra OTP application.
////
//// Files are objects under the configured key prefix; directories are only
//// the common prefixes of the keys below them (no marker objects), so
//// `mkdir_p` only checks the path, a directory exists while something is in
//// it and an empty one is gone.  `write_atomic` is one `PUT` (S3 replaces an
//// object atomically).  `open_temp_write` buffers up to `part_size` bytes:
//// a smaller upload is one `PUT` to its target at `commit`, a larger one
//// becomes a multipart upload to `.kozo/.uploads/<random>` sent part by
//// part as it arrives (memory stays at one part), completed, copied to the
//// target on the server and deleted.  Idempotent requests are retried with
//// backoff on connection errors, 429 and 5xx.

import gleam/bit_array
import gleam/crypto
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/storage/path
import kozo/storage/port.{
  type Entry, type Stat, type Storage, type StorageError, Entry, Stat,
}
import kozo/storage/s3_sigv4.{type Credentials}
import kozo/storage/s3_xml

pub type Config {
  Config(
    bucket: String,
    /// Key prefix of the storage root, without leading or trailing `/`
    /// (`""`: the bucket's root).
    prefix: String,
    /// `http(s)://host[:port]` of the S3 API.
    endpoint: String,
    region: String,
    /// `https://endpoint/bucket/key` rather than `https://bucket.endpoint/key`.
    path_style: Bool,
    publication: port.Publication,
    credentials: Credentials,
    /// Streamed writes up to this size are one `PUT`; larger ones are sent
    /// in parts of about this size (S3 needs at least 5 MiB but for the last).
    part_size: Int,
    /// Attempts after the first for idempotent requests.
    retries: Int,
    /// Milliseconds before the first retry; each next one waits 4 times as long.
    backoff_ms: Int,
  )
}

pub const default_part_size = 8_388_608

pub const min_part_size = 5_242_880

/// What the environment says about S3 (`kozo/config`): `KOZO_S3_*`, else
/// the standard `AWS_*` variables.
pub type Settings {
  Settings(
    endpoint: Option(String),
    region: Option(String),
    access_key_id: Option(String),
    secret_access_key: Option(String),
    session_token: Option(String),
    path_style: Option(String),
    part_size: Option(String),
    publication: Option(String),
  )
}

pub const no_settings = Settings(None, None, None, None, None, None, None, None)

/// The configuration of `s3://bucket/prefix` with these settings.  With a
/// custom endpoint (R2, MinIO) the region defaults to `auto` and requests
/// are path-style; on AWS (`https://s3.<region>.amazonaws.com`) the region
/// defaults to `us-east-1` and requests are virtual-hosted unless the
/// bucket's name has a `.` (TLS certificates cannot cover it).
pub fn config(
  bucket: String,
  prefix: String,
  s: Settings,
) -> Result(Config, String) {
  use access_key_id <- result.try(option.to_result(
    s.access_key_id,
    "KOZO_S3_ACCESS_KEY_ID (or AWS_ACCESS_KEY_ID) is required with s3:// storage",
  ))
  use secret_access_key <- result.try(option.to_result(
    s.secret_access_key,
    "KOZO_S3_SECRET_ACCESS_KEY (or AWS_SECRET_ACCESS_KEY) is required with s3:// storage",
  ))
  let #(endpoint, region, default_path_style) = case s.endpoint {
    Some(e) -> #(Ok(e), option.unwrap(s.region, "auto"), True)
    None -> {
      let region = option.unwrap(s.region, "us-east-1")
      #(
        Ok("https://s3." <> region <> ".amazonaws.com"),
        region,
        string.contains(bucket, "."),
      )
    }
  }
  use endpoint <- result.try(endpoint |> result.try(check_endpoint))
  use path_style <- result.try(case s.path_style {
    None -> Ok(default_path_style)
    Some(v) ->
      case string.lowercase(string.trim(v)) {
        "true" | "1" | "yes" -> Ok(True)
        "false" | "0" | "no" -> Ok(False)
        _ -> Error("KOZO_S3_PATH_STYLE must be true or false, not " <> v)
      }
  })
  use part_size <- result.try(case s.part_size {
    None -> Ok(default_part_size)
    Some(v) ->
      case int.parse(string.trim(v)) {
        Ok(n) if n >= min_part_size -> Ok(n)
        _ ->
          Error(
            "KOZO_S3_PART_SIZE must be a number of bytes >= 5242880, not " <> v,
          )
      }
  })
  use publication <- result.try(case s.publication {
    Some("head") | None -> Ok(port.ConditionalHead)
    Some("append") -> Ok(port.AppendOnly)
    Some(_) -> Error("KOZO_S3_PUBLICATION must be head or append")
  })
  Ok(Config(
    bucket:,
    prefix:,
    endpoint:,
    region:,
    path_style:,
    publication:,
    credentials: s3_sigv4.Credentials(
      access_key_id:,
      secret_access_key:,
      session_token: s.session_token,
    ),
    part_size:,
    retries: 3,
    backoff_ms: 200,
  ))
}

/// `http(s)://host[:port]`, trailing `/` dropped; a path is refused.
fn check_endpoint(e: String) -> Result(String, String) {
  let e = trim_slashes_end(string.trim(e))
  let rest = case e {
    "https://" <> rest | "http://" <> rest -> Ok(rest)
    _ -> Error("the S3 endpoint must start with https:// or http://: " <> e)
  }
  use rest <- result.try(rest)
  case rest == "" || string.contains(rest, "/") || string.contains(rest, "?") {
    True -> Error("the S3 endpoint must be http(s)://host[:port]: " <> e)
    False -> Ok(e)
  }
}

fn trim_slashes_end(s: String) -> String {
  case string.ends_with(s, "/") {
    True -> trim_slashes_end(string.drop_end(s, 1))
    False -> s
  }
}

/// `s3://bucket/prefix` of a configuration.
pub fn describe(cfg: Config) -> String {
  "s3://"
  <> cfg.bucket
  <> case cfg.prefix {
    "" -> ""
    p -> "/" <> p
  }
}

// --- the storage -------------------------------------------------------------

pub fn storage(cfg: Config) -> Storage {
  port.Storage(
    list: fn(p) {
      use p <- result.try(path.check(p))
      list(cfg, p)
    },
    stat: fn(p) {
      use p <- result.try(path.check(p))
      stat(cfg, p)
    },
    read_range: fn(p, offset, length) {
      use p <- result.try(path.check_child(p))
      case offset < 0 || length < 0 {
        True -> Error(port.InvalidPath("negative offset or length"))
        False -> read_range(cfg, p, offset, length)
      }
    },
    read_all: fn(p) {
      use p <- result.try(path.check_child(p))
      read_all(cfg, p)
    },
    write_atomic: fn(p, data) {
      use p <- result.try(writable(p))
      put(cfg, key(cfg, p), data)
    },
    delete: fn(p) {
      use p <- result.try(path.check_child(p))
      delete(cfg, p)
    },
    mkdir_p: fn(p) { path.check(p) |> result.replace(Nil) },
    test_connection: fn() { test_connection(cfg) },
    publication: cfg.publication,
    read_head: fn(p) {
      use p <- result.try(writable(p))
      read_head(cfg, p)
    },
    publish: fn(p, expected, data) {
      use p <- result.try(writable(p))
      publish(cfg, p, expected, data)
    },
    open_temp_write: fn(dir) {
      use _ <- result.map(path.check(dir))
      open_temp_write(cfg)
    },
  )
}

/// A path that may be written: below the root, not a reserved name.
fn writable(p: String) -> Result(String, StorageError) {
  use p <- result.try(path.check_child(p))
  case is_internal(base_name(p)) {
    True -> Error(port.InvalidPath("reserved file name: " <> p))
    False -> Ok(p)
  }
}

/// Names the other storages keep for in-flight writes: refused here too,
/// and hidden from `list`, so every storage behaves the same.
fn is_internal(name: String) -> Bool {
  string.starts_with(name, ".kozo-")
}

fn base_name(p: String) -> String {
  case string.split(p, "/") |> list.last {
    Ok(name) -> name
    Error(_) -> p
  }
}

/// The object key of a storage path.
fn key(cfg: Config, p: String) -> String {
  case cfg.prefix, p {
    "", _ -> p
    prefix, "" -> prefix
    prefix, _ -> prefix <> "/" <> p
  }
}

/// The key prefix of everything inside directory `p`.
fn dir_prefix(cfg: Config, p: String) -> String {
  case key(cfg, p) {
    "" -> ""
    k -> k <> "/"
  }
}

/// The storage path of a key (inverse of `key`).
fn rel(cfg: Config, k: String) -> String {
  case cfg.prefix {
    "" -> k
    prefix -> string.drop_start(k, string.length(prefix) + 1)
  }
}

fn test_connection(cfg: Config) -> Result(String, StorageError) {
  use _ <- result.map(list_page(cfg, dir_prefix(cfg, ""), False, 1, None))
  describe(cfg)
}

fn list(cfg: Config, p: String) -> Result(List(Entry), StorageError) {
  let prefix = dir_prefix(cfg, p)
  use #(objects, prefixes) <- result.try(list_all(cfg, prefix, None, [], []))
  let files =
    objects
    |> list.filter(fn(o) { o.key != prefix && !string.ends_with(o.key, "/") })
    |> list.map(fn(o) { Entry(rel(cfg, o.key), False, o.size, o.mtime_ms) })
  let dirs =
    list.map(prefixes, fn(d) {
      Entry(rel(cfg, string.drop_end(d, 1)), True, 0, 0)
    })
  let entries =
    list.append(files, dirs)
    |> list.filter(fn(e) { !is_internal(base_name(e.path)) })
    |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
  case p, objects, prefixes {
    // Nothing below a directory: it is not there.
    "", _, _ -> Ok(entries)
    _, [], [] -> Error(port.NotFound)
    _, _, _ -> Ok(entries)
  }
}

fn list_all(
  cfg: Config,
  prefix: String,
  token: Option(String),
  objects: List(List(s3_xml.Object)),
  prefixes: List(List(String)),
) -> Result(#(List(s3_xml.Object), List(String)), StorageError) {
  use page <- result.try(list_page(cfg, prefix, True, 1000, token))
  let objects = [page.contents, ..objects]
  let prefixes = [page.prefixes, ..prefixes]
  case page.next_token {
    Some(next) if page.truncated ->
      list_all(cfg, prefix, Some(next), objects, prefixes)
    _ ->
      Ok(#(
        objects |> list.reverse |> list.flatten,
        prefixes |> list.reverse |> list.flatten,
      ))
  }
}

fn list_page(
  cfg: Config,
  prefix: String,
  delimited: Bool,
  max_keys: Int,
  token: Option(String),
) -> Result(s3_xml.ListPage, StorageError) {
  let query =
    [
      #("list-type", "2"),
      #("prefix", prefix),
      #("max-keys", int.to_string(max_keys)),
    ]
    |> list.append(case delimited {
      True -> [#("delimiter", "/")]
      False -> []
    })
    |> list.append(case token {
      Some(t) -> [#("continuation-token", t)]
      None -> []
    })
  use resp <- result.try(send(cfg, "GET", None, query, [], <<>>))
  case resp.status {
    200 ->
      text(resp.body)
      |> result.try(s3_xml.parse_list)
      |> result.map_error(port.IoError)
    _ -> Error(failure(resp))
  }
}

/// Is there anything below `p`?
fn has_children(cfg: Config, p: String) -> Result(Bool, StorageError) {
  use page <- result.map(list_page(cfg, dir_prefix(cfg, p), False, 1, None))
  page.contents != [] || page.prefixes != []
}

fn stat(cfg: Config, p: String) -> Result(Stat, StorageError) {
  case p {
    "" -> Ok(Stat(size: 0, mtime_ms: 0, is_dir: True))
    _ -> {
      use resp <- result.try(send(cfg, "HEAD", Some(key(cfg, p)), [], [], <<>>))
      case resp.status {
        200 ->
          Ok(Stat(
            size: header(resp, "content-length")
              |> result.try(int.parse)
              |> result.unwrap(0),
            mtime_ms: header(resp, "last-modified")
              |> result.try(s3_xml.http_date_ms)
              |> result.unwrap(0),
            is_dir: False,
          ))
        404 ->
          case has_children(cfg, p) {
            Ok(True) -> Ok(Stat(size: 0, mtime_ms: 0, is_dir: True))
            Ok(False) -> Error(port.NotFound)
            Error(e) -> Error(e)
          }
        _ -> Error(failure(resp))
      }
    }
  }
}

fn read_all(cfg: Config, p: String) -> Result(BitArray, StorageError) {
  use resp <- result.try(send(cfg, "GET", Some(key(cfg, p)), [], [], <<>>))
  case resp.status {
    200 -> Ok(resp.body)
    _ -> Error(failure(resp))
  }
}

fn read_head(cfg: Config, p: String) -> Result(port.Versioned, StorageError) {
  use _ <- result.try(check_publication(cfg))
  use resp <- result.try(send(cfg, "GET", Some(key(cfg, p)), [], [], <<>>))
  case resp.status {
    200 ->
      case header(resp, "etag") {
        Ok(etag) if etag != "" ->
          Ok(port.Versioned(resp.body, port.version(etag)))
        _ -> Error(port.IoError("S3 GET omitted the object ETag"))
      }
    _ -> Error(failure(resp))
  }
}

fn publish(
  cfg: Config,
  p: String,
  expected: port.Expected,
  data: BitArray,
) -> Result(Nil, StorageError) {
  use _ <- result.try(check_publication(cfg))
  let condition = case expected {
    port.Absent -> #("if-none-match", "*")
    port.Matching(version) -> #("if-match", port.version_token(version))
  }
  // One wire attempt: the FFI also disables HTTP retries for this PUT.
  // Resolve uncertain delivery only through durable state.
  case
    send(
      Config(..cfg, retries: 0),
      "PUT",
      Some(key(cfg, p)),
      [],
      [condition],
      data,
    )
  {
    Error(e) -> Error(port.OutcomeUnknown(string.inspect(e)))
    Ok(resp) ->
      case resp.status {
        409 | 412 -> Error(port.PreconditionFailed)
        408 | 429 -> Error(port.OutcomeUnknown(string.inspect(failure(resp))))
        status if status >= 500 ->
          Error(port.OutcomeUnknown(string.inspect(failure(resp))))
        _ -> ok(resp)
      }
  }
}

fn check_publication(cfg: Config) -> Result(Nil, StorageError) {
  case cfg.publication {
    port.PublicationUnsupported -> Error(port.UnsupportedPublication)
    port.ConditionalHead | port.AppendOnly -> Ok(Nil)
  }
}

fn read_range(
  cfg: Config,
  p: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, StorageError) {
  case length {
    0 -> stat(cfg, p) |> result.replace(<<>>)
    _ -> {
      let range =
        "bytes="
        <> int.to_string(offset)
        <> "-"
        <> int.to_string(offset + length - 1)
      use resp <- result.try(
        send(cfg, "GET", Some(key(cfg, p)), [], [#("range", range)], <<>>),
      )
      case resp.status {
        206 -> Ok(resp.body)
        // A server that ignores `Range` sends it all.
        200 -> Ok(slice(resp.body, offset, length))
        // The object is there, the range starts past its end.
        416 -> Ok(<<>>)
        _ -> Error(failure(resp))
      }
    }
  }
}

fn slice(bytes: BitArray, offset: Int, length: Int) -> BitArray {
  let size = bit_array.byte_size(bytes)
  let take = int.min(length, int.max(size - offset, 0))
  case take > 0 {
    True -> bit_array.slice(bytes, offset, take) |> result.unwrap(<<>>)
    False -> <<>>
  }
}

fn put(cfg: Config, k: String, data: BitArray) -> Result(Nil, StorageError) {
  use resp <- result.try(send(cfg, "PUT", Some(k), [], [], data))
  ok(resp)
}

/// A file, or a directory with nothing in it (which is not there: `NotFound`).
fn delete(cfg: Config, p: String) -> Result(Nil, StorageError) {
  let k = key(cfg, p)
  use resp <- result.try(send(cfg, "HEAD", Some(k), [], [], <<>>))
  case resp.status {
    200 -> delete_key(cfg, k)
    404 ->
      case has_children(cfg, p) {
        Ok(True) -> Error(port.IoError("directory not empty: " <> p))
        Ok(False) -> Error(port.NotFound)
        Error(e) -> Error(e)
      }
    _ -> Error(failure(resp))
  }
}

fn delete_key(cfg: Config, k: String) -> Result(Nil, StorageError) {
  use resp <- result.try(send(cfg, "DELETE", Some(k), [], [], <<>>))
  case resp.status {
    404 -> Ok(Nil)
    _ -> ok(resp)
  }
}

/// Server-side copy (`x-amz-copy-source`, up to 5 GiB).
fn copy(cfg: Config, from: String, to: String) -> Result(Nil, StorageError) {
  let source = s3_sigv4.encode_path("/" <> cfg.bucket <> "/" <> from)
  use resp <- result.try(
    send(cfg, "PUT", Some(to), [], [#("x-amz-copy-source", source)], <<>>),
  )
  // A copy can fail after its 200 has started: the error is in the body.
  case resp.status, text(resp.body) {
    200, Ok(body) ->
      case string.contains(body, "<Error>") {
        True -> Error(failure(Response(..resp, status: 500)))
        False -> Ok(Nil)
      }
    _, _ -> ok(resp)
  }
}

// --- streamed writes ---------------------------------------------------------

type Upload {
  Upload(key: String, id: String, etags: List(String))
}

type HandleState {
  HandleState(
    /// Pending bytes, newest first, and how many.
    buffer: List(BitArray),
    buffered: Int,
    upload: Option(Upload),
    /// A part could not be sent: the upload is gone and only abort is left.
    failed: Bool,
  )
}

type Command {
  Write(BitArray, Subject(Result(Nil, StorageError)))
  Commit(String, Subject(Result(Nil, StorageError)))
  Abort(Subject(Result(Nil, StorageError)))
  OwnerDown
}

/// A process per handle holds the buffer and the multipart upload, so a
/// handle may be used from any one process at a time; it aborts the upload
/// if its opener exits first.
fn open_temp_write(cfg: Config) -> port.WriteHandle {
  let owner = process.self()
  let setup = process.new_subject()
  process.spawn_unlinked(fn() {
    let inbox = process.new_subject()
    process.send(setup, inbox)
    let selector =
      process.new_selector()
      |> process.select(inbox)
      |> process.select_specific_monitor(process.monitor(owner), fn(_) {
        OwnerDown
      })
    handle_loop(cfg, selector, HandleState([], 0, None, False))
  })
  let assert Ok(inbox) = process.receive(setup, 5000)
  port.WriteHandle(
    write: fn(data) { ask(inbox, Write(data, _)) },
    commit: fn(target) {
      case writable(target) {
        Ok(target) -> ask(inbox, Commit(key(cfg, target), _))
        Error(e) -> {
          let _ = ask(inbox, Abort)
          Error(e)
        }
      }
    },
    abort: fn() {
      let _ = ask(inbox, Abort)
      Nil
    },
  )
}

/// Send a command and wait for its answer, or for the handle's process to be
/// gone (the handle is finished).
fn ask(
  inbox: Subject(Command),
  command: fn(Subject(Result(Nil, StorageError))) -> Command,
) -> Result(Nil, StorageError) {
  case process.subject_owner(inbox) {
    Error(_) -> Error(port.IoError("the upload handle is finished"))
    Ok(pid) -> {
      let reply = process.new_subject()
      let monitor = process.monitor(pid)
      process.send(inbox, command(reply))
      let answer =
        process.new_selector()
        |> process.select(reply)
        |> process.select_specific_monitor(monitor, fn(_) {
          Error(port.IoError("the upload handle is finished"))
        })
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      answer
    }
  }
}

fn handle_loop(
  cfg: Config,
  selector: process.Selector(Command),
  state: HandleState,
) -> Nil {
  case process.selector_receive_forever(selector) {
    Write(data, reply) -> {
      case write_parts(cfg, state, data) {
        Ok(next) -> {
          process.send(reply, Ok(Nil))
          handle_loop(cfg, selector, next)
        }
        Error(e) -> {
          // send_part already aborted the upload. Never commit a partial write.
          process.send(reply, Error(e))
          handle_loop(cfg, selector, HandleState([], 0, None, True))
        }
      }
    }
    Commit(target, reply) ->
      process.send(reply, case state.failed {
        True -> Error(port.IoError("an earlier write of this upload failed"))
        False -> finish(cfg, state, target)
      })
    Abort(reply) -> {
      abort_upload(cfg, state)
      process.send(reply, Ok(Nil))
    }
    OwnerDown -> abort_upload(cfg, state)
  }
}

/// R2 requires equal non-final parts, independent of the caller's write sizes.
fn write_parts(
  cfg: Config,
  state: HandleState,
  data: BitArray,
) -> Result(HandleState, StorageError) {
  let needed = cfg.part_size - state.buffered
  case data {
    _ if state.failed ->
      Error(port.IoError("an earlier write of this upload failed"))
    <<>> -> Ok(state)
    <<piece:bytes-size(needed), rest:bytes>> -> {
      use next <- result.try(send_part(
        cfg,
        HandleState(
          ..state,
          buffer: [piece, ..state.buffer],
          buffered: cfg.part_size,
        ),
      ))
      write_parts(cfg, next, rest)
    }
    _ ->
      Ok(
        HandleState(
          ..state,
          buffer: [data, ..state.buffer],
          buffered: state.buffered + bit_array.byte_size(data),
        ),
      )
  }
}

fn pending(state: HandleState) -> BitArray {
  state.buffer |> list.reverse |> bit_array.concat
}

/// Start the multipart upload if needed and send the buffer as its next part.
fn send_part(
  cfg: Config,
  state: HandleState,
) -> Result(HandleState, StorageError) {
  use upload <- result.try(case state.upload {
    Some(u) -> Ok(u)
    None -> create_upload(cfg)
  })
  let number = list.length(upload.etags) + 1
  let query = [
    #("partNumber", int.to_string(number)),
    #("uploadId", upload.id),
  ]
  let sent = {
    use resp <- result.try(send(
      cfg,
      "PUT",
      Some(upload.key),
      query,
      [],
      pending(state),
    ))
    use _ <- result.try(ok(resp))
    header(resp, "etag")
    |> result.replace_error(port.IoError("UploadPart answered without an ETag"))
  }
  case sent {
    Ok(etag) ->
      Ok(
        HandleState(
          ..state,
          buffer: [],
          buffered: 0,
          upload: Some(Upload(..upload, etags: [etag, ..upload.etags])),
        ),
      )
    Error(e) -> {
      abort_upload(cfg, HandleState(..state, upload: Some(upload)))
      Error(e)
    }
  }
}

fn create_upload(cfg: Config) -> Result(Upload, StorageError) {
  let k =
    key(cfg, ".kozo/.uploads/" <> s3_sigv4.hex(crypto.strong_random_bytes(12)))
  use resp <- result.try(
    send(cfg, "POST", Some(k), [#("uploads", "")], [], <<>>),
  )
  use _ <- result.try(ok(resp))
  use body <- result.try(text(resp.body) |> result.map_error(port.IoError))
  use id <- result.map(s3_xml.upload_id(body) |> result.map_error(port.IoError))
  Upload(key: k, id:, etags: [])
}

fn finish(
  cfg: Config,
  state: HandleState,
  target: String,
) -> Result(Nil, StorageError) {
  case state.upload {
    None -> put(cfg, target, pending(state))
    Some(_) -> {
      let done = {
        use state <- result.try(case state.buffered {
          0 -> Ok(state)
          _ -> send_part(cfg, state)
        })
        let assert Some(upload) = state.upload
        use _ <- result.try(complete(cfg, upload))
        let copied = copy(cfg, upload.key, target)
        let _ = delete_key(cfg, upload.key)
        copied
      }
      case done {
        Ok(Nil) -> Ok(Nil)
        Error(e) -> {
          abort_upload(cfg, state)
          Error(e)
        }
      }
    }
  }
}

fn complete(cfg: Config, upload: Upload) -> Result(Nil, StorageError) {
  let body = s3_xml.complete_body(list.reverse(upload.etags))
  use resp <- result.try(
    send(cfg, "POST", Some(upload.key), [#("uploadId", upload.id)], [], <<
      body:utf8,
    >>),
  )
  // Like a copy, completion reports a late failure inside a 200.
  case resp.status, text(resp.body) {
    200, Ok(body) ->
      case string.contains(body, "<Error>") {
        True -> Error(failure(Response(..resp, status: 500)))
        False -> Ok(Nil)
      }
    _, _ -> ok(resp)
  }
}

fn abort_upload(cfg: Config, state: HandleState) -> Nil {
  case state.upload {
    None -> Nil
    Some(upload) -> {
      let _ =
        send(
          cfg,
          "DELETE",
          Some(upload.key),
          [#("uploadId", upload.id)],
          [],
          <<>>,
        )
      Nil
    }
  }
}

// --- requests ----------------------------------------------------------------

type Response {
  Response(status: Int, headers: List(#(String, String)), body: BitArray)
}

@external(erlang, "kozo_s3_ffi", "request")
fn http_request(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
  timeout_ms: Int,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "kozo_s3_ffi", "now_seconds")
fn now_seconds() -> Int

/// One signed request on the bucket (`key` `None`) or an object, retried
/// when that is safe.
fn send(
  cfg: Config,
  method: String,
  object: Option(String),
  query: List(#(String, String)),
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(Response, StorageError) {
  let #(scheme, authority) = case cfg.endpoint {
    "https://" <> a -> #("https://", default_port(a, ":443"))
    "http://" <> a -> #("http://", default_port(a, ":80"))
    a -> #("https://", a)
  }
  let #(host, path) = case cfg.path_style, object {
    True, None -> #(authority, "/" <> cfg.bucket)
    True, Some(k) -> #(authority, "/" <> cfg.bucket <> "/" <> k)
    False, None -> #(cfg.bucket <> "." <> authority, "/")
    False, Some(k) -> #(cfg.bucket <> "." <> authority, "/" <> k)
  }
  let url =
    scheme
    <> host
    <> s3_sigv4.encode_path(path)
    <> case query {
      [] -> ""
      _ -> "?" <> s3_sigv4.canonical_query(query)
    }
  let payload_hash = s3_sigv4.payload_hash(body)
  // CreateMultipartUpload and CompleteMultipartUpload are repeated only
  // when the server said it did not take them (429, 503).
  let repeatable = method != "POST"
  attempt(cfg, repeatable, cfg.retries, 0, fn() {
    let signed =
      s3_sigv4.sign(
        s3_sigv4.Request(method:, host:, path:, query:, headers:, payload_hash:),
        cfg.credentials,
        cfg.region,
        "s3",
        s3_sigv4.amz_date(now_seconds()),
      )
    http_request(method, url, signed, body, 120_000)
  })
}

fn attempt(
  cfg: Config,
  repeatable: Bool,
  left: Int,
  done: Int,
  run: fn() -> Result(#(Int, List(#(String, String)), BitArray), String),
) -> Result(Response, StorageError) {
  let outcome = run()
  let transient = case outcome {
    Ok(#(429, _, _)) | Ok(#(503, _, _)) -> True
    Ok(#(status, _, _)) -> repeatable && status >= 500
    Error(_) -> repeatable
  }
  case transient && left > 0 {
    True -> {
      process.sleep(cfg.backoff_ms * pow4(done))
      attempt(cfg, repeatable, left - 1, done + 1, run)
    }
    False ->
      case outcome {
        Ok(#(status, headers, body)) -> Ok(Response(status:, headers:, body:))
        Error(reason) ->
          Error(port.ConnectionFailed(describe(cfg) <> ": " <> reason))
      }
  }
}

fn pow4(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 4 * pow4(n - 1)
  }
}

fn default_port(authority: String, port: String) -> String {
  case string.ends_with(authority, port) {
    True -> string.drop_end(authority, string.length(port))
    False -> authority
  }
}

fn header(resp: Response, name: String) -> Result(String, Nil) {
  list.key_find(resp.headers, name)
}

fn text(body: BitArray) -> Result(String, String) {
  bit_array.to_string(body)
  |> result.replace_error("an answer that is not UTF-8")
}

fn ok(resp: Response) -> Result(Nil, StorageError) {
  case resp.status >= 200 && resp.status < 300 {
    True -> Ok(Nil)
    False -> Error(failure(resp))
  }
}

/// The storage error of an unsuccessful answer.
fn failure(resp: Response) -> StorageError {
  let #(code, message) = case text(resp.body) {
    Ok(body) -> s3_xml.error(body)
    Error(_) -> #("", "")
  }
  let detail =
    "S3 "
    <> int.to_string(resp.status)
    <> case code {
      "" -> ""
      c -> " " <> c
    }
    <> case message {
      "" -> ""
      m -> ": " <> m
    }
  case resp.status, code {
    404, "NoSuchBucket" -> port.ConnectionFailed(detail)
    404, _ -> port.NotFound
    403, "AccessDenied" | 401, _ -> port.PermissionDenied
    403, _ -> port.ConnectionFailed(detail)
    _, _ -> port.IoError(detail)
  }
}
