//// Replay a workspace's immutable commit sequence into the optional index.
//// The Redis cursor is published only after all of its rows are complete.

import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem
import kozo/doc/path
import kozo/doc/published
import kozo/doc/service
import kozo/index/index.{type Index}
import kozo/index/redis
import kozo/sync/head
import kozo/sync/model.{type Cursor, type Object}
import kozo/sync/state.{type View}

const page_size = 128

type Work {
  Work(index: Index, id: String, lock: String, token: String, lease: String)
}

pub type Counts {
  Counts(docs: Int, folders: Int, reindexed: Int, removed: Int)
}

type Indexed {
  Indexed(cursor: Cursor, publication: String)
}

fn indexed_json(cursor: Cursor, token: String) -> String {
  json.object([
    #("cursor", head.cursor_json(cursor)),
    #("publication", json.string(token)),
  ])
  |> json.to_string
}

fn indexed_decoder() -> decode.Decoder(Indexed) {
  use cursor <- decode.field("cursor", head.cursor_decoder())
  use token <- decode.field("publication", decode.string)
  decode.success(Indexed(cursor, token))
}

fn redis_cursor(index: Index, id: String) -> Result(Option(Indexed), String) {
  use found <- result.try(
    redis.command(index.client, ["GET", index.sync_cursor_key(id)]),
  )
  case found {
    redis.Null -> Ok(None)
    redis.Bulk(raw) ->
      case json.parse(raw, indexed_decoder()) {
        Ok(cursor) -> Ok(Some(cursor))
        Error(_) -> Ok(None)
      }
    _ -> Error("unexpected Redis cursor reply")
  }
}

pub fn ready(index: Index, view: View) -> Result(Bool, index.IndexError) {
  cursor_for(index, view) |> result.map(fn(stored) { stored != None })
}

pub fn query(
  index: Index,
  view: View,
  run: fn() -> Result(a, index.IndexError),
) -> Result(a, index.IndexError) {
  use before <- result.try(cursor_for(index, view))
  use before <- result.try(option.to_result(before, index.Building))
  use answer <- result.try(run())
  use after <- result.try(cursor_for(index, view))
  case after == Some(before) {
    True -> Ok(answer)
    False -> Error(index.Building)
  }
}

fn cursor_for(
  index: Index,
  view: View,
) -> Result(Option(Indexed), index.IndexError) {
  let expected = state.cursor(view)
  use found <- result.map(
    redis_cursor(index, state.workspace(view).id)
    |> result.map_error(index.Unavailable),
  )
  case found {
    Some(indexed) if indexed.cursor == expected -> Some(indexed)
    _ -> None
  }
}

pub fn refresh(
  index: Index,
  view: View,
  lock: String,
  token: String,
  lease: String,
  now: Int,
  rebuild_current: Bool,
) -> Result(Counts, String) {
  let id = state.workspace(view).id
  let work = Work(index, id, lock, token, lease)
  let current = state.cursor(view)
  use indexed <- result.try(redis_cursor(index, id))
  let old = option.map(indexed, fn(value) { value.cursor })
  case old {
    Some(cursor) if cursor == current && !rebuild_current -> {
      use _ <- result.try(apply(work, [["DEL", index.cooldown_key(id)]]))
      totals(work, 0, 0)
    }
    _ -> {
      // A later request can acquire the lease before an older pinned one.
      // Check Storage before touching rows, even if Redis has a higher seq.
      use published <- result.try(
        storage_result(state.open(view.space, view.location)),
      )
      case state.cursor(published) == current {
        True -> refresh_rows(work, view, old, now)
        False -> Error("pinned publication is older than the active workspace")
      }
    }
  }
}

fn refresh_rows(
  work: Work,
  view: View,
  old: Option(Cursor),
  now: Int,
) -> Result(Counts, String) {
  let id = work.id
  let current = state.cursor(view)
  // During a mutation readers fail closed. After failure the previous
  // watermark is gone, so resumption starts from a clean snapshot.
  use _ <- result.try(
    apply(work, [
      ["DEL", index.state_key(id), index.sync_cursor_key(id)],
    ]),
  )
  let _ = index.ensure_fts(work.index)
  use #(reindexed, removed) <- result.try(case old {
    Some(cursor) if cursor.seq < current.seq ->
      case state.at_sequence(view, cursor.seq) {
        Ok(before) ->
          case state.cursor(before) == cursor {
            True -> replay(work, before, view, #(0, 0))
            False -> rebuild(work, view)
          }
        Error(_) -> rebuild(work, view)
      }
    _ -> rebuild(work, view)
  })
  use counts <- result.try(totals(work, reindexed, removed))
  use _ <- result.map(
    apply(work, [
      ["SET", index.state_key(id), "ready"],
      ["SET", index.sync_cursor_key(id), indexed_json(current, work.token)],
      ["SET", index.reconciled_key(id), int.to_string(now)],
      ["SADD", index.workspaces_key, id],
      ["DEL", index.cooldown_key(id), work.lock],
    ]),
  )
  counts
}

