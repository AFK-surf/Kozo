//// Building a workspace's index from the storage, and reconciling it with
//// the storage later: the only code that walks a whole workspace
//// (`service.scan_all`), and it never runs on a request's path (AGENTS.md
//// §1.1, `scripts/ci-policy/kozo_rules.py`).  It runs
////
//// - in the background, the first time a workspace without a `ready` index
////   is used (a new Redis, a `FLUSHDB`, lost updates), at most once a
////   minute while builds fail (`:cooldown`);
//// - every `KOZO_REDIS_RECONCILE_SECONDS` for every indexed workspace,
////   removing what was deleted from the storage behind Kozo's back and
////   re-reading what changed (by size and mtime); a replica skips a
////   workspace another one reconciled within the last half period;
//// - on request (`index.rebuild`).
////
//// One replica at a time per workspace: `SET <lock> <token> NX EX 300`,
//// renewed as it goes and released only by its holder (compare-and-expire,
//// compare-and-delete in one script each).
////
//// Writes go on meanwhile.  The index's members are read before the storage
//// is listed, so a document created in between is never taken for a ghost;
//// a document gone when it is read is dropped, never indexed empty.

import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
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
    /// Documents Redis refused to index (each logged); the rest is ready.
    skipped: Int,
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

@external(erlang, "kozo_index_ffi", "warn")
fn warn(message: String) -> Nil

const lock_seconds = "300"

const cooldown_seconds = "60"

/// Commands per round trip, and their bytes.
const chunk = 200

const chunk_bytes = 262_144

pub const unlock_script =
  "-- kozo:unlock v1
if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) else return 0 end"

pub const renew_script =
  "-- kozo:renew v1
if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('EXPIRE', KEYS[1], ARGV[2]) else return 0 end"

/// Whether the workspace's index is ready; when it is not, a build starts in
/// the background, unless one started less than a minute ago (it is running,
/// or it failed: then requests do not start one each).
pub fn ensure(index: Index, ws: Workspace) -> Result(Bool, index.IndexError) {
  use ready <- result.map(index.ready(index, ws.key))
  case ready {
    True -> Nil
    False ->
      case
        redis.command(index.client, [
          "SET",
          index.cooldown_key(ws.key),
          "1",
          "NX",
          "EX",
          cooldown_seconds,
        ])
      {
        Ok(redis.Simple(_)) -> {
          process.spawn_unlinked(fn() { build(index, ws) })
          Nil
        }
        _ -> Nil
      }
  }
  ready
}

/// The first build, unless another one finished while this one was being
/// started (it saw the state before that build set it): then nothing is
/// walked again.
fn build(
  index: Index,
  ws: Workspace,
) -> Result(Option(Outcome), ReconcileError) {
  locked(index, ws, fn(lock, token) {
    case index.ready(index, ws.key) {
      Ok(True) -> {
        let _ = redis.command(index.client, ["DEL", index.cooldown_key(ws.key)])
        Ok(None)
      }
      _ -> reconcile(index, ws, lock, token) |> result.map(Some)
    }
  })
}

/// Build or reconcile the workspace's index from its storage, holding the
/// workspace's lock.
pub fn run(index: Index, ws: Workspace) -> Result(Outcome, ReconcileError) {
  locked(index, ws, fn(lock, token) { reconcile(index, ws, lock, token) })
}

/// `run`, unless another replica reconciled the workspace within the last
/// half period.
pub fn run_periodic(
  index: Index,
  ws: Workspace,
) -> Result(Option(Outcome), ReconcileError) {
  locked(index, ws, fn(lock, token) {
    let recent = case
      redis.command(index.client, ["GET", index.reconciled_key(ws.key)])
    {
      Ok(reply) ->
        case
          option.then(redis.text(reply), fn(t) {
            int.parse(t) |> option.from_result
          })
        {
          Some(at) -> now_ms() - at < index.reconcile_ms / 2
          None -> False
        }
      Error(_) -> False
    }
    case recent {
      True -> Ok(None)
      False -> reconcile(index, ws, lock, token) |> result.map(Some)
    }
  })
}

