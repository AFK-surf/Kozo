//// Immutable ordered pages. The key in an internal entry is the highest
//// key in its child. A batch rewrites each touched page once.

import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode.{type Decoder}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{Eq, Gt, Lt}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage}
import kozo/sync/data

pub const empty = ""

// Leave room for host transport framing within the 64 KiB page budget.
const page_bytes = 61_440

const page_base_bytes = 24

type Row =
  #(String, String)

pub type Edit {
  Edit(key: String, value: Option(String))
}

type Node {
  Node(leaf: Bool, rows: List(Row))
}

fn row_json(row: Row) -> json.Json {
  let #(key, value) = row
  json.array([key, value], json.string)
}

fn decoder() -> Decoder(Node) {
  let row = {
    use fields <- decode.then(decode.list(decode.string))
    case fields {
      [key, value] -> decode.success(#(key, value))
      _ -> decode.failure(#("", ""), "index row")
    }
  }
  use leaf <- decode.field("leaf", decode.bool)
  use rows <- decode.field("rows", decode.list(row))
  decode.success(Node(leaf, rows))
}

fn load(storage: Storage, reference: String) -> Result(Node, Problem) {
  use bytes <- result.try(data.get(storage, "pages", reference))
  decode_page(bytes)
}

fn decode_page(bytes: BitArray) -> Result(Node, Problem) {
  case bit_array.byte_size(bytes) <= page_bytes {
    True -> data.decode(bytes, decoder())
    False -> Error(data.corrupt("oversize index page"))
  }
}

fn save(storage: Storage, leaf: Bool, rows: List(Row)) -> Result(Row, Problem) {
  let bytes =
    data.bytes(
      json.object([
        #("leaf", json.bool(leaf)),
        #("rows", json.array(rows, row_json)),
      ]),
    )
  use highest <- result.try(
    list.last(rows) |> result.replace_error(data.corrupt("empty index page")),
  )
  case bit_array.byte_size(bytes) <= page_bytes {
    False -> Error(data.corrupt("oversize index page"))
    True -> {
      use reference <- result.map(data.put(storage, "pages", bytes))
      #(highest.0, reference)
    }
  }
}

pub fn get(
  storage: Storage,
  root: String,
  key: String,
) -> Result(Option(String), Problem) {
  case root {
    "" -> Ok(None)
    _ -> {
      use node <- result.try(load(storage, root))
      case node.leaf {
        True ->
          list.find(node.rows, fn(row) { row.0 == key })
          |> result.map(fn(row) { row.1 })
          |> option.from_result
          |> Ok
        False ->
          case
            list.find(node.rows, fn(row) { string.compare(row.0, key) != Lt })
          {
            Ok(child) -> get(storage, child.1, key)
            Error(_) -> Ok(None)
          }
      }
    }
  }
}

/// Read several point keys from a fixed index, loading each shared page once.
pub fn get_many(
  storage: Storage,
  root: String,
  keys: List(String),
) -> Result(dict.Dict(String, String), Problem) {
  lookup_many(
    storage,
    root,
    list.sort(list.unique(keys), string.compare),
    dict.new(),
  )
}

fn lookup_many(
  storage: Storage,
  reference: String,
  keys: List(String),
  found: dict.Dict(String, String),
) -> Result(dict.Dict(String, String), Problem) {
  case reference, keys {
    "", _ | _, [] -> Ok(found)
    _, _ -> {
      use node <- result.try(load(storage, reference))
      case node.leaf {
        True -> {
          let wanted = dict.from_list(list.map(keys, fn(key) { #(key, Nil) }))
          Ok(
            list.fold(node.rows, found, fn(found, row) {
              case dict.has_key(wanted, row.0) {
                True -> dict.insert(found, row.0, row.1)
                False -> found
              }
            }),
          )
        }
        False -> lookup_children(storage, node.rows, keys, found)
      }
    }
  }
}

fn lookup_children(
  storage: Storage,
  children: List(Row),
  keys: List(String),
  found: dict.Dict(String, String),
) -> Result(dict.Dict(String, String), Problem) {
  case children, keys {
    [], _ | _, [] -> Ok(found)
    [#(highest, reference), ..children], _ -> {
      let #(selected, remaining) =
        list.split_while(keys, fn(key) { string.compare(key, highest) != Gt })
      use found <- result.try(lookup_many(storage, reference, selected, found))
      lookup_children(storage, children, remaining, found)
    }
  }
}

pub fn update(
  storage: Storage,
  root: String,
  changes: List(Edit),
) -> Result(String, Problem) {
  let sorted =
    list.fold(changes, dict.new(), fn(acc, edit) {
      dict.insert(acc, edit.key, edit)
    })
    |> dict.values
    |> list.sort(fn(a, b) { string.compare(a.key, b.key) })
  case sorted {
    [] -> Ok(root)
    _ -> {
      use rows <- result.try(rewrite(storage, root, sorted))
      make_root(storage, rows)
    }
  }
}

fn make_root(storage: Storage, children: List(Row)) -> Result(String, Problem) {
  case children {
    [] -> Ok(empty)
    [child] -> Ok(child.1)
    _ -> {
      use nodes <- result.try(save_pages(storage, False, children))
      make_root(storage, nodes)
    }
  }
}

fn rewrite(
  storage: Storage,
  reference: String,
  changes: List(Edit),
) -> Result(List(Row), Problem) {
  let node = case reference {
    "" -> Ok(Node(True, []))
    _ -> load(storage, reference)
  }
  use node <- result.try(node)
  let rows = case node.leaf {
    True -> Ok(merge(node.rows, changes, []))
    False -> rewrite_children(storage, node.rows, changes, [])
  }
  use rows <- result.try(rows)
  save_pages(storage, node.leaf, rows)
}

fn edits_before(
  changes: List(Edit),
  high: String,
  taken: List(Edit),
) -> #(List(Edit), List(Edit)) {
  case changes {
    [edit, ..tail] ->
      case string.compare(edit.key, high) {
        Gt -> #(list.reverse(taken), changes)
        _ -> edits_before(tail, high, [edit, ..taken])
      }
    [] -> #(list.reverse(taken), [])
  }
}

fn rewrite_children(
  storage: Storage,
  children: List(Row),
  changes: List(Edit),
  acc: List(Row),
) -> Result(List(Row), Problem) {
  case children, changes {
    _, [] -> Ok(list.reverse(acc) |> list.append(children))
    [], _ -> Error(data.corrupt("index branch has no child"))
    [child], _ -> {
      use updated <- result.map(rewrite(storage, child.1, changes))
      list.reverse(acc) |> list.append(updated)
    }
    [child, ..tail], _ -> {
      let #(here, later) = edits_before(changes, child.0, [])
      let updated = case here {
        [] -> Ok([child])
        _ -> rewrite(storage, child.1, here)
      }
      use updated <- result.try(updated)
      let acc = list.fold(updated, acc, fn(acc, row) { [row, ..acc] })
      rewrite_children(storage, tail, later, acc)
    }
  }
}

fn with_edit(acc: List(Row), change: Edit) -> List(Row) {
  case change.value {
    Some(value) -> [#(change.key, value), ..acc]
    None -> acc
  }
}

fn merge(rows: List(Row), edits: List(Edit), acc: List(Row)) -> List(Row) {
  case rows, edits {
    _, [] -> list.reverse(acc) |> list.append(rows)
    [], [edit, ..next] -> merge([], next, with_edit(acc, edit))
    [row, ..tail], [edit, ..next] ->
      case string.compare(row.0, edit.key) {
        Lt -> merge(tail, edits, [row, ..acc])
        Eq -> merge(tail, next, with_edit(acc, edit))
        Gt -> merge(rows, next, with_edit(acc, edit))
      }
  }
}

fn save_pages(
  storage: Storage,
  leaf: Bool,
  rows: List(Row),
) -> Result(List(Row), Problem) {
  let with_size =
    list.map(rows, fn(row) {
      #(row, string.code_unit_size(json.to_string(row_json(row))) + 1)
    })
  let total =
    list.fold(with_size, page_base_bytes, fn(size, row) { size + row.1 })
  case total <= page_bytes {
    True ->
      case rows {
        [] -> Ok([])
        _ -> save(storage, leaf, rows) |> result.map(fn(row) { [row] })
      }
    False -> {
      // Split at a byte-weighted midpoint so appends keep room on both sides.
      let aim = int_min(page_bytes, total / 2)
      use groups <- result.try(group(with_size, aim, page_base_bytes, [], []))
      list.try_map(groups, save(storage, leaf, _))
    }
  }
}

fn int_min(a: Int, b: Int) -> Int {
  case a < b {
    True -> a
    False -> b
  }
}

fn group(
  rows: List(#(Row, Int)),
  target: Int,
  size: Int,
  current: List(Row),
  acc: List(List(Row)),
) -> Result(List(List(Row)), Problem) {
  case rows, current {
    [], [] -> Ok(list.reverse(acc))
    [], _ -> Ok(list.reverse([list.reverse(current), ..acc]))
    [#(_, weight), ..], _ if weight + page_base_bytes > page_bytes ->
      Error(data.corrupt("index entry exceeds page size"))
    [#(row, weight), ..tail], [] ->
      group(tail, target, size + weight, [row], acc)
    [#(row, weight), ..tail], _ ->
      case size + weight > target {
        True ->
          group(tail, target, page_base_bytes + weight, [row], [
            list.reverse(current),
            ..acc
          ])
        False -> group(tail, target, size + weight, [row, ..current], acc)
      }
  }
}

/// Keys are ASCII with escaped components, allowing a bounded prefix range.
/// Returns at most limit rows. The caller requests an extra row for paging.
pub fn scan(
  storage: Storage,
  root: String,
  prefix: String,
  after: Option(String),
  limit: Int,
) -> Result(List(Row), Problem) {
  let lower = option.unwrap(after, prefix)
  // All keys use ASCII and namespaces end in '/'. DEL is higher than
  // every permitted key byte, including the tilde.
  let upper = prefix <> "\u{007f}"
  case after {
    Some(value) if value == "" -> Error(problem.Invalid("invalid sync page key"))
    Some(value) -> {
      case string.starts_with(value, prefix) {
        True -> scan_between(storage, root, lower, upper, limit)
        False -> Error(problem.Invalid("invalid sync page key"))
      }
    }
    None -> scan_between(storage, root, lower, upper, limit)
  }
}

fn scan_between(
  storage: Storage,
  root: String,
  lower: String,
  upper: String,
  limit: Int,
) -> Result(List(Row), Problem) {
  case root == "" || limit <= 0 {
    True -> Ok([])
    False -> {
      use #(_, rows) <- result.map(
        collect(storage, root, lower, upper, limit, []),
      )
      list.reverse(rows)
    }
  }
}

fn collect(
  storage: Storage,
  reference: String,
  lower: String,
  upper: String,
  remaining: Int,
  acc: List(Row),
) -> Result(#(Int, List(Row)), Problem) {
  use node <- result.try(load(storage, reference))
  case node.leaf {
    True -> Ok(collect_rows(node.rows, lower, upper, remaining, acc))
    False -> collect_children(storage, node.rows, lower, upper, remaining, acc)
  }
}

fn collect_rows(
  rows: List(Row),
  lower: String,
  upper: String,
  remaining: Int,
  acc: List(Row),
) -> #(Int, List(Row)) {
  case rows, remaining {
    [], _ | _, 0 -> #(remaining, acc)
    [row, ..tail], _ ->
      case string.compare(row.0, lower), string.compare(row.0, upper) {
        Gt, Lt -> collect_rows(tail, lower, upper, remaining - 1, [row, ..acc])
        _, Lt -> collect_rows(tail, lower, upper, remaining, acc)
        _, _ -> #(remaining, acc)
      }
  }
}

fn collect_children(
  storage: Storage,
  rows: List(Row),
  lower: String,
  upper: String,
  remaining: Int,
  acc: List(Row),
) -> Result(#(Int, List(Row)), Problem) {
  case rows, remaining {
    [], _ | _, 0 -> Ok(#(remaining, acc))
    [row, ..tail], _ ->
      case string.compare(row.0, lower) {
        Lt | Eq -> collect_children(storage, tail, lower, upper, remaining, acc)
        Gt -> {
          use #(remaining, acc) <- result.try(collect(
            storage,
            row.1,
            lower,
            upper,
            remaining,
            acc,
          ))
          case string.compare(row.0, upper) {
            Lt -> collect_children(storage, tail, lower, upper, remaining, acc)
            _ -> Ok(#(remaining, acc))
          }
        }
      }
  }
}

/// Visit verified rows for manifest iteration. The same traversal supplies
/// encoded pages for backup and reachability checks.
pub fn visit(
  storage: Storage,
  root: String,
  initial: a,
  page: fn(a, String) -> Result(#(a, Bool), Problem),
  row: fn(a, #(String, String)) -> Result(a, Problem),
) -> Result(a, Problem) {
  walk(storage, root, initial, page, fn(state, _, _, rows) {
    list.try_fold(rows, state, row)
  })
}

pub fn fold_pages(
  storage: Storage,
  root: String,
  initial: a,
  seen: fn(a, String) -> Bool,
  visit: fn(a, String, BitArray, List(#(String, String))) -> Result(a, Problem),
) -> Result(a, Problem) {
  walk(
    storage,
    root,
    initial,
    fn(state, reference) { Ok(#(state, !seen(state, reference))) },
    visit,
  )
}

fn walk(
  storage: Storage,
  root: String,
  initial: a,
  enter: fn(a, String) -> Result(#(a, Bool), Problem),
  visit: fn(a, String, BitArray, List(#(String, String))) -> Result(a, Problem),
) -> Result(a, Problem) {
  case root {
    "" -> Ok(initial)
    _ -> {
      use #(state, descend) <- result.try(enter(initial, root))
      case descend {
        False -> Ok(state)
        True -> {
          use bytes <- result.try(data.get(storage, "pages", root))
          use node <- result.try(decode_page(bytes))
          case node.leaf {
            True -> visit(state, root, bytes, node.rows)
            False -> {
              use state <- result.try(visit(state, root, bytes, []))
              list.try_fold(node.rows, state, fn(state, child) {
                walk(storage, child.1, state, enter, visit)
              })
            }
          }
        }
      }
    }
  }
}
