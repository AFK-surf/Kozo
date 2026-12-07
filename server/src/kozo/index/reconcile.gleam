//// Building a workspace's index from the storage, and reconciling it with
//// the storage later: the only code that walks a whole workspace
//// (`service.scan_all`), and it never runs on a request's path (AGENTS.md
//// §1.1, `scripts/ci-policy/kozo_rules.py`).  It runs
////
//// - in the background, the first time a workspace without a `ready` index
////   is used (a new Redis, a `FLUSHDB`, lost updates);
//// - every `KOZO_REDIS_RECONCILE_SECONDS` for every indexed workspace,
////   removing what was deleted from the storage behind Kozo's back and
////   re-reading what changed (by size and mtime);
//// - on request (`index.rebuild`).
////
//// One replica at a time per workspace: `SET <lock> <token> NX EX 300`,
//// renewed as it goes, released only by its holder.

import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import kozo/doc/path
import kozo/doc/service.{type Workspace}
import kozo/index/index.{type Index}
import kozo/index/redis

pub type Outcome {
  Outcome(
    /// Documents and folders in the storage.
    docs: Int,
    folders: Int,
    /// Documents read again because they were new or changed.
    reindexed: Int,
    /// Documents and folders gone from the storage, removed from the index.
    removed: Int,
    took_ms: Int,
  )
}

pub type ReconcileError {
  /// Another replica (or run) holds the workspace's lock.
  Busy
  Failed(String)
}

@external(erlang, "kozo_doc_ffi", "now_ms")
fn now_ms() -> Int

const lock_seconds = "300"

const chunk = 200

/// Whether the workspace's index is ready; when it is not, a build starts in
/// the background (a no-op while another one holds the lock).
pub fn ensure(index: Index, ws: Workspace) -> Result(Bool, index.IndexError) {
  use ready <- result.map(index.ready(index, ws.key))
  case ready {
    True -> Nil
    False -> {
      process.spawn_unlinked(fn() { run(index, ws) })
      Nil
    }
  }
  ready
}

/// Build or reconcile the workspace's index from its storage, holding the
/// workspace's lock.
pub fn run(index: Index, ws: Workspace) -> Result(Outcome, ReconcileError) {
  let lock = index.lock_key(ws.key)
  let token =
    crypto.strong_random_bytes(16)
    |> bit_array.base16_encode
    |> string.lowercase
  case
    redis.command(index.client, ["SET", lock, token, "NX", "EX", lock_seconds])
  {
    Error(why) -> Error(Failed(why))
    Ok(redis.Null) -> Error(Busy)
    Ok(_) -> {
      let outcome = reconcile(index, ws, lock)
      // Released only if it is still ours (it may have expired meanwhile).
      case redis.command(index.client, ["GET", lock]) {
        Ok(redis.Bulk(held)) if held == token -> {
          let _ = redis.command(index.client, ["DEL", lock])
          Nil
        }
        _ -> Nil
      }
      outcome
    }
  }
}

