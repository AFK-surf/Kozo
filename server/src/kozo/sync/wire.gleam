//// REST and MCP share these decoders and projections. Page tokens bind
//// the untrusted position to the principal, workspace and pinned history.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/auth/signing
import kozo/doc/path
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/model as account
import kozo/sync/content
import kozo/sync/data
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/inventory
import kozo/sync/model.{type Actor, type Cursor}
import kozo/sync/operations
import kozo/sync/records
import kozo/sync/state
import kozo/sync/tree

type Args =
  Dict(String, Dynamic)

type Token {
  Token(
    mode: String,
    user: String,
    workspace: String,
    members_rev: Int,
    pin: Cursor,
    base: Option(Cursor),
    phase: String,
    after: Option(String),
  )
}

type History {
  History(object_id: String, generation: Int, before: Option(Int))
}

fn history_decoder() -> Decoder(History) {
  use object_id <- decode.field("object_id", decode.string)
  use generation <- decode.field("generation", decode.int)
  use before <- decode.optional_field(
    "before",
    None,
    decode.optional(decode.int),
  )
  decode.success(History(object_id, generation, before))
}

fn present(args: Args, key: String, decoder: Decoder(a)) -> Result(a, Problem) {
  use value <- result.try(
    dict.get(args, key)
    |> result.replace_error(problem.Invalid("missing sync " <> key)),
  )
  decode.run(value, decoder)
  |> result.replace_error(problem.Invalid("invalid sync " <> key))
}

fn optional(
  args: Args,
  key: String,
  decoder: Decoder(a),
) -> Result(Option(a), Problem) {
  case dict.get(args, key) {
    Error(_) -> Ok(None)
    Ok(value) ->
      decode.run(value, decode.optional(decoder))
      |> result.replace_error(problem.Invalid("invalid sync " <> key))
  }
}

fn limit(args: Args, max_bytes: Int) -> Result(Int, Problem) {
  use value <- result.try(optional(args, "limit", decode.int))
  let wanted = option.unwrap(value, 100)
  case wanted >= 1 && wanted <= 500 && max_bytes > 1024 {
    True -> Ok(int.min(int.min(wanted, 100), int.max(1, max_bytes / 2048)))
    False -> Error(problem.Invalid("sync limit must be between 1 and 500"))
  }
}

fn sized(value: Json, max_bytes: Int) -> Result(Json, Problem) {
  case string.code_unit_size(json.to_string(value)) <= max_bytes {
    True -> Ok(value)
    False ->
      Error(problem.Invalid("sync response exceeds the deployment page budget"))
  }
}

fn token_json(value: Token) -> Json {
  json.object([
    #("protocol", json.string("kozo.sync.page.v1")),
    #("mode", json.string(value.mode)),
    #("user", json.string(value.user)),
    #("workspace", json.string(value.workspace)),
    #("members_rev", json.int(value.members_rev)),
    #("pin", head.cursor_json(value.pin)),
    #("base", json.nullable(value.base, head.cursor_json)),
    #("phase", json.string(value.phase)),
    #("after", json.nullable(value.after, json.string)),
  ])
}

fn token_decoder() -> Decoder(Token) {
  use protocol <- decode.field("protocol", decode.string)
  use mode <- decode.field("mode", decode.string)
  use user <- decode.field("user", decode.string)
  use workspace <- decode.field("workspace", decode.string)
  use members_rev <- decode.field("members_rev", decode.int)
  use pin <- decode.field("pin", head.cursor_decoder())
  use base <- decode.field("base", decode.optional(head.cursor_decoder()))
  use phase <- decode.field("phase", decode.string)
  use after <- decode.field("after", decode.optional(decode.string))
  let token = Token(mode, user, workspace, members_rev, pin, base, phase, after)
  case protocol {
    "kozo.sync.page.v1" -> decode.success(token)
    _ -> decode.failure(token, "sync page v1")
  }
}

fn ring(root: Storage) -> Result(signing.Keyring, Problem) {
  signing.load_or_create(control.new(root))
  |> result.map_error(problem.storage_problem)
}