fn locked(
  index: Index,
  ws: Workspace,
  work: fn(String, String) -> Result(a, ReconcileError),
) -> Result(a, ReconcileError) {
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
      let outcome = work(lock, token)
      // Released only if it is still ours (it may have expired meanwhile).
      let _ =
        redis.command(index.client, ["EVAL", unlock_script, "1", lock, token])
      outcome
    }
  }
}

/// Commands in round trips of at most `chunk` commands and `chunk_bytes`
/// bytes, each renewing the lock (and failing if it is no longer ours).
/// Answers how many documents' commands Redis refused.
fn send_all(
  index: Index,
  lock: String,
  token: String,
  groups: List(#(String, List(List(String)))),
) -> Result(Int, ReconcileError) {
  batches(groups, [], 0, 0, [])
  |> list.try_fold(0, fn(refused, batch) {
    let commands = list.flat_map(batch, fn(g) { g.1 })
    use replies <- result.try(
      redis.pipeline(
        index.client,
        list.append(commands, [
          ["EVAL", renew_script, "1", lock, token, lock_seconds],
        ]),
      )
      |> result.map_error(Failed),
    )
    case list.last(replies) {
      Ok(redis.Integer(1)) -> {
        // Which groups (documents) had a command refused.
        let #(bad, _) =
          list.fold(batch, #([], replies), fn(acc, group) {
            let #(bad, rest) = acc
            let #(mine, rest) = list.split(rest, list.length(group.1))
            case
              list.find(mine, fn(r) {
                case r {
                  redis.RedisError(_) -> True
                  _ -> False
                }
              })
            {
              Ok(redis.RedisError(why)) -> #([#(group.0, why), ..bad], rest)
              _ -> #(bad, rest)
            }
          })
        list.each(bad, fn(b) {
          warn("kozo: the Redis index refused " <> b.0 <> ": " <> b.1)
        })
        Ok(refused + list.length(bad))
      }
      _ -> Error(Failed("lost the workspace's index lock"))
    }
  })
}

