//// The instance's storage, chosen once per deployment (DESIGN.md D9).
//// KOZO_STORAGE names a local directory or an S3-compatible bucket.
//// All persistent state lives there, including the control plane and
//// workspaces.

import gleam/list
import gleam/result
import gleam/string
import kozo/storage/local_fs
import kozo/storage/path
import kozo/storage/port.{type Storage}
import kozo/storage/s3

pub type Spec {
  Local(path: String)
  /// `prefix` without leading or trailing `/`, `""` for the bucket's root.
  S3(bucket: String, prefix: String)
}

pub fn parse(url: String) -> Result(Spec, String) {
  case string.trim(url) {
    "local://" <> path ->
      case path {
        "" -> Error("local:// needs a path, e.g. local:///var/lib/kozo")
        _ -> Ok(Local(path))
      }
    "s3://" <> rest -> parse_s3(rest)
    _ -> Error("KOZO_STORAGE must be local:///path or s3://bucket[/prefix]")
  }
}

fn parse_s3(rest: String) -> Result(Spec, String) {
  let #(bucket, prefix) = case string.split_once(rest, "/") {
    Ok(#(bucket, prefix)) -> #(bucket, trim_slashes(prefix))
    Error(_) -> #(rest, "")
  }
  let bucket_ok =
    bucket != ""
    && string.to_graphemes(bucket)
    |> list.all(fn(c) {
      string.contains(
        "abcdefghijklmnopqrstuvwxyz0123456789.-_",
        string.lowercase(c),
      )
    })
  case bucket_ok, path.check(prefix) {
    False, _ -> Error("KOZO_STORAGE: s3:// needs a bucket name, not " <> bucket)
    _, Error(_) -> Error("KOZO_STORAGE: bad s3:// key prefix " <> prefix)
    True, Ok(prefix) -> Ok(S3(bucket:, prefix:))
  }
}

fn trim_slashes(p: String) -> String {
  case string.starts_with(p, "/"), string.ends_with(p, "/") {
    True, _ -> trim_slashes(string.drop_start(p, 1))
    _, True -> trim_slashes(string.drop_end(p, 1))
    False, False -> p
  }
}

/// Open local storage or check that the configured S3 bucket is reachable.
pub fn open(spec: Spec, s3_settings: s3.Settings) -> Result(Storage, String) {
  case spec {
    S3(bucket:, prefix:) -> {
      use cfg <- result.try(s3.config(bucket, prefix, s3_settings))
      let storage = s3.storage(cfg)
      use _ <- result.map(
        storage.test_connection()
        |> result.map_error(fn(e) {
          "cannot reach "
          <> spec_text(spec)
          <> " at "
          <> cfg.endpoint
          <> ": "
          <> string.inspect(e)
        }),
      )
      storage
    }
    Local(path) ->
      local_fs.open(path)
      |> result.map_error(fn(e) {
        "cannot open " <> path <> ": " <> string.inspect(e)
      })
  }
}

pub fn spec_text(spec: Spec) -> String {
  case spec {
    S3(bucket:, prefix: "") -> "s3://" <> bucket
    S3(bucket:, prefix:) -> "s3://" <> bucket <> "/" <> prefix
    Local(path) -> "local://" <> path
  }
}