fn load_token(
  root: Storage,
  args: Args,
  expected: Token,
) -> Result(Token, Problem) {
  use supplied <- result.try(optional(args, "page_token", decode.string))
  case supplied {
    None -> Ok(expected)
    Some(supplied) -> {
      use ring <- result.try(ring(root))
      use payload <- result.try(
        signing.verify(ring, supplied)
        |> result.replace_error(problem.Invalid("invalid sync page token")),
      )
      use token <- result.try(
        json.parse(payload, token_decoder())
        |> result.replace_error(problem.Invalid("invalid sync page token")),
      )
      case
        token.mode == expected.mode
        && token.user == expected.user
        && token.workspace == expected.workspace
        && token.members_rev == expected.members_rev
        && token.pin == expected.pin
        && token.base == expected.base
      {
        True -> Ok(token)
        False ->
          Error(problem.Invalid(
            "sync page token no longer matches the authorized page",
          ))
      }
    }
  }
}

fn next_token(root: Storage, token: Option(Token)) -> Result(Json, Problem) {
  case token {
    None -> Ok(json.null())
    Some(token) -> {
      use ring <- result.map(ring(root))
      signing.sign(ring, json.to_string(token_json(token))) |> json.string
    }
  }
}

type Entry {
  Entry(plain: Json, with_text: Option(Json))
}

fn bytes(value: Json) -> Int {
  string.code_unit_size(json.to_string(value))
}

fn within_budget(entries: List(Entry), remaining: Int) -> List(Json) {
  let #(_, entries) =
    list.fold(entries, #(remaining, []), fn(acc, entry) {
      let #(remaining, entries) = acc
      case entry.with_text, remaining > 0 {
        Some(full), True -> {
          let extra = bytes(full) - bytes(entry.plain)
          case extra <= remaining {
            True -> #(remaining - extra, [full, ..entries])
            False -> #(remaining, [entry.plain, ..entries])
          }
        }
        _, _ -> #(remaining, [entry.plain, ..entries])
      }
    })
  list.reverse(entries)
}

pub fn snapshot(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  args: Args,
  max_bytes: Int,
) -> Result(Json, Problem) {
  use _ <- result.try(state.require_scope(actor, account.ScopeRead))
  use current <- result.try(state.current(
    root,
    workspace_id,
    actor,
    account.Member,
  ))
  use limit <- result.try(limit(args, max_bytes))
  use at <- result.try(optional(args, "snapshot", head.cursor_decoder()))
  use history <- result.try(optional(args, "history", history_decoder()))
  case history {
    Some(history) ->
      history_snapshot(root, current, at, history, args, limit, max_bytes)
    None -> {
      let at = option.unwrap(at, state.cursor(current))
      use view <- result.try(state.checked_view(current, at))
      let expected =
        Token(
          "snapshot",
          actor.user_id,
          workspace_id,
          state.members_rev(current),
          at,
          None,
          "objects",
          None,
        )
      use token <- result.try(load_token(root, args, expected))
      snapshot_response(root, view, token, limit, max_bytes)
    }
  }
}

fn history_snapshot(
  root: Storage,
  current: state.View,
  at: Option(Cursor),
  request: History,
  args: Args,
  limit: Int,
  max_bytes: Int,
) -> Result(Json, Problem) {
  use token <- result.try(optional(args, "page_token", decode.string))
  use _ <- result.try(
    case token == None && { request.before == None || at != None } {
      True -> Ok(Nil)
      False ->
        Error(problem.Invalid(
          "history continuation requires its fixed snapshot and before cursor",
        ))
    },
  )
  use _ <- result.try(history_target(current, request))
  use view <- result.try(state.checked_view(
    current,
    option.unwrap(at, state.cursor(current)),
  ))
  use item <- result.try(history_target(view, request))
  let start = case request.before {
    None -> Ok(Some(item))
    Some(before) if before > 0 && before <= item.content_rev -> {
      use boundary <- result.try(state.at_sequence(view, before))
      use anchor <- result.try(state.object(boundary, item.id))
      case anchor.content_rev == before {
        True -> prior_revision(view, item.id, before)
        False ->
          Error(problem.Invalid("history before is not a document revision"))
      }
    }
    Some(_) -> Error(problem.Invalid("invalid history before revision"))
  }
  use start <- result.try(start)
  use keys <- result.try(ring(root))
  use #(versions, more) <- result.try(
    history_versions(view, keys, start, limit, []),
  )
  history_response(view, request, versions, more, max_bytes)
}

fn history_target(
  view: state.View,
  request: History,
) -> Result(model.Object, Problem) {
  use item <- result.try(state.object(view, request.object_id))
  case item.kind == model.Document && item.generation == request.generation {
    True -> Ok(item)
    False -> Error(problem.Missing("no such document generation"))
  }
}