fn totals(work: Work, reindexed: Int, removed: Int) -> Result(Counts, String) {
  use docs <- result.try(cardinality(work.index, index.all_docs_key(work.id)))
  use folders <- result.map(cardinality(work.index, index.all_dirs_key(work.id)))
  Counts(docs, folders, reindexed, removed)
}

fn cardinality(index: Index, key: String) -> Result(Int, String) {
  use reply <- result.try(redis.command(index.client, ["ZCARD", key]))
  case reply {
    redis.Integer(n) -> Ok(n)
    _ -> Error("unexpected Redis index cardinality reply")
  }
}

fn rebuild(work: Work, view: View) -> Result(#(Int, Int), String) {
  use docs <- result.try(clear(
    work,
    index.all_docs_key(work.id),
    index.drop_commands(work.id, _),
    0,
  ))
  use dirs <- result.try(clear(
    work,
    index.all_dirs_key(work.id),
    index.drop_folder_commands(work.id, _),
    0,
  ))
  use indexed <- result.map(change_children(work, view, "", "", None, True, 0))
  #(indexed, docs + dirs)
}

fn clear(
  work: Work,
  key: String,
  drops: fn(List(String)) -> List(List(String)),
  count: Int,
) -> Result(Int, String) {
  let reply =
    redis.command(work.index.client, [
      "ZRANGEBYLEX",
      key,
      "-",
      "+",
      "LIMIT",
      "0",
      int.to_string(page_size),
    ])
  use values <- result.try(case reply {
    Ok(redis.Array(items)) ->
      list.try_map(items, fn(reply) {
        redis.text(reply) |> option.to_result("unexpected Redis index member")
      })
    Ok(_) -> Error("unexpected Redis index list")
    Error(why) -> Error(why)
  })
  case values {
    [] -> Ok(count)
    _ -> {
      use _ <- result.try(
        list.try_each(values, fn(path) { apply(work, drops([path])) }),
      )
      clear(work, key, drops, count + list.length(values))
    }
  }
}

