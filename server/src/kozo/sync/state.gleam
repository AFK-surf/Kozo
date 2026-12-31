//// A read view captures one complete, already published commit.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/doc/path
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/model as account
import kozo/store/workspace_record.{type Location}
import kozo/sync/content
import kozo/sync/data
import kozo/sync/head
import kozo/sync/model.{
  type Asset, type CommitPage, type Cursor, type Object, type Page, type Share,
  Page,
}
import kozo/sync/records.{type Commit}
import kozo/sync/tree

pub type View {
  View(
    space: Storage,
    publication: Storage,
    storage: Storage,
    location: Location,
    observed: head.Observed,
    commit: Commit,
  )
}

pub fn cursor(view: View) -> Cursor {
  view.commit.cursor
}

pub fn workspace(view: View) -> account.Workspace {
  view.commit.workspace
}

pub fn revision(view: View) -> Int {
  view.commit.revision
}

pub fn members_rev(view: View) -> Int {
  view.commit.members_rev
}

pub fn terminated(view: View) -> Bool {
  view.commit.terminated
}

pub fn probe(
  root: Storage,
  workspace_id: String,
) -> Result(Option(View), Problem) {
  use registered <- result.try(workspace_record.read(
    control.new(root),
    workspace_id,
  ))
  case registered {
    Some(workspace_record.Synced(location)) ->
      open_registered(root, workspace_id, location) |> result.map(Some)
    _ -> Ok(None)
  }
}

pub fn open_registered(
  root: Storage,
  workspace_id: String,
  location: Location,
) -> Result(View, Problem) {
  use space <- result.try(scoped(root, workspace_id))
  use _ <- result.try(head.compatible(space, location.format))
  use view <- result.try(open(space, location))
  case view.commit.workspace.id == workspace_id {
    True -> Ok(view)
    False ->
      Error(data.corrupt("registered workspace id differs from its publication"))
  }
}

pub fn scoped(root: Storage, workspace_id: String) -> Result(Storage, Problem) {
  case account.valid_workspace_id(workspace_id) {
    True -> Ok(port.scoped(root, account.workspace_files(workspace_id)))
    False -> Error(problem.Missing("no such workspace"))
  }
}

pub fn open(space: Storage, location: Location) -> Result(View, Problem) {
  let publication = head.content(space, location)
  use observed <- result.try(head.observe(publication, location.format))
  let storage = head.payload(publication, observed.pointer.cursor.epoch)
  use commit <- result.try(read_commit(storage, observed.pointer.reference))
  case
    commit.cursor == observed.pointer.cursor
    && commit.parent == observed.pointer.parent
  {
    True -> Ok(View(space, publication, storage, location, observed, commit))
    False -> Error(data.corrupt("pointer does not describe its commit"))
  }
}

pub fn read_commit(
  storage: Storage,
  reference: String,
) -> Result(Commit, Problem) {
  use bytes <- result.try(data.get(storage, "commits", reference))
  data.decode(bytes, records.commit_decoder())
}

pub fn at_sequence(view: View, seq: Int) -> Result(View, Problem) {
  case seq == view.commit.cursor.seq, seq >= 1 && seq < view.commit.cursor.seq {
    True, _ -> Ok(view)
    _, False -> Error(problem.Conflict("sync history unavailable"))
    _, True -> {
      let key = "sequence/" <> content.sequence(seq)
      use reference <- result.try(tree.get(
        view.storage,
        view.commit.history,
        key,
      ))
      use reference <- result.try(option.to_result(
        reference,
        data.corrupt("missing commit in published ancestry"),
      ))
      use commit <- result.try(read_commit(view.storage, reference))
      case commit.cursor.seq == seq {
        True -> Ok(View(..view, commit:))
        False -> Error(data.corrupt("history sequence mismatch"))
      }
    }
  }
}

pub fn verify_cursor(view: View, requested: Cursor) -> Result(Nil, Problem) {
  checked_view(view, requested) |> result.map(fn(_) { Nil })
}

