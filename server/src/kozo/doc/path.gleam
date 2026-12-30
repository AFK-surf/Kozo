//// Document paths: `<folder>/<slug>.md` relative to the workspace root.

import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub const trash = ".trash"

pub const assets = "assets"

const forbidden = "/\\:*?\"<>|#%&{}$!'@+`=^~[]();,"

const max_slug = 80

/// A file or folder name made from free text: lower case, whitespace as `-`,
/// nothing a file system or URL trips over.  Letters of every script stay.
pub fn slugify(name: String) -> String {
  let slug =
    string.lowercase(string.trim(name))
    |> string.to_graphemes
    |> list.map(fn(g) {
      let control = case string.to_utf_codepoints(g) {
        [cp] -> string.utf_codepoint_to_int(cp) < 32
        _ -> False
      }
      case g {
        " " | "\t" | "\n" | "\r" | "\r\n" | "\u{3000}" | "\u{00a0}" -> "-"
        _ ->
          case control || string.contains(forbidden, g) {
            True -> ""
            False -> g
          }
      }
    })
    |> string.concat
    |> collapse_dashes
    |> strip(["-", "."])
    |> string.slice(0, max_slug)
    |> strip(["-", "."])
  case slug {
    "" -> "untitled"
    _ -> slug
  }
}

fn collapse_dashes(text: String) -> String {
  case string.contains(text, "--") {
    True -> collapse_dashes(string.replace(text, "--", "-"))
    False -> text
  }
}

fn strip(text: String, chars: List(String)) -> String {
  let starts = list.any(chars, string.starts_with(text, _))
  let ends = list.any(chars, string.ends_with(text, _))
  case text {
    "" -> ""
    _ if starts -> strip(string.drop_start(text, 1), chars)
    _ if ends -> strip(string.drop_end(text, 1), chars)
    _ -> text
  }
}

/// A folder path with every segment slugified; `""` is the root.  `.` and
/// `..` segments, hidden folders and the top-level `assets` are refused.
pub fn clean_folder(folder: String) -> Result(String, String) {
  let segments =
    string.replace(folder, "\\", "/")
    |> string.split("/")
    |> list.map(string.trim)
    |> list.filter(fn(s) { s != "" })
  use cleaned <- result.try(
    list.try_map(segments, fn(segment) {
      case string.starts_with(segment, ".") {
        True -> Error("folder names cannot start with a dot: " <> segment)
        False -> Ok(slugify(segment))
      }
    }),
  )
  case cleaned {
    [first, ..] if first == assets ->
      Error("the top-level folder `assets` holds media, not documents")
    _ -> Ok(string.join(cleaned, "/"))
  }
}

pub fn join(folder: String, name: String) -> String {
  case folder {
    "" -> name
    _ -> folder <> "/" <> name
  }
}

/// `#(folder, file name)`.
pub fn split(path: String) -> #(String, String) {
  case list.reverse(string.split(path, "/")) {
    [name] -> #("", name)
    [name, ..folders] -> #(string.join(list.reverse(folders), "/"), name)
    [] -> #("", "")
  }
}

/// The file name without `.md`.
pub fn stem(path: String) -> String {
  let name = split(path).1
  case string.ends_with(string.lowercase(name), ".md") {
    True -> string.drop_end(name, 3)
    False -> name
  }
}

/// Whether a path names a document: a `.md` file outside hidden folders and
/// outside the top-level `assets`.
pub fn is_doc(path: String) -> Bool {
  let segments = string.split(path, "/")
  let hidden =
    list.any(segments, fn(s) {
      s == "" || s == ".." || string.starts_with(s, ".")
    })
  let in_assets = case segments {
    [first, _, ..] -> first == assets
    _ -> False
  }
  !hidden && !in_assets && string.ends_with(string.lowercase(path), ".md")
}

/// A document path a client may name, or why not.
pub fn check(path: String) -> Result(String, String) {
  let odd =
    string.contains(path, "\\")
    || string.contains(path, "\u{0}")
    || string.contains(path, "\n")
    || string.contains(path, "\r")
  case is_doc(path) && !odd {
    True -> Ok(path)
    False ->
      Error(
        "not a document path (a .md file outside hidden folders and assets/): "
        <> path,
      )
  }
}

/// Whether `path` is `folder` itself or inside it (`""` holds everything).
pub fn within(path: String, folder: String) -> Bool {
  folder == "" || string.starts_with(path, folder <> "/")
}

/// `<folder>/<slug>.md`, or with `-2`, `-3`, ... while `taken` says the path
/// (compared without regard to case, as macOS does) is in use.
pub fn unique(
  taken: fn(String) -> Result(Bool, e),
  folder: String,
  slug: String,
) -> Result(String, e) {
  unique_from(taken, folder, slug, 1)
}

fn unique_from(
  taken: fn(String) -> Result(Bool, e),
  folder: String,
  slug: String,
  n: Int,
) -> Result(String, e) {
  let name = case n {
    1 -> slug
    _ -> slug <> "-" <> int.to_string(n)
  }
  let path = join(folder, name <> ".md")
  use is_taken <- result.try(taken(path))
  case is_taken {
    True -> unique_from(taken, folder, slug, n + 1)
    False -> Ok(path)
  }
}

/// A folder a client may name, without leading or trailing slashes; `""` is
/// the root.  Hidden folders, `..` and the top-level `assets` are refused.
/// Unlike `clean_folder` the names are taken as they are.
pub fn check_folder(folder: String) -> Result(String, String) {
  let segments =
    string.split(folder, "/")
    |> list.filter(fn(s) { s != "" })
  let bad =
    list.any(segments, fn(s) {
      string.starts_with(s, ".")
      || string.contains(s, "\\")
      || string.contains(s, "\u{0}")
    })
  case bad, segments {
    True, _ -> Error("not a document folder: " <> folder)
    False, [first, ..] if first == assets ->
      Error("the top-level folder `assets` holds media, not documents")
    False, _ -> Ok(string.join(segments, "/"))
  }
}

/// The full path of a listing entry of `dir`.  `Entry.path` may be the full
/// path or the bare name: both are understood.
pub fn child(dir: String, entry_path: String) -> String {
  let entry_path = case entry_path {
    "/" <> rest -> rest
    other -> other
  }
  case dir == "" || string.starts_with(entry_path, dir <> "/") {
    True -> entry_path
    False -> dir <> "/" <> entry_path
  }
}
