//// The relative-path rules shared by every `Storage` (see `port`).

import gleam/list
import gleam/string
import kozo/storage/port.{type StorageError, InvalidPath}

/// Check a workspace-relative path: `""` (the root) or `/`-separated
/// segments that are not empty, `.` or `..`, with no NUL byte or
/// backslash and no leading `/`.
pub fn check(path: String) -> Result(String, StorageError) {
  case path {
    "" -> Ok("")
    "/" <> _ -> Error(InvalidPath("absolute path: " <> path))
    _ ->
      case string.contains(path, "\u{0}"), string.contains(path, "\\") {
        True, _ -> Error(InvalidPath("NUL byte in path"))
        _, True -> Error(InvalidPath("backslash in path: " <> path))
        False, False ->
          case
            string.split(path, "/")
            |> list.find(fn(s) { s == "" || s == "." || s == ".." })
          {
            Ok("..") -> Error(InvalidPath("`..` in path: " <> path))
            Ok(_) -> Error(InvalidPath("empty or `.` segment: " <> path))
            Error(Nil) -> Ok(path)
          }
      }
  }
}

/// Check a path that must name something below the root.
pub fn check_child(path: String) -> Result(String, StorageError) {
  case check(path) {
    Ok("") -> Error(InvalidPath("the workspace root itself"))
    other -> other
  }
}