pub fn checked_view(view: View, requested: Cursor) -> Result(View, Problem) {
  use historical <- result.try(at_sequence(view, requested.seq))
  case historical.commit.cursor == requested {
    True -> Ok(historical)
    False -> Error(problem.Conflict("sync commit identity mismatch"))
  }
}

pub fn current(
  root: Storage,
  workspace_id: String,
  actor: model.Actor,
  min: account.Role,
) -> Result(View, Problem) {
  use _ <- result.try(actor.revalidate())
  use view <- result.try(require_view(root, workspace_id))
  use _ <- result.map(authorize(view, actor, min))
  view
}

pub fn require_view(
  root: Storage,
  workspace_id: String,
) -> Result(View, Problem) {
  use view <- result.try(probe(root, workspace_id))
  option.to_result(view, problem.Conflict("sync_not_enabled"))
}

pub fn authorize(
  view: View,
  actor: model.Actor,
  min: account.Role,
) -> Result(Nil, Problem) {
  use _ <- result.try(not_terminated(view))
  case account.membership(view.commit.workspace, actor.user_id) {
    Error(_) -> Error(problem.Missing("no such workspace"))
    Ok(member) ->
      case account.role_rank(member.role) >= account.role_rank(min) {
        True -> Ok(Nil)
        False -> Error(problem.Forbidden("insufficient workspace role"))
      }
  }
}

pub fn require_scope(
  actor: model.Actor,
  wanted: account.Scope,
) -> Result(Nil, Problem) {
  case list.contains(actor.scopes, wanted) {
    True -> Ok(Nil)
    False ->
      Error(problem.Forbidden(
        "this credential lacks " <> account.scope_name(wanted),
      ))
  }
}

pub fn not_terminated(view: View) -> Result(Nil, Problem) {
  case view.commit.terminated {
    True -> Error(problem.Missing("no such workspace"))
    False -> Ok(Nil)
  }
}

pub fn historical(
  root: Storage,
  workspace_id: String,
  actor: model.Actor,
  at: Cursor,
) -> Result(View, Problem) {
  use _ <- result.try(require_scope(actor, account.ScopeRead))
  use current <- result.try(current(root, workspace_id, actor, account.Member))
  checked_view(current, at)
}