fn batches(
  groups: List(#(String, List(List(String)))),
  current: List(#(String, List(List(String)))),
  count: Int,
  bytes: Int,
  done: List(List(#(String, List(List(String))))),
) -> List(List(#(String, List(List(String))))) {
  case groups {
    [] ->
      case current {
        [] -> list.reverse(done)
        _ -> list.reverse([list.reverse(current), ..done])
      }
    [group, ..rest] -> {
      let n = list.length(group.1)
      let size =
        list.fold(group.1, 0, fn(acc, c) {
          list.fold(c, acc, fn(acc, arg) {
            acc + bit_array.byte_size(bit_array.from_string(arg))
          })
        })
      case
        current != [] && { count + n > chunk || bytes + size > chunk_bytes }
      {
        True -> batches(rest, [group], n, size, [list.reverse(current), ..done])
        False ->
          batches(rest, [group, ..current], count + n, bytes + size, done)
      }
    }
  }
}

fn reconcile(
  index: Index,
  ws: Workspace,
  lock: String,
  token: String,
) -> Result(Outcome, ReconcileError) {
  let started = now_ms()
  let id = ws.key
  let send = fn(groups) { send_all(index, lock, token, groups) }
  // Search is optional: listing works on any Redis.
  let _ = index.ensure_fts(index)
  // What the index holds is read first, the storage after: whatever is
  // created in between is in the storage's listing or written by its own
  // request, never taken for a ghost.
  use indexed_docs <- result.try(members(index, index.all_docs_key(id)))
  use indexed_dirs <- result.try(members(index, index.all_dirs_key(id)))
  use #(folders, entries) <- result.try(
    service.scan_all(ws)
    |> result.map_error(fn(e) { Failed("storage: " <> string.inspect(e)) }),
  )
  let doc_paths = set.from_list(list.map(entries, fn(e) { e.path }))
  let dir_paths = set.from_list(list.map(folders, fn(f) { f.path }))
  let gone_docs =
    list.filter(indexed_docs, fn(p) { !set.contains(doc_paths, p) })
  let gone_dirs =
    list.filter(indexed_dirs, fn(p) { !set.contains(dir_paths, p) })
  use _ <- result.try(
    send(list.append(
      list.map(gone_docs, fn(p) { #(p, index.drop_commands(id, [p])) }),
      list.map(gone_dirs, fn(f) { #(f, index.drop_folder_commands(id, [f])) }),
    )),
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
  use #(refused, vanished) <- result.try(
    list.sized_chunk(stale, 50)
    |> list.try_fold(#(0, set.new()), fn(acc, part) {
      let read_back = list.map(part, fn(e) { #(e, read(ws, e)) })
      let groups =
        list.map(read_back, fn(pair) {
          case pair {
            #(e, Ok(doc)) -> #(e.path, index.put_commands(id, doc))
            // Gone since the listing: dropped, never indexed empty.
            #(e, Error(_)) -> #(e.path, index.drop_commands(id, [e.path]))
          }
        })
      let gone =
        list.fold(read_back, acc.1, fn(gone, pair) {
          case pair {
            #(e, Error(_)) -> set.insert(gone, e.path)
            _ -> gone
          }
        })
      send(groups) |> result.map(fn(n) { #(acc.0 + n, gone) })
    }),
  )
  let entries = list.filter(entries, fn(e) { !set.contains(vanished, e.path) })
  // Every listed path in its folder's set, whatever happened to the sets.
  use _ <- result.try(
    send(
      list.map(entries, fn(e) {
        #(e.path, [
          ["ZADD", index.docs_key(id, path.split(e.path).0), "0", e.path],
          ["ZADD", index.all_docs_key(id), "0", e.path],
        ])
      }),
    ),
  )
  use _ <- result.try(
    send(
      list.map(folders, fn(f) { #(f.path, index.folder_commands(id, [f.path])) }),
    ),
  )
  let done = now_ms()
  use _ <- result.map(
    send([
      #("state", [
        ["SET", index.state_key(id), "ready"],
        ["SET", index.reconciled_key(id), int.to_string(done)],
        ["SADD", index.workspaces_key, id],
        ["DEL", index.cooldown_key(id)],
      ]),
    ]),
  )
  Outcome(
    docs: list.length(entries),
    folders: list.length(folders),
    reindexed: list.length(stale) - set.size(vanished),
    removed: list.length(gone_docs) + list.length(gone_dirs),
    skipped: refused,
    took_ms: done - started,
  )
}

/// The document as it is in the storage: `Error` when it is gone.  One that
/// is not text (or too large) is still listed, by its name.
fn read(ws: Workspace, entry: service.Entry) -> Result(service.Doc, Nil) {
  case service.get(ws, entry.path) {
    Ok(doc) -> Ok(doc)
    Error(service.NotFound) -> Error(Nil)
    Error(_) ->
      Ok(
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
        ),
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
/// `Error` for one that no longer exists: its keys are removed.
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
  sweep(index, workspace)
  periodic(index, workspace)
}

/// One pass of the periodic reconciliation.
pub fn sweep(
  index: Index,
  workspace: fn(String) -> Result(Workspace, Nil),
) -> Nil {
  case redis.command(index.client, ["SMEMBERS", index.workspaces_key]) {
    Ok(redis.Array(ids)) ->
      list.each(ids, fn(reply) {
        case redis.text(reply) {
          Some(id) ->
            case workspace(id) {
              Ok(ws) -> {
                let _ = run_periodic(index, ws)
                Nil
              }
              Error(_) -> {
                let _ = index.purge(index, id)
                Nil
              }
            }
          None -> Nil
        }
      })
    _ -> Nil
  }
}