fn reconcile(
  index: Index,
  ws: Workspace,
  lock: String,
) -> Result(Outcome, ReconcileError) {
  let started = now_ms()
  let id = ws.key
  let send = fn(commands: List(List(String))) {
    redis.pipeline(
      index.client,
      list.append(commands, [["EXPIRE", lock, lock_seconds]]),
    )
    |> redis.all_ok
    |> result.replace(Nil)
    |> result.map_error(Failed)
  }
  // Search is optional: listing works on any Redis.
  let _ = index.ensure_fts(index)
  use #(folders, entries) <- result.try(
    service.scan_all(ws)
    |> result.map_error(fn(e) { Failed("storage: " <> string.inspect(e)) }),
  )
  use indexed_docs <- result.try(members(index, index.all_docs_key(id)))
  use indexed_dirs <- result.try(members(index, index.all_dirs_key(id)))
  let doc_paths = set.from_list(list.map(entries, fn(e) { e.path }))
  let dir_paths = set.from_list(list.map(folders, fn(f) { f.path }))
  let gone_docs =
    list.filter(indexed_docs, fn(p) { !set.contains(doc_paths, p) })
  let gone_dirs =
    list.filter(indexed_dirs, fn(p) { !set.contains(dir_paths, p) })
  use _ <- result.try(
    list.sized_chunk(
      list.append(
        index.drop_commands(id, gone_docs),
        index.drop_folder_commands(id, gone_dirs),
      ),
      chunk * 3,
    )
    |> list.try_each(send),
  )
  // Re-read only what is new or changed since it was indexed.
  use stale <- result.try(
    list.sized_chunk(entries, chunk)
    |> list.try_map(fn(part) {
      use replies <- result.map(
        redis.pipeline(
          index.client,
          list.map(part, fn(e) {
            ["HMGET", index.doc_key(id, e.path), "size", "updated_at"]
          }),
        )
        |> result.map_error(Failed),
      )
      list.zip(part, replies)
      |> list.filter_map(fn(pair) {
        let #(e, reply) = pair
        case reply {
          redis.Array([size, mtime]) ->
            case
              redis.text(size) == Some(int.to_string(e.size))
              && redis.text(mtime) == Some(int.to_string(e.mtime_ms))
            {
              True -> Error(Nil)
              False -> Ok(e)
            }
          _ -> Ok(e)
        }
      })
    })
    |> result.map(list.flatten),
  )
  use _ <- result.try(
    list.sized_chunk(stale, 50)
    |> list.try_each(fn(part) {
      send(list.flat_map(part, fn(e) { index.put_commands(id, read(ws, e)) }))
    }),
  )
  // Every listed path in its folder's set, whatever happened to the sets.
  use _ <- result.try(
    list.sized_chunk(entries, chunk)
    |> list.try_each(fn(part) {
      send(
        list.flat_map(part, fn(e) {
          [
            ["ZADD", index.docs_key(id, path.split(e.path).0), "0", e.path],
            ["ZADD", index.all_docs_key(id), "0", e.path],
          ]
        }),
      )
    }),
  )
  use _ <- result.try(
    list.sized_chunk(folders, chunk)
    |> list.try_each(fn(part) {
      send(index.folder_commands(id, list.map(part, fn(f) { f.path })))
    }),
  )
  let done = now_ms()
  use _ <- result.map(
    send([
      ["SET", index.state_key(id), "ready"],
      ["SET", index.reconciled_key(id), int.to_string(done)],
      ["SADD", index.workspaces_key, id],
    ]),
  )
  Outcome(
    docs: list.length(entries),
    folders: list.length(folders),
    reindexed: list.length(stale),
    removed: list.length(gone_docs) + list.length(gone_dirs),
    took_ms: done - started,
  )
}

/// The document as it is in the storage; one that is not text (or too
/// large) is still listed, by its name.
fn read(ws: Workspace, entry: service.Entry) -> service.Doc {
  case service.get(ws, entry.path) {
    Ok(doc) -> doc
    Error(_) ->
      service.Doc(
        path: entry.path,
        content: "",
        rev: "",
        size: entry.size,
        mtime_ms: entry.mtime_ms,
        title: path.stem(entry.path),
        font: None,
        tags: [],
        assets: [],
      )
  }
}

fn members(index: Index, key: String) -> Result(List(String), ReconcileError) {
  case redis.command(index.client, ["ZRANGEBYLEX", key, "-", "+"]) {
    Ok(redis.Array(items)) ->
      Ok(
        list.filter_map(items, fn(i) { redis.text(i) |> option.to_result(Nil) }),
      )
    Ok(_) -> Ok([])
    Error(why) -> Error(Failed(why))
  }
}

/// Reconcile every indexed workspace every `index.reconcile_ms` (0: never),
/// in a process of its own.  `workspace` gives a workspace's documents, or
/// `Error` for one that no longer exists.
pub fn start_periodic(
  index: Index,
  workspace: fn(String) -> Result(Workspace, Nil),
) -> Nil {
  case index.reconcile_ms > 0 {
    False -> Nil
    True -> {
      process.spawn_unlinked(fn() { periodic(index, workspace) })
      Nil
    }
  }
}

fn periodic(index: Index, workspace: fn(String) -> Result(Workspace, Nil)) {
  process.sleep(index.reconcile_ms)
  case redis.command(index.client, ["SMEMBERS", index.workspaces_key]) {
    Ok(redis.Array(ids)) ->
      list.each(ids, fn(reply) {
        case redis.text(reply) {
          Some(id) ->
            case workspace(id) {
              Ok(ws) -> {
                let _ = run(index, ws)
                Nil
              }
              Error(_) -> {
                let _ =
                  redis.command(index.client, ["SREM", index.workspaces_key, id])
                Nil
              }
            }
          None -> Nil
        }
      })
    _ -> Nil
  }
  periodic(index, workspace)
}