pub fn check_audience(
  view: View,
  expected: Int,
  target: Option(#(String, Int)),
) -> Result(Nil, Problem) {
  use _ <- result.try(check_members(view, expected))
  case target {
    None -> Ok(Nil)
    Some(#(id, expected)) -> {
      use object <- result.try(object(view, id))
      use _ <- result.try(live_object(view, object))
      check_share_audience(object, expected)
    }
  }
}

pub fn check_share_audience(
  item: Object,
  expected: Int,
) -> Result(Nil, Problem) {
  case
    item.share_expanded_rev >= 0 && item.share_expanded_rev <= item.share_rev
  {
    False -> Error(data.corrupt("invalid document audience expansion version"))
    True ->
      case expected >= item.share_expanded_rev && expected <= item.share_rev {
        True -> Ok(Nil)
        False -> Error(problem.Conflict("share audience changed"))
      }
  }
}

pub const members_expanded_key = "members-expanded"

pub fn members_expanded_rev(view: View) -> Result(Int, Problem) {
  use value <- result.try(raw(view, members_expanded_key))
  case value {
    None -> Ok(view.commit.members_rev)
    Some(value) -> {
      use version <- result.try(
        int.parse(value)
        |> result.replace_error(data.corrupt(
          "invalid audience expansion version",
        )),
      )
      case version > 0 && version <= view.commit.members_rev {
        True -> Ok(version)
        False ->
          Error(data.corrupt(
            "audience expansion is outside published membership history",
          ))
      }
    }
  }
}

fn check_members(view: View, expected: Int) -> Result(Nil, Problem) {
  case expected == view.commit.members_rev {
    True -> Ok(Nil)
    False -> {
      use widened <- result.try(members_expanded_rev(view))
      case expected >= widened && expected < view.commit.members_rev {
        False -> Error(problem.Conflict("workspace audience changed"))
        True -> {
          use earlier <- result.try(at_sequence(view, expected))
          case earlier.commit.members_rev == expected {
            True -> Ok(Nil)
            False -> Error(problem.Conflict("workspace audience changed"))
          }
        }
      }
    }
  }
}

pub fn segment(value: String) -> String {
  bit_array.from_string(value) |> bit_array.base16_encode |> string.lowercase
}

pub fn object_key(id: String) -> String {
  "object/" <> segment(id)
}

pub fn children_prefix(parent: String) -> String {
  "child/" <> segment(parent) <> "/"
}

pub fn child_key(parent: String, name: String) -> String {
  children_prefix(parent) <> segment(string.lowercase(name))
}

pub fn trash_key(id: String) -> String {
  "trash/" <> segment(id)
}

pub fn trash_origin_key(id: String) -> String {
  "trash-origin/" <> segment(id)
}

pub fn trash_origin(view: View, id: String) -> Result(Option(String), Problem) {
  raw(view, trash_origin_key(id))
}

pub fn asset_key(hash: String, ext: String) -> String {
  "asset/" <> segment(hash) <> "/" <> segment(ext)
}

pub fn asset_version_key(hash: String, ext: String) -> String {
  "asset-version/" <> segment(hash) <> "/" <> segment(ext)
}

pub fn retained_asset_key(hash: String, ext: String) -> String {
  "asset-retained/" <> segment(hash) <> "/" <> segment(ext)
}

pub fn retained_assets(
  view: View,
  after: Option(String),
  limit: Int,
) -> Result(Page(Asset), Problem) {
  page(
    view.storage,
    view.commit.records,
    "asset-retained/",
    after,
    limit,
    fn(row) { value(row.1, records.asset_decoder()) },
  )
}

pub fn asset_reference_prefix(hash: String, ext: String) -> String {
  "asset-ref/" <> segment(hash) <> "/" <> segment(ext) <> "/"
}

pub fn asset_reference_key(
  object_id: String,
  hash: String,
  ext: String,
) -> String {
  asset_reference_prefix(hash, ext) <> segment(object_id)
}

pub fn missing_asset_reference_key(
  object_id: String,
  hash: String,
  ext: String,
) -> String {
  "missing-asset-ref/"
  <> segment(object_id)
  <> "/"
  <> segment(hash)
  <> "/"
  <> segment(ext)
}

/// A legacy reference kept verbatim without granting access to a later
/// asset with the same key.
pub fn document_missing_asset(
  view: View,
  object_id: String,
  hash: String,
  ext: String,
) -> Result(Bool, Problem) {
  use value <- result.map(raw(
    view,
    missing_asset_reference_key(object_id, hash, ext),
  ))
  value == Some(object_id)
}

pub fn document_references_asset(
  view: View,
  object_id: String,
  hash: String,
  ext: String,
) -> Result(Bool, Problem) {
  let key = asset_reference_key(object_id, hash, ext)
  use value <- result.map(raw(view, key))
  value == Some(object_id)
}

pub fn receipt_owner(key: String) -> Option(String) {
  case string.split(key, "/") {
    ["replica", user, _, "receipt", _] | ["independent", user, _, "receipt"] ->
      Some(user)
    _ -> None
  }
}

pub fn receipt_device(key: String) -> Option(String) {
  case string.split(key, "/") {
    ["replica", _, device, "receipt", _] -> Some(device)
    _ -> None
  }
}

pub fn receipt_row(view: View, key: String) -> Result(Option(String), Problem) {
  tree.get(view.storage, view.commit.receipts, key)
}

pub fn share_key(token: String) -> String {
  "share/" <> data.hash(<<token:utf8>>)
}

pub fn document_shares_prefix(id: String) -> String {
  "doc-share/" <> segment(id) <> "/"
}

pub fn body_key(hash: String) -> String {
  "body/" <> hash
}

pub fn raw(view: View, key: String) -> Result(Option(String), Problem) {
  tree.get(view.storage, view.commit.records, key)
}

pub fn value(text: String, decoder: Decoder(a)) -> Result(a, Problem) {
  data.decode(bit_array.from_string(text), decoder)
}

pub fn decoded(
  view: View,
  key: String,
  decoder: Decoder(a),
  label: String,
) -> Result(a, Problem) {
  use text <- result.try(raw(view, key))
  use text <- result.try(option.to_result(text, problem.Missing(label)))
  value(text, decoder)
}

pub fn receipt_integer(view: View, key: String) -> Result(Int, Problem) {
  use value <- result.try(receipt_row(view, key))
  parse_integer(value)
}

fn parse_integer(value: Option(String)) -> Result(Int, Problem) {
  case value {
    None -> Ok(0)
    Some(text) ->
      int.parse(text) |> result.replace_error(data.corrupt("invalid version"))
  }
}

pub fn object(view: View, id: String) -> Result(Object, Problem) {
  decoded(view, object_key(id), records.object_decoder(), "no such sync object")
}

pub fn at_path(view: View, path: String) -> Result(Object, Problem) {
  descend(view, "", string.split(path, "/"))
}

fn descend(
  view: View,
  parent: String,
  names: List(String),
) -> Result(Object, Problem) {
  case names {
    [] | ["", ..] -> Error(problem.Missing("no such sync object"))
    [name, ..rest] -> {
      use id <- result.try(raw(view, child_key(parent, name)))
      use id <- result.try(option.to_result(
        id,
        problem.Missing("no such sync object"),
      ))
      case rest {
        [] -> object(view, id)
        _ -> descend(view, id, rest)
      }
    }
  }
}

pub fn path_of(view: View, id: String) -> Result(String, Problem) {
  use item <- result.try(object(view, id))
  case item.deleted_at {
    None -> walk(object(view, _), item, [], [])
    Some(_) -> {
      use origin <- result.try(trash_origin(view, id))
      option.to_result(origin, problem.Missing("original location is unknown"))
    }
  }
}

pub fn parent_path(view: View, id: String) -> Result(String, Problem) {
  path_to_folder(object(view, _), id)
}

fn path_to_folder(
  lookup: fn(String) -> Result(Object, Problem),
  id: String,
) -> Result(String, Problem) {
  case id {
    "" -> Ok("")
    _ -> {
      use folder <- result.try(lookup(id))
      case folder.kind {
        model.Folder -> walk(lookup, folder, [], [])
        model.Document -> Error(data.corrupt("parent is not a folder"))
      }
    }
  }
}

fn walk(
  lookup: fn(String) -> Result(Object, Problem),
  item: Object,
  names: List(String),
  visited: List(String),
) -> Result(String, Problem) {
  case item.deleted_at, item.parent, list.contains(visited, item.id) {
    Some(_), _, _ -> Error(problem.Missing("no such sync object"))
    _, _, True -> Error(data.corrupt("directory cycle"))
    _, "", False -> Ok(string.join([item.name, ..names], "/"))
    _, parent, False -> {
      use parent <- result.try(lookup(parent))
      walk(lookup, parent, [item.name, ..names], [item.id, ..visited])
    }
  }
}

pub fn live_object(view: View, item: Object) -> Result(Nil, Problem) {
  walk(object(view, _), item, [], []) |> result.map(fn(_) { Nil })
}

pub fn children(
  view: View,
  parent: String,
  after: Option(String),
  limit: Int,
) -> Result(Page(Object), Problem) {
  let check = case parent {
    "" -> Ok(Nil)
    _ -> {
      use item <- result.try(object(view, parent))
      case item.kind {
        model.Folder -> live_object(view, item)
        model.Document -> Error(problem.Missing("no such sync folder"))
      }
    }
  }
  use _ <- result.try(check)
  page(
    view.storage,
    view.commit.records,
    children_prefix(parent),
    after,
    limit,
    fn(row) { object(view, row.1) },
  )
}

pub fn objects(
  view: View,
  after: Option(String),
  limit: Int,
) -> Result(Page(Object), Problem) {
  page(view.storage, view.commit.records, "object/", after, limit, fn(row) {
    value(row.1, records.object_decoder())
  })
}

pub type ObjectEntry {
  ObjectEntry(object: Object, path: Option(String), body_index: Option(String))
}

/// Resolve page entries from one published root. Batch index rows and load
/// each ancestor once, reusing objects that the caller already read.
pub fn object_entries(
  view: View,
  items: List(Object),
  include_body: fn(Object) -> Bool,
) -> Result(List(ObjectEntry), Problem) {
  let requested =
    list.map(items, fn(item) {
      let body = case item.kind == model.Document && include_body(item) {
        True -> Some(body_key(item.body_hash))
        False -> None
      }
      #(item, body)
    })
  let keys =
    list.flat_map(requested, fn(request) {
      let #(item, body) = request
      let origin = case item.deleted_at {
        Some(_) -> [trash_origin_key(item.id)]
        None -> []
      }
      case body {
        Some(key) -> [key, ..origin]
        None -> origin
      }
    })
  let known = dict.from_list(list.map(items, fn(item) { #(item.id, item) }))
  use #(rows, known) <- result.try(load_ancestors(view, items, keys, known))
  let lookup = fn(id) {
    dict.get(known, id)
    |> result.replace_error(data.corrupt("missing published parent"))
  }
  use #(entries, _) <- result.map(
    list.try_fold(requested, #([], dict.new()), fn(acc, request) {
      let #(entries, parent_paths) = acc
      let #(item, body) = request
      use body_index <- result.try(case body {
        None -> Ok(None)
        Some(key) ->
          dict.get(rows, key)
          |> result.replace_error(data.corrupt("missing published body index"))
          |> result.map(Some)
      })
      use #(position, parent_paths) <- result.map(
        case item.deleted_at, item.parent {
          Some(_), _ ->
            Ok(#(
              option.from_result(dict.get(rows, trash_origin_key(item.id))),
              parent_paths,
            ))
          None, "" -> Ok(#(Some(item.name), parent_paths))
          None, parent -> {
            let parent_path = case dict.get(parent_paths, parent) {
              Ok(found) -> Ok(found)
              Error(_) -> path_to_folder(lookup, parent)
            }
            use parent_path <- result.map(parent_path)
            #(
              Some(path.join(parent_path, item.name)),
              dict.insert(parent_paths, parent, parent_path),
            )
          }
        },
      )
      #([ObjectEntry(item, position, body_index), ..entries], parent_paths)
    }),
  )
  list.reverse(entries)
}