fn prior_revision(
  view: state.View,
  id: String,
  content_rev: Int,
) -> Result(Option(model.Object), Problem) {
  case content_rev {
    1 -> Ok(None)
    _ if content_rev > 1 -> {
      use previous <- result.try(state.at_sequence(view, content_rev - 1))
      case state.object(previous, id) {
        Ok(item)
          if item.kind == model.Document && item.content_rev < content_rev
        -> Ok(Some(item))
        Error(problem.Missing(_)) -> Ok(None)
        Error(error) -> Error(error)
        Ok(_) -> Error(data.corrupt("invalid previous document revision"))
      }
    }
    _ -> Error(data.corrupt("invalid document revision"))
  }
}

fn history_versions(
  view: state.View,
  keys: signing.Keyring,
  item: Option(model.Object),
  remaining: Int,
  entries: List(#(Int, Entry)),
) -> Result(#(List(#(Int, Entry)), Bool), Problem) {
  case item, remaining {
    None, _ -> Ok(#(list.reverse(entries), False))
    Some(_), 0 -> Ok(#(list.reverse(entries), True))
    Some(item), _ -> {
      let revision = item.content_rev
      use source <- result.try(state.at_sequence(view, revision))
      use version <- result.try(state.object(source, item.id))
      use _ <- result.try(
        case
          version.kind == model.Document
          && version.content_rev == revision
          && version.body_hash == item.body_hash
        {
          True -> Ok(Nil)
          False ->
            Error(data.corrupt(
              "document revision does not match its committed source",
            ))
        },
      )
      use entry <- result.try(history_entry(source, keys, version))
      use previous <- result.try(prior_revision(view, item.id, revision))
      history_versions(view, keys, previous, remaining - 1, [
        #(revision, entry),
        ..entries
      ])
    }
  }
}

fn history_entry(
  view: state.View,
  keys: signing.Keyring,
  version: model.Object,
) -> Result(Entry, Problem) {
  let link = view.commit.receipt_link
  let owner = option.then(link, state.receipt_owner)
  let author =
    option.then(owner, fn(value) {
      bit_array.base16_decode(value)
      |> result.try(bit_array.to_string)
      |> option.from_result
    })
  let device = case owner, option.then(link, state.receipt_device) {
    Some(owner), Some(device) -> {
      let key =
        "kozo.sync.history.device.v1/"
        <> state.workspace(view).id
        <> "/"
        <> owner
        <> "/"
        <> device
      let signed = signing.sign(keys, key)
      let label = data.hash(<<signed:utf8>>) |> string.slice(0, 10)
      Some(label)
    }
    _, _ -> None
  }
  let body = case version.size <= content.inline_bytes {
    False -> Ok(None)
    True -> {
      let key = state.body_key(version.body_hash)
      use index <- result.try(state.raw(view, key))
      let rows = case index {
        Some(index) -> dict.insert(dict.new(), key, index)
        None -> dict.new()
      }
      object_text(version, rows, dict.new()) |> result.map(fn(text) { text.0 })
    }
  }
  use text <- result.map(body)
  let fields = [
    #("cursor", head.cursor_json(state.cursor(view))),
    #("content_rev", json.int(version.content_rev)),
    #("updated_at", json.int(version.updated_at)),
    #("author_id", json.nullable(author, json.string)),
    #("device_label", json.nullable(device, json.string)),
  ]
  body_entry(view, version, fields, text)
}

fn history_response(
  view: state.View,
  request: History,
  versions: List(#(Int, Entry)),
  more: Bool,
  max_bytes: Int,
) -> Result(Json, Problem) {
  let next = case more, list.last(versions) {
    True, Ok(#(revision, _)) -> Some(revision)
    _, _ -> None
  }
  let shape = fn(entries) {
    json.object([
      #("status", json.string("ok")),
      #("kind", json.string("document_history")),
      #("snapshot", head.cursor_json(state.cursor(view))),
      #("object_id", json.string(request.object_id)),
      #("generation", json.int(request.generation)),
      #("versions", json.array(entries, fn(item) { item })),
      #("next_before", json.nullable(next, json.int)),
    ])
  }
  let entries = list.map(versions, fn(version) { version.1 })
  let plain = shape(list.map(entries, fn(entry) { entry.plain }))
  let left = max_bytes - bytes(plain)
  let count = list.length(entries)
  case left >= 0, count > 1 {
    True, _ -> Ok(shape(within_budget(entries, left)))
    False, True ->
      history_response(
        view,
        request,
        list.take(versions, count / 2),
        True,
        max_bytes,
      )
    False, False -> sized(plain, max_bytes)
  }
}

fn snapshot_response(
  root: Storage,
  view: state.View,
  token: Token,
  limit: Int,
  max_bytes: Int,
) -> Result(Json, Problem) {
  use #(entries, next) <- result.try(snapshot_page(view, token, limit))
  use next <- result.try(next_token(root, next))
  use total <- result.try(inventory.read(view))
  use members_expanded <- result.try(state.members_expanded_rev(view))
  let shape = fn(entries) {
    json.object([
      #("status", json.string("ok")),
      #("snapshot", head.cursor_json(state.cursor(view))),
      #("members_rev", json.int(state.members_rev(view))),
      #("members_expanded_rev", json.int(members_expanded)),
      #("workspace_revision", json.int(state.revision(view))),
      #("inventory", json.nullable(total, inventory.to_json)),
      #("entries", json.array(entries, fn(item) { item })),
      #("next_page_token", next),
    ])
  }
  let plain = shape(list.map(entries, fn(entry) { entry.plain }))
  let left = max_bytes - bytes(plain)
  case left >= 0, limit > 1 {
    True, _ -> Ok(shape(within_budget(entries, left)))
    False, True -> snapshot_response(root, view, token, limit / 2, max_bytes)
    False, False -> sized(plain, max_bytes)
  }
}

fn snapshot_page(
  view: state.View,
  token: Token,
  limit: Int,
) -> Result(#(List(Entry), Option(Token)), Problem) {
  case token.phase {
    "objects" -> {
      use page <- result.try(state.objects(view, token.after, limit))
      use objects <- result.try(object_entries(view, page.items))
      use entries <- result.try(
        list.try_map(page.items, fn(item) {
          dict.get(objects, item.id)
          |> result.replace_error(data.corrupt("missing snapshot object"))
        }),
      )
      case page.next {
        Some(after) -> Ok(#(entries, Some(Token(..token, after: Some(after)))))
        None -> {
          let token = Token(..token, phase: "assets", after: None)
          let remaining = limit - list.length(entries)
          use #(assets, next) <- result.map(snapshot_assets(
            view,
            token,
            remaining,
          ))
          #(list.append(entries, assets), next)
        }
      }
    }
    "assets" | "retained" -> snapshot_assets(view, token, limit)
    _ -> Error(problem.Invalid("invalid snapshot page phase"))
  }
}

fn snapshot_assets(
  view: state.View,
  token: Token,
  limit: Int,
) -> Result(#(List(Entry), Option(Token)), Problem) {
  let retained = token.phase == "retained"
  let count = int.max(limit, 1)
  use page <- result.try(case retained {
    True -> state.retained_assets(view, token.after, count)
    False -> state.assets(view, token.after, count)
  })
  case limit, page.items, page.next, retained {
    0, [], _, True -> Ok(#([], None))
    0, [], _, False ->
      snapshot_assets(view, Token(..token, phase: "retained", after: None), 0)
    0, _, _, _ -> Ok(#([], Some(token)))
    _, items, Some(after), _ ->
      Ok(#(
        list.map(items, asset_entry(view, _, retained)),
        Some(Token(..token, after: Some(after))),
      ))
    _, items, None, True ->
      Ok(#(list.map(items, asset_entry(view, _, True)), None))
    _, items, None, False -> {
      let visible = list.map(items, asset_entry(view, _, False))
      use #(kept, next) <- result.map(snapshot_assets(
        view,
        Token(..token, phase: "retained", after: None),
        limit - list.length(items),
      ))
      #(list.append(visible, kept), next)
    }
  }
}

fn object_entries(
  view: state.View,
  items: List(model.Object),
) -> Result(Dict(String, Entry), Problem) {
  let keys =
    list.flat_map(items, fn(item) {
      let keys = case item.deleted_at {
        Some(_) -> [state.trash_origin_key(item.id)]
        None -> []
      }
      case item.kind == model.Document && item.size <= content.inline_bytes {
        True -> [state.body_key(item.body_hash), ..keys]
        False -> keys
      }
    })
  use rows <- result.try(tree.get_many(view.storage, view.commit.records, keys))
  use #(entries, _, _) <- result.map(
    list.try_fold(items, #(dict.new(), dict.new(), dict.new()), fn(acc, item) {
      let #(entries, parents, bodies) = acc
      use #(position, parents) <- result.try(object_path(
        view,
        item,
        rows,
        parents,
      ))
      use #(text, bodies) <- result.map(object_text(item, rows, bodies))
      #(
        dict.insert(entries, item.id, object_json(view, item, position, text)),
        parents,
        bodies,
      )
    }),
  )
  entries
}