fn replay(
  work: Work,
  before: View,
  latest: View,
  counts: #(Int, Int),
) -> Result(#(Int, Int), String) {
  let prior = state.cursor(before)
  case prior == state.cursor(latest) {
    True -> Ok(counts)
    False -> {
      use after <- result.try(
        storage_result(state.at_sequence(latest, prior.seq + 1)),
      )
      use removed <- result.try(replay_page(
        work,
        before,
        after,
        None,
        False,
        counts.1,
      ))
      use written <- result.try(replay_page(
        work,
        before,
        after,
        None,
        True,
        counts.0,
      ))
      replay(work, after, latest, #(written, removed))
    }
  }
}

fn replay_page(
  work: Work,
  before: View,
  after: View,
  anchor: Option(String),
  adding: Bool,
  count: Int,
) -> Result(Int, String) {
  let current = state.cursor(after)
  let previous = state.cursor(before)
  use changes <- result.try(
    storage_result(state.commit_changes(after, current.seq, anchor, page_size)),
  )
  case
    changes.cursor == current && changes.parent_commit_id == previous.commit_id
  {
    False -> Error("index commit is not the cursor's next successor")
    True -> {
      use total <- result.try(
        list.try_fold(changes.changes.items, count, fn(count, change) {
          use handled <- result.map(case change {
            model.ObjectChanged(object) ->
              replay_object(work, before, after, object.id, adding)
            model.ObjectPurged(id) ->
              replay_object(work, before, after, id, adding)
            _ -> Ok(0)
          })
          count + handled
        }),
      )
      case changes.changes.next {
        None -> Ok(total)
        next if next != anchor ->
          replay_page(work, before, after, next, adding, total)
        _ -> Error("commit index pagination did not advance")
      }
    }
  }
}

fn replay_object(
  work: Work,
  before: View,
  after: View,
  id: String,
  adding: Bool,
) -> Result(Int, String) {
  use old <- result.try(live(before, id))
  use new <- result.try(live(after, id))
  let #(view, selected) = case adding {
    True -> #(after, new)
    False -> #(before, old)
  }
  case selected {
    None -> Ok(0)
    Some(#(obj, at)) ->
      case obj.kind, old, new {
        model.Folder, Some(#(_, old_path)), Some(#(_, new_path))
          if old_path == new_path
        -> Ok(0)
        model.Folder, _, _ -> change_tree(work, view, obj, at, adding)
        model.Document, _, _ -> {
          use _ <- result.map(change_one(work, view, obj, at, adding))
          1
        }
      }
  }
}

fn live(view: View, id: String) -> Result(Option(#(Object, String)), String) {
  case state.object(view, id) {
    Error(problem.Missing(_)) | Ok(model.Object(deleted_at: Some(_), ..)) ->
      Ok(None)
    Ok(obj) -> {
      use at <- result.try(storage_result(state.path_of(view, id)))
      case state.at_path(view, at) {
        Ok(found) if found.id == id -> Ok(Some(#(obj, at)))
        Ok(_) | Error(problem.Missing(_)) -> Ok(None)
        Error(why) -> Error(string.inspect(why))
      }
    }
    Error(why) -> Error(string.inspect(why))
  }
}

fn change_tree(
  work: Work,
  view: View,
  object: Object,
  at: String,
  adding: Bool,
) -> Result(Int, String) {
  use count <- result.try(change_children(
    work,
    view,
    object.id,
    at,
    None,
    adding,
    0,
  ))
  use _ <- result.map(change_one(work, view, object, at, adding))
  count + 1
}

fn change_children(
  work: Work,
  view: View,
  id: String,
  folder: String,
  after: Option(String),
  adding: Bool,
  count: Int,
) -> Result(Int, String) {
  use page <- result.try(
    storage_result(state.children(view, id, after, page_size)),
  )
  use total <- result.try(
    list.try_fold(page.items, count, fn(count, child) {
      let at = path.join(folder, child.name)
      use changed <- result.map(case child.kind {
        model.Folder -> change_tree(work, view, child, at, adding)
        model.Document -> {
          use _ <- result.map(change_one(work, view, child, at, adding))
          1
        }
      })
      count + changed
    }),
  )
  case page.next {
    None -> Ok(total)
    next if next != after ->
      change_children(work, view, id, folder, next, adding, total)
    _ -> Error("folder index pagination did not advance")
  }
}

fn change_one(
  work: Work,
  view: View,
  obj: Object,
  at: String,
  adding: Bool,
) -> Result(Nil, String) {
  case obj.kind, adding {
    model.Folder, True -> apply(work, index.folder_commands(work.id, [at]))
    model.Folder, False ->
      apply(work, index.drop_folder_commands(work.id, [at]))
    model.Document, False -> apply(work, index.drop_commands(work.id, [at]))
    model.Document, True -> {
      use doc <- result.try(read_doc(view, at))
      apply(work, index.put_commands(work.id, doc))
    }
  }
}

fn read_doc(view: View, at: String) -> Result(service.Doc, String) {
  let ws =
    service.workspace(
      state.workspace(view).id,
      published.files(view, view.space),
      fn(_) { Nil },
      fn(_) { Ok(Nil) },
    )
  service.get(ws, at) |> result.map_error(string.inspect)
}

fn storage_result(value: Result(a, problem.Problem)) -> Result(a, String) {
  result.map_error(value, string.inspect)
}

/// Reuse the ordinary index mutation commands, with the lock condition
/// checked in the same script so an expired worker cannot alter newer rows.
const apply_script = "-- kozo:sync-index v1
if redis.call('GET', KEYS[1]) ~= ARGV[1] then return 0 end
redis.call('EXPIRE', KEYS[1], ARGV[2])
local function assets(KEYS, ARGV)
" <> index.assets_script <> "
end
for _, cmd in ipairs(cjson.decode(ARGV[3])) do
  if cmd[1] == 'ASSETS' then
    assets({cmd[2], cmd[3]}, {cmd[4], cmd[5], cmd[6]})
  else
    redis.call(unpack(cmd))
  end
end
return 1"

fn apply(work: Work, commands: List(List(String))) -> Result(Nil, String) {
  let data =
    json.array(commands, fn(command) {
      let command = case command {
        ["EVAL", _, "2", ..args] -> ["ASSETS", ..args]
        other -> other
      }
      json.array(command, json.string)
    })
    |> json.to_string
  case
    redis.command(work.index.client, [
      "EVAL", apply_script, "1", work.lock, work.token, work.lease, data,
    ])
  {
    Ok(redis.Integer(1)) -> Ok(Nil)
    Ok(redis.Integer(0)) -> Error("lost the workspace's index lock")
    Ok(_) -> Error("unexpected Redis index update reply")
    Error(why) -> Error(why)
  }
}