fn load_ancestors(
  view: View,
  items: List(Object),
  keys: List(String),
  known: Dict(String, Object),
) -> Result(#(Dict(String, String), Dict(String, Object)), Problem) {
  let parents =
    list.filter_map(items, fn(item) {
      case
        item.deleted_at == None
        && item.parent != ""
        && !dict.has_key(known, item.parent)
      {
        True -> Ok(item.parent)
        False -> Error(Nil)
      }
    })
    |> list.unique
  use rows <- result.try(tree.get_many(
    view.storage,
    view.commit.records,
    list.append(keys, list.map(parents, object_key)),
  ))
  case parents {
    [] -> Ok(#(rows, known))
    _ -> {
      use loaded <- result.try(
        list.try_map(parents, fn(parent) {
          use encoded <- result.try(
            dict.get(rows, object_key(parent))
            |> result.replace_error(data.corrupt("missing published parent")),
          )
          use item <- result.try(value(encoded, records.object_decoder()))
          case item.id == parent {
            True -> Ok(item)
            False -> Error(data.corrupt("published parent identity differs"))
          }
        }),
      )
      let known =
        list.fold(loaded, known, fn(known, item) {
          dict.insert(known, item.id, item)
        })
      use #(_, known) <- result.map(load_ancestors(view, loaded, [], known))
      #(rows, known)
    }
  }
}

pub fn trash(
  view: View,
  after: Option(String),
  limit: Int,
) -> Result(Page(Object), Problem) {
  page(view.storage, view.commit.records, "trash/", after, limit, fn(row) {
    object(view, row.1)
  })
}

pub fn asset(
  view: View,
  hash: String,
  extension: String,
) -> Result(Asset, Problem) {
  use current <- result.try(raw(view, asset_key(hash, extension)))
  case current {
    Some(encoded) -> value(encoded, records.asset_decoder())
    None ->
      decoded(
        view,
        retained_asset_key(hash, extension),
        records.asset_decoder(),
        "no such published asset",
      )
  }
}

pub fn asset_by_hash(view: View, hash: String) -> Result(Asset, Problem) {
  let prefix = "asset/" <> segment(hash) <> "/"
  use rows <- result.try(tree.scan(
    view.storage,
    view.commit.records,
    prefix,
    None,
    1,
  ))
  case rows {
    [row] -> value(row.1, records.asset_decoder())
    _ -> Error(problem.Missing("no such published asset"))
  }
}

pub fn assets(
  view: View,
  after: Option(String),
  limit: Int,
) -> Result(Page(Asset), Problem) {
  page(view.storage, view.commit.records, "asset/", after, limit, fn(row) {
    value(row.1, records.asset_decoder())
  })
}

pub fn body(view: View, object_id: String) -> Result(BitArray, Problem) {
  use object <- result.try(object(view, object_id))
  read_body(view, object, object.body_hash, 0, object.size)
}

pub fn body_range(
  view: View,
  object_id: String,
  expected: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, Problem) {
  use object <- result.try(object(view, object_id))
  read_body(view, object, expected, offset, length)
}

fn read_body(
  view: View,
  object: Object,
  expected: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, Problem) {
  case
    object.kind == model.Document
    && object.body_hash == expected
    && data.is_hash(expected)
  {
    False -> Error(problem.Missing("no such published body"))
    True -> {
      use index <- result.try(raw(view, body_key(expected)))
      use index <- result.try(option.to_result(
        index,
        data.corrupt("missing published body index"),
      ))
      content.range(view.storage, index, expected, object.size, offset, length)
    }
  }
}

pub fn share(view: View, token: String) -> Result(Share, Problem) {
  use _ <- result.try(not_terminated(view))
  decoded(view, share_key(token), records.share_decoder(), "no such share")
}

pub fn public_object(view: View, token: String) -> Result(Object, Problem) {
  use share <- result.try(share(view, token))
  use object <- result.try(object(view, share.target.id))
  case
    object.kind == model.Document
    && object.generation == share.target.generation
  {
    False -> Error(problem.Missing("no such share"))
    True -> {
      use _ <- result.map(live_object(view, object))
      object
    }
  }
}

pub fn commit_changes(
  view: View,
  seq: Int,
  after: Option(String),
  limit: Int,
) -> Result(CommitPage, Problem) {
  use pinned <- result.try(at_sequence(view, seq))
  changes(pinned, after, limit)
}

pub fn changes(
  view: View,
  after: Option(String),
  limit: Int,
) -> Result(CommitPage, Problem) {
  use changes <- result.map(
    page(view.storage, view.commit.changes, "change/", after, limit, fn(row) {
      value(row.1, records.change_decoder())
    }),
  )
  model.CommitPage(view.commit.cursor, view.commit.parent, changes)
}

pub fn page(
  storage: Storage,
  root: String,
  prefix: String,
  after: Option(String),
  limit: Int,
  decode: fn(#(String, String)) -> Result(a, Problem),
) -> Result(Page(a), Problem) {
  case limit >= 1 && limit <= 500 {
    False -> Error(problem.Invalid("sync limit must be between 1 and 500"))
    True -> {
      use rows <- result.try(tree.scan(storage, root, prefix, after, limit + 1))
      let shown = list.take(rows, limit)
      let next = case list.length(rows) > limit {
        True ->
          list.last(shown)
          |> result.map(fn(row) { row.0 })
          |> option.from_result
        False -> None
      }
      use items <- result.map(list.try_map(shown, decode))
      Page(items, next)
    }
  }
}