fn object_path(
  view: state.View,
  item: model.Object,
  rows: Dict(String, String),
  parents: Dict(String, String),
) -> Result(#(Option(String), Dict(String, String)), Problem) {
  case item.deleted_at, item.parent {
    Some(_), _ ->
      Ok(#(
        option.from_result(dict.get(rows, state.trash_origin_key(item.id))),
        parents,
      ))
    None, "" -> Ok(#(Some(item.name), parents))
    None, parent -> {
      let location = case dict.get(parents, parent) {
        Ok(location) -> Ok(location)
        Error(_) -> state.parent_path(view, parent)
      }
      use location <- result.map(location)
      #(
        Some(path.join(location, item.name)),
        dict.insert(parents, parent, location),
      )
    }
  }
}

fn object_text(
  item: model.Object,
  rows: Dict(String, String),
  bodies: Dict(String, Option(#(Int, String))),
) -> Result(#(Option(String), Dict(String, Option(#(Int, String)))), Problem) {
  case item.kind == model.Document && item.size <= content.inline_bytes {
    False -> Ok(#(None, bodies))
    True -> {
      let hash = item.body_hash
      let loaded = case dict.get(bodies, hash) {
        Ok(text) -> Ok(text)
        Error(_) -> {
          use index <- result.try(
            dict.get(rows, state.body_key(hash))
            |> result.replace_error(data.corrupt("missing published body index")),
          )
          use inline <- result.try(content.inline(index, hash))
          case inline {
            None -> Ok(None)
            Some(inline) -> {
              use text <- result.map(
                bit_array.to_string(inline)
                |> result.replace_error(data.corrupt(
                  "published Markdown is not UTF-8",
                )),
              )
              Some(#(bit_array.byte_size(inline), text))
            }
          }
        }
      }
      use loaded <- result.try(loaded)
      let bodies = dict.insert(bodies, hash, loaded)
      case loaded {
        None -> Ok(#(None, bodies))
        Some(#(size, text)) if size == item.size -> Ok(#(Some(text), bodies))
        Some(_) -> Error(data.corrupt("inline Markdown size differs"))
      }
    }
  }
}

fn object_json(
  view: state.View,
  item: model.Object,
  path: Option(String),
  text: Option(String),
) -> Entry {
  let fields = [
    #("kind", records.kind(item.kind)),
    #("object_id", json.string(item.id)),
    #(
      "parent_id",
      json.nullable(
        case item.parent {
          "" -> None
          id -> Some(id)
        },
        json.string,
      ),
    ),
    #("name", json.string(item.name)),
    #("path", json.nullable(path, json.string)),
    #("generation", json.int(item.generation)),
    #("location_rev", json.int(item.location_rev)),
    #("content_rev", json.int(item.content_rev)),
    #("share_rev", json.int(item.share_rev)),
    #("share_expanded_rev", json.int(item.share_expanded_rev)),
    #("tree_rev", json.int(item.tree_rev)),
    #("updated_at", json.int(item.updated_at)),
    #("deleted_at", json.nullable(item.deleted_at, json.int)),
  ]
  body_entry(view, item, fields, text)
}

fn body_entry(
  view: state.View,
  item: model.Object,
  fields: List(#(String, Json)),
  text: Option(String),
) -> Entry {
  let pin = state.cursor(view)
  let space = state.workspace(view).id
  let href =
    "/api/v1/workspaces/"
    <> space
    <> "/sync/content/"
    <> item.id
    <> "/"
    <> item.body_hash
    <> cursor_query(pin)
  let body = fn(text) {
    case item.kind, data.is_hash(item.body_hash) {
      model.Document, True -> {
        let fields = [
          #("sha256", json.string(item.body_hash)),
          #("size", json.int(item.size)),
          #("url", json.string(href)),
        ]
        case text {
          Some(text) -> json.object([#("text", json.string(text)), ..fields])
          None -> json.object(fields)
        }
      }
      _, _ -> json.null()
    }
  }
  let shape = fn(text) { json.object([#("body", body(text)), ..fields]) }
  Entry(shape(None), option.map(text, fn(text) { shape(Some(text)) }))
}

fn cursor_query(pin: Cursor) -> String {
  "?epoch="
  <> pin.epoch
  <> "&seq="
  <> int.to_string(pin.seq)
  <> "&commit_id="
  <> pin.commit_id
}

fn asset_json(view: state.View, asset: model.Asset, retained: Bool) -> Json {
  json.object([
    #("kind", json.string("asset")),
    #("retained", json.bool(retained)),
    #("sha256", json.string(asset.sha256)),
    #("ext", json.string(asset.ext)),
    #("mime", json.string(asset.mime)),
    #("size", json.int(asset.size)),
    #("width", json.nullable(asset.width, json.int)),
    #("height", json.nullable(asset.height, json.int)),
    #(
      "url",
      json.string(
        "/api/v1/workspaces/"
        <> state.workspace(view).id
        <> "/assets/"
        <> asset.sha256
        <> "."
        <> asset.ext
        <> cursor_query(state.cursor(view)),
      ),
    ),
  ])
}

fn asset_entry(view: state.View, asset: model.Asset, retained: Bool) -> Entry {
  Entry(asset_json(view, asset, retained), None)
}

fn change_entries(
  view: state.View,
  changes: List(model.Change),
) -> Result(List(Entry), Problem) {
  let objects =
    list.filter_map(changes, fn(change) {
      case change {
        model.ObjectChanged(object) -> Ok(object)
        _ -> Error(Nil)
      }
    })
  use objects <- result.try(object_entries(view, objects))
  list.try_map(changes, fn(change) {
    case change {
      model.ObjectChanged(item) ->
        dict.get(objects, item.id)
        |> result.replace_error(data.corrupt("missing change object"))
      model.AssetChanged(asset) -> Ok(asset_entry(view, asset, False))
      model.AssetRetained(asset) -> Ok(asset_entry(view, asset, True))
      model.ObjectPurged(id) ->
        Ok(Entry(
          json.object([
            #("kind", json.string("purged")),
            #("object_id", json.string(id)),
          ]),
          None,
        ))
      model.AssetRemoved(hash, ext) ->
        Ok(Entry(
          json.object([
            #("kind", json.string("asset_removed")),
            #("sha256", json.string(hash)),
            #("ext", json.string(ext)),
          ]),
          None,
        ))
      model.MembersChanged(revision) ->
        Ok(Entry(
          json.object([
            #("kind", json.string("members")),
            #("members_rev", json.int(revision)),
          ]),
          None,
        ))
      model.WorkspaceChanged ->
        Ok(Entry(json.object([#("kind", json.string("workspace"))]), None))
      model.WorkspaceRemoved ->
        Ok(Entry(
          json.object([#("kind", json.string("workspace_removed"))]),
          None,
        ))
    }
  })
}

pub fn pull(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  args: Args,
  max_bytes: Int,
) -> Result(Json, Problem) {
  use _ <- result.try(state.require_scope(actor, account.ScopeRead))
  use current <- result.try(state.current(
    root,
    workspace_id,
    actor,
    account.Member,
  ))
  use epoch <- result.try(present(args, "epoch", decode.string))
  use after <- result.try(present(args, "after", decode.int))
  use commit_id <- result.try(present(args, "commit_id", decode.string))
  use limit <- result.try(limit(args, max_bytes))
  use through <- result.try(optional(args, "through", head.cursor_decoder()))
  let through = option.unwrap(through, state.cursor(current))
  let base = model.Cursor(epoch, after, commit_id)
  case state.verify_cursor(current, base) {
    Error(problem.Conflict(_)) ->
      Ok(
        json.object([
          #("status", json.string("forked")),
          #("reason", json.string("commit_mismatch")),
        ]),
      )
    Error(error) -> Error(error)
    Ok(_) -> {
      use pinned <- result.try(state.checked_view(current, through))
      case after > through.seq {
        True -> Error(problem.Invalid("pull cursor exceeds pinned upper bound"))
        False -> {
          let expected =
            Token(
              "pull",
              actor.user_id,
              workspace_id,
              state.members_rev(current),
              through,
              Some(base),
              "changes",
              None,
            )
          use token <- result.try(load_token(root, args, expected))
          pull_page(root, current, pinned, actor, base, token, limit, max_bytes)
        }
      }
    }
  }
}

fn pull_page(
  root: Storage,
  current: state.View,
  pinned: state.View,
  actor: Actor,
  base: Cursor,
  token: Token,
  limit: Int,
  max_bytes: Int,
) -> Result(Json, Problem) {
  let through = state.cursor(pinned)
  // Reserve room for the envelope and authenticated continuation token.
  let budget = max_bytes - 1024
  use #(cursor, commits, next) <- result.try(
    gather_pull(current, pinned, actor, base, token, limit, budget, []),
  )
  use next <- result.try(next_token(root, next))
  pull_response(through, cursor, list.reverse(commits), next, max_bytes)
}

fn gather_pull(
  current: state.View,
  pinned: state.View,
  actor: Actor,
  base: Cursor,
  token: Token,
  limit: Int,
  budget: Int,
  commits: List(Json),
) -> Result(#(Cursor, List(Json), Option(Token)), Problem) {
  case base.seq == state.cursor(pinned).seq, limit <= 0 || budget <= 0 {
    True, _ -> Ok(#(base, commits, None))
    False, True -> Ok(#(base, commits, Some(token)))
    False, False -> {
      use view <- result.try(state.at_sequence(pinned, base.seq + 1))
      use shaped <- result.try(fit_commit(
        current,
        view,
        actor,
        token.after,
        limit,
        budget,
      ))
      case shaped, commits {
        None, [] ->
          Error(problem.Invalid(
            "sync commit entry exceeds the deployment page budget",
          ))
        None, _ -> Ok(#(base, commits, Some(token)))
        Some(#(page, bytes, count, next)), _ -> {
          let commits = [page, ..commits]
          case next {
            Some(after) ->
              Ok(#(base, commits, Some(Token(..token, after: Some(after)))))
            None -> {
              let base = state.cursor(view)
              let token = Token(..token, base: Some(base), after: None)
              gather_pull(
                current,
                pinned,
                actor,
                base,
                token,
                limit - int.max(count, 1),
                budget - bytes,
                commits,
              )
            }
          }
        }
      }
    }
  }
}

fn fit_commit(
  current: state.View,
  view: state.View,
  actor: Actor,
  after: Option(String),
  limit: Int,
  budget: Int,
) -> Result(Option(#(Json, Int, Int, Option(String))), Problem) {
  use page <- result.try(state.changes(view, after, limit))
  use entries <- result.try(change_entries(view, page.changes.items))
  use receipt <- result.try(case page.changes.next {
    Some(_) -> Ok(None)
    None -> engine.receipt_at(current, view, actor)
  })
  let receipts = case receipt {
    Some(value) -> [receipt_json(value)]
    None -> []
  }
  use total <- result.try(inventory.read(view))
  use members_expanded <- result.try(state.members_expanded_rev(view))
  let shape = fn(entries, receipts) {
    json.object([
      #("cursor", head.cursor_json(page.cursor)),
      #("parent_commit_id", json.string(page.parent_commit_id)),
      #("workspace_revision", json.int(state.revision(view))),
      #("members_rev", json.int(state.members_rev(view))),
      #("members_expanded_rev", json.int(members_expanded)),
      #("inventory", json.nullable(total, inventory.to_json)),
      #("changes", json.array(entries, fn(item) { item })),
      #("receipts", json.array(receipts, fn(item) { item })),
    ])
  }
  let plain = list.map(entries, fn(entry) { entry.plain })
  let left = budget - bytes(shape(plain, receipts)) - 1
  case left >= 0, limit > 1 {
    True, _ ->
      Ok(
        Some(pull_fragment(
          shape(within_budget(entries, left), receipts),
          entries,
          page.changes.next,
        )),
      )
    False, True -> fit_commit(current, view, actor, after, limit / 2, budget)
    False, False -> {
      // A client can resolve its receipt with status even when it cannot fit
      // beside the final change and the continuation envelope.
      let left = budget - bytes(shape(plain, [])) - 1
      case left >= 0 {
        True ->
          Ok(
            Some(pull_fragment(
              shape(within_budget(entries, left), []),
              entries,
              page.changes.next,
            )),
          )
        False -> Ok(None)
      }
    }
  }
}

fn pull_fragment(
  commit: Json,
  entries: List(Entry),
  after: Option(String),
) -> #(Json, Int, Int, Option(String)) {
  #(commit, bytes(commit) + 1, list.length(entries), after)
}

fn pull_response(
  through: Cursor,
  cursor: Cursor,
  commits: List(Json),
  next: Json,
  max_bytes: Int,
) -> Result(Json, Problem) {
  sized(
    json.object([
      #("status", json.string("ok")),
      #("through", head.cursor_json(through)),
      #("cursor", head.cursor_json(cursor)),
      #("commits", json.array(commits, fn(item) { item })),
      #("next_page_token", next),
    ]),
    max_bytes,
  )
}

fn query(args: Args) -> Result(model.Query, Problem) {
  use replica <- result.try(present(args, "replica_id", decode.string))
  use number <- result.try(present(args, "batch_id", decode.int))
  use digest <- result.try(present(args, "digest", decode.string))
  use base <- result.try(present(args, "cursor", head.cursor_decoder()))
  use consumed <- result.map(optional(args, "consumed", decode.int))
  model.Query(
    model.Replica(replica, number),
    digest,
    base,
    option.unwrap(consumed, 0),
  )
}

fn receipt_parts(receipt: model.Receipt) -> #(String, Json) {
  let #(status, details) = case receipt.decision {
    model.Accepted(outcomes) -> #("committed", [
      #("results", json.array(outcomes, records.outcome)),
    ])
    model.Rejected(code) -> #("rejected", [#("reason", json.string(code))])
    model.Cancelled -> #("cancelled", [])
  }
  let identity = case receipt.key {
    model.Replica(replica_id, batch_id) -> [
      #("replica_id", json.string(replica_id)),
      #("batch_id", json.int(batch_id)),
    ]
    model.Idempotent(key) -> [#("key", json.string(key))]
  }
  #(
    status,
    json.object([
      #("cursor", head.cursor_json(receipt.cursor)),
      #("digest", json.string(receipt.digest)),
      ..list.append(identity, details)
    ]),
  )
}

fn receipt_json(receipt: model.Receipt) -> Json {
  let #(status, payload) = receipt_parts(receipt)
  json.object([#("status", json.string(status)), #("receipt", payload)])
}

pub fn push(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  args: Args,
  max_bytes: Int,
) -> Result(Json, Problem) {
  use _ <- result.try(state.require_scope(actor, account.ScopeWrite))
  use query <- result.try(query(args))
  use cancel <- result.try(optional(args, "cancel", decode.bool))
  let outcome = case cancel {
    Some(True) -> engine.cancel(root, workspace_id, actor, query)
    _ -> {
      use value <- result.try(present(args, "operations", decode.dynamic))
      use operations <- result.try(operations.from(value))
      engine.push_checked(
        root,
        workspace_id,
        actor,
        model.Batch(
          query.key,
          query.digest,
          query.base,
          query.consumed,
          operations,
        ),
        fn(receipt) {
          sized(receipt_json(receipt), max_bytes) |> result.map(fn(_) { Nil })
        },
      )
    }
  }
  case outcome {
    Error(problem.PreconditionRequired("missing_objects")) ->
      Ok(
        json.object([
          #("status", json.string("missing_objects")),
          #("missing", json.array([], fn(value) { value })),
        ]),
      )
    Error(problem.Conflict("sync commit identity mismatch"))
    | Error(problem.Conflict("sync history unavailable")) ->
      Ok(
        json.object([
          #("status", json.string("forked")),
          #("reason", json.string("commit_mismatch")),
        ]),
      )
    Error(problem.Conflict("batch receipt archived")) ->
      Ok(json.object([#("status", json.string("archived"))]))
    Error(error) -> Error(error)
    Ok(receipt) -> sized(receipt_json(receipt), max_bytes)
  }
}

pub fn status(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  args: Args,
  max_bytes: Int,
) -> Result(Json, Problem) {
  use query <- result.try(query(args))
  use status <- result.try(engine.status(root, workspace_id, actor, query))
  let response = case status {
    model.Found(receipt) -> receipt_json(receipt)
    model.Archived -> json.object([#("status", json.string("archived"))])
    model.Unknown -> json.object([#("status", json.string("not_found"))])
  }
  sized(response, max_bytes)
}
