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
//// compare-and-delete in one script each).  A build ends in one script that,
//// only while the lock is still its own, marks the index `ready` and
//// releases the lock: `ready` is never seen with the lock still held.  A
//// release lost with the connection leaves the lock to its 300 s term.
////
//// A build never hides an update: it reads the index's `gen` before
//// anything else, and its end marks the index `ready` only if `gen` has not
//// moved (an update lost meanwhile: `INCR gen`, then `DEL state`); else it
//// is given up (`superseded`) and the next use builds again.  And it never
//// writes over a newer one: it
//// indexes or drops a document only if the document's `stamp` in the
//// index (new at each write) is still the one it saw before listing the
//// storage (`kozo:reindex`, `kozo:drop-if`).
////
//// Writes go on meanwhile.  The index's members are read before the storage
//// is listed, so a document created in between is never taken for a ghost;
//// a document gone when it is read is dropped, never indexed empty.

import gleam/bit_array
import gleam/crypto
import gleam/dict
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
import kozo/index/sync_index
import kozo/storage/port
import kozo/sync/state.{type View}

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

/// The end of a build, while the lock (`KEYS[1]`) is still `ARGV[1]` and
/// the index has lost no update since the build began (`KEYS[6]`, its `gen`,
/// is still `ARGV[4]`): the index is `ready`, reconciled at `ARGV[2]`, listed
/// among the workspaces (`ARGV[3]`), its cooldown cleared and the lock
/// released, all at once.  `0`, and nothing written, when the lock is no
/// longer its own; `2`, nothing written and the lock kept, when updates were
/// lost meanwhile (the build is given up).
pub const finish_script =
  "-- kozo:finish v2
if redis.call('GET', KEYS[1]) ~= ARGV[1] then return 0 end
if (redis.call('GET', KEYS[6]) or '0') ~= ARGV[4] then return 2 end
redis.call('SET', KEYS[2], 'ready')
redis.call('SET', KEYS[3], ARGV[2])
redis.call('SADD', KEYS[4], ARGV[3])
redis.call('DEL', KEYS[5])
redis.call('DEL', KEYS[1])
return 1"

pub const renew_script =
  "-- kozo:renew v1
if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('EXPIRE', KEYS[1], ARGV[2]) else return 0 end"

/// Whether the workspace's index is ready; when it is not, a build starts in
/// the background, unless one started less than a minute ago (it is running,
/// or it failed: then requests do not start one each).
pub fn ensure(index: Index, ws: Workspace) -> Result(Bool, index.IndexError) {
  use ready <- result.map(index.ready(index, ws.key))
  schedule(index, ws.key, ready, fn() {
    let _ = build(index, ws)
    Nil
  })
  ready
}

pub fn ensure_sync(index: Index, view: View) -> Result(Bool, index.IndexError) {
  use ready <- result.map(sync_index.ready(index, view))
  schedule(index, state.workspace(view).id, ready, fn() {
    let _ = advance_sync(index, view)
    Nil
  })
  ready
}

/// Run the Redis read only against the pinned workspace publication.
pub fn read_sync(
  index: Index,
  view: View,
  read: fn() -> Result(a, index.IndexError),
) -> Result(a, index.IndexError) {
  case sync_index.query(index, view, read) {
    Error(index.Building) -> {
      let _ = ensure_sync(index, view)
      Error(index.Building)
    }
    answer -> answer
  }
}

fn schedule(index: Index, id: String, ready: Bool, work: fn() -> Nil) -> Nil {
  case ready {
    True -> Nil
    False ->
      case
        redis.command(index.client, [
          "SET",
          index.cooldown_key(id),
          "1",
          "NX",
          "EX",
          cooldown_seconds,
        ])
      {
        Ok(redis.Simple(_)) -> {
          process.spawn_unlinked(work)
          Nil
        }
        _ -> Nil
      }
  }
}

pub fn run_sync(index: Index, view: View) -> Result(Outcome, ReconcileError) {
  reconcile_sync(index, view, True)
}

pub fn advance_sync(
  index: Index,
  view: View,
) -> Result(Outcome, ReconcileError) {
  reconcile_sync(index, view, False)
}

fn reconcile_sync(
  index: Index,
  view: View,
  rebuild_current: Bool,
) -> Result(Outcome, ReconcileError) {
  let started = now_ms()
  locked(index, state.workspace(view).id, fn(lock, token) {
    use counts <- result.map(
      sync_index.refresh(
        index,
        view,
        lock,
        token,
        lock_seconds,
        started,
        rebuild_current,
      )
      |> result.map_error(Failed),
    )
    Outcome(
      docs: counts.docs,
      folders: counts.folders,
      reindexed: counts.reindexed,
      removed: counts.removed,
      skipped: 0,
      took_ms: now_ms() - started,
    )
  })
}

/// The first build, unless another one finished while this one was being
/// started (it saw the state before that build set it): then nothing is
/// walked again.
fn build(
  index: Index,
  ws: Workspace,
) -> Result(Option(Outcome), ReconcileError) {
  locked(index, ws.key, fn(lock, token) {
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
  locked(index, ws.key, fn(lock, token) { reconcile(index, ws, lock, token) })
}

/// `run`, unless another replica reconciled the workspace within the last
/// half period.
pub fn run_periodic(
  index: Index,
  ws: Workspace,
) -> Result(Option(Outcome), ReconcileError) {
  locked(index, ws.key, fn(lock, token) {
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
  id: String,
  work: fn(String, String) -> Result(a, ReconcileError),
) -> Result(a, ReconcileError) {
  let lock = index.lock_key(id)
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
      // Released only if it is still ours (it may have expired meanwhile,
      // or the build's end released it).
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

/// Build or reconcile, and end it (`finish`).  Updates lost meanwhile give
/// it up: the index stays not `ready`, and the next use builds it again.
fn reconcile(
  index: Index,
  ws: Workspace,
  lock: String,
  token: String,
) -> Result(Outcome, ReconcileError) {
  let started = now_ms()
  let id = ws.key
  let send = fn(groups) { send_all(index, lock, token, groups) }
  // Read before anything else: an update lost from now on changes it.
  use gen <- result.try(
    redis.command(index.client, ["GET", index.gen_key(id)])
    |> result.map_error(Failed)
    |> result.map(fn(r) { redis.text(r) |> option.unwrap("0") }),
  )
  // Search is optional: listing works on any Redis.
  let _ = index.ensure_fts(index)
  // What the index holds is read first, the storage after: whatever is
  // created in between is in the storage's listing or written by its own
  // request, never taken for a ghost.
  use all_docs <- result.try(members(index, index.all_docs_key(id)))
  use all_dirs <- result.try(members(index, index.all_dirs_key(id)))
  // Each folder's own sets too: the commands of two replicas may interleave,
  // leaving a path in its folder's set and not in the workspace's.
  let every = ["", ..all_dirs]
  use in_folders <- result.try(members_of(
    index,
    list.map(every, index.docs_key(id, _)),
  ))
  use below_folders <- result.try(members_of(
    index,
    list.map(every, index.dirs_key(id, _)),
  ))
  let indexed_docs = union(all_docs, in_folders)
  let indexed_dirs = union(all_dirs, below_folders)
  // What each indexed document's hash says (its size, mtime and `stamp`),
  // once, before the storage is listed: what is unchanged is not read
  // again, and a ghost is removed or a document written only if nobody
  // wrote it since.
  use seen_before <- result.try(observe(index, id, indexed_docs))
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
      list.map(gone_docs, fn(p) {
        #(p, index.drop_if_commands(id, p, stamp_of(seen_before, p)))
      }),
      list.map(gone_dirs, fn(f) { #(f, index.drop_folder_commands(id, [f])) }),
    )),
  )
  // A listed document the index does not list may still have a hash (a
  // write cut off between its `HSET` and its `ZADD`s, the set lost): seen
  // now, before it is read, like the others.
  use seen_before <- result.try(
    list.filter(entries, fn(e) { !dict.has_key(seen_before, e.path) })
    |> list.map(fn(e) { e.path })
    |> observe(index, id, _)
    |> result.map(dict.merge(seen_before, _)),
  )
  // Re-read only what is new or changed since it was indexed, writing over
  // the hash it was seen with only.
  let stale =
    list.filter_map(entries, fn(e) {
      case dict.get(seen_before, e.path) {
        Ok(Seen(size: Some(size), mtime: Some(mtime), ..))
          if size == e.size && mtime == e.mtime_ms
        -> Error(Nil)
        Ok(seen) -> Ok(#(e, seen.stamp))
        Error(_) -> Ok(#(e, None))
      }
    })
  use #(refused, vanished) <- result.try(
    list.sized_chunk(stale, 50)
    |> list.try_fold(#(0, set.new()), fn(acc, part) {
      use read_back <- result.try(
        list.try_map(part, fn(entry) {
          let #(e, seen) = entry
          use doc <- result.map(read(ws, e))
          #(e, seen, doc)
        }),
      )
      let groups =
        list.map(read_back, fn(r) {
          case r {
            #(e, seen, Some(doc)) -> #(
              e.path,
              index.reindex_commands(id, doc, seen),
            )
            // Gone since the listing: dropped, never indexed empty.
            #(e, seen, None) -> #(
              e.path,
              index.drop_if_commands(id, e.path, seen),
            )
          }
        })
      let gone =
        list.fold(read_back, acc.1, fn(gone, r) {
          case r {
            #(e, _, None) -> set.insert(gone, e.path)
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
  use _ <- result.map(finish(index, id, lock, token, done, gen))
  Outcome(
    docs: list.length(entries),
    folders: list.length(folders),
    reindexed: list.length(stale) - set.size(vanished),
    removed: list.length(gone_docs) + list.length(gone_dirs),
    skipped: refused,
    took_ms: done - started,
  )
}

/// What a document's hash held when a build looked.
type Seen {
  Seen(size: Option(Int), mtime: Option(Int), stamp: Option(String))
}

/// The size, mtime and `stamp` each of `paths` has in the index.
fn observe(
  index: Index,
  id: String,
  paths: List(String),
) -> Result(dict.Dict(String, Seen), ReconcileError) {
  let number = fn(r) {
    option.then(redis.text(r), fn(t) { int.parse(t) |> option.from_result })
  }
  list.sized_chunk(paths, chunk)
  |> list.try_map(fn(part) {
    redis.pipeline(
      index.client,
      list.map(part, fn(p) {
        ["HMGET", index.doc_key(id, p), "size", "updated_at", "stamp"]
      }),
    )
    |> result.map_error(Failed)
    |> result.map(fn(replies) {
      list.zip(part, replies)
      |> list.map(fn(pair) {
        let seen = case pair.1 {
          redis.Array([size, mtime, stamp]) ->
            Seen(number(size), number(mtime), redis.text(stamp))
          _ -> Seen(None, None, None)
        }
        #(pair.0, seen)
      })
    })
  })
  |> result.map(fn(parts) { dict.from_list(list.flatten(parts)) })
}

fn stamp_of(seen: dict.Dict(String, Seen), at: String) -> Option(String) {
  case dict.get(seen, at) {
    Ok(s) -> s.stamp
    Error(_) -> None
  }
}

/// Mark the index `ready` and release the lock, in one script and only while
/// the lock is still `token` and the index's `gen` still `gen`
/// (`finish_script`).  Updates lost while it ran give the build up
/// (`superseded`): the index stays not `ready`, and `locked` releases the
/// lock.
fn finish(
  index: Index,
  id: String,
  lock: String,
  token: String,
  done: Int,
  gen: String,
) -> Result(Nil, ReconcileError) {
  let command = [
    "EVAL",
    finish_script,
    "6",
    lock,
    index.state_key(id),
    index.reconciled_key(id),
    index.workspaces_key,
    index.cooldown_key(id),
    index.gen_key(id),
    token,
    int.to_string(done),
    id,
    gen,
  ]
  case redis.command(index.client, command) {
    Ok(redis.Integer(1)) -> Ok(Nil)
    Ok(redis.Integer(2)) -> Error(Failed("superseded"))
    // Not ours any more: whoever has it ends the build.
    Ok(redis.Integer(_)) -> Error(Failed("lost the workspace's index lock"))
    Ok(_) -> Error(Failed("unexpected reply to the build's end"))
    Error(why) -> Error(Failed(why))
  }
}

/// The document as it is in the storage: `None` when it is gone.  One that
/// is not text (or too large, or not for us to read) is still listed, by its
/// name.  A storage that does not answer ends the pass: kept by its name
/// alone, the document would look indexed (same size and time) to every
/// later pass.
fn read(
  ws: Workspace,
  entry: service.Entry,
) -> Result(Option(service.Doc), ReconcileError) {
  case service.get(ws, entry.path) {
    Ok(doc) -> Ok(Some(doc))
    Error(service.NotFound) -> Ok(None)
    Error(service.Storage(port.ConnectionFailed(_) as e))
    | Error(service.Storage(port.IoError(_) as e))
    | Error(service.Storage(port.HostKeyMismatch(..) as e)) ->
      Error(Failed("storage: " <> string.inspect(e)))
    Error(_) ->
      Ok(
        Some(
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
        ),
      )
  }
}

fn members(index: Index, key: String) -> Result(List(String), ReconcileError) {
  members_of(index, [key])
}

/// The members of all the sorted sets `keys`.
fn members_of(
  index: Index,
  keys: List(String),
) -> Result(List(String), ReconcileError) {
  list.sized_chunk(keys, chunk)
  |> list.try_map(fn(part) {
    redis.pipeline(
      index.client,
      list.map(part, fn(key) { ["ZRANGEBYLEX", key, "-", "+"] }),
    )
    |> result.map_error(Failed)
    |> result.map(
      list.flat_map(_, fn(reply) {
        case reply {
          redis.Array(items) ->
            list.filter_map(items, fn(i) {
              redis.text(i) |> option.to_result(Nil)
            })
          _ -> []
        }
      }),
    )
  })
  |> result.map(list.flatten)
}

fn union(a: List(String), b: List(String)) -> List(String) {
  set.to_list(set.union(set.from_list(a), set.from_list(b)))
}

/// Visit every indexed workspace every `index.reconcile_ms` (0: never).
/// The caller advances a synchronized index or reconciles ordinary files,
/// and only purges a workspace when its absence is confirmed.
pub fn start_periodic(index: Index, run: fn(String) -> Nil) -> Nil {
  case index.reconcile_ms > 0 {
    False -> Nil
    True -> {
      process.spawn_unlinked(fn() { periodic(index, run) })
      Nil
    }
  }
}

fn periodic(index: Index, run: fn(String) -> Nil) {
  process.sleep(index.reconcile_ms)
  each_workspace(index, run)
  periodic(index, run)
}

/// One pass of the ordinary-file periodic reconciliation.
pub fn sweep(
  index: Index,
  workspace: fn(String) -> Result(Option(Workspace), Nil),
) -> Nil {
  each_workspace(index, fn(id) {
    case workspace(id) {
      Ok(Some(ws)) -> {
        let _ = run_periodic(index, ws)
        Nil
      }
      Ok(None) -> {
        let _ = index.purge(index, id)
        Nil
      }
      Error(_) -> Nil
    }
  })
}

fn each_workspace(index: Index, run: fn(String) -> Nil) -> Nil {
  case redis.command(index.client, ["SMEMBERS", index.workspaces_key]) {
    Ok(redis.Array(ids)) ->
      list.each(ids, fn(reply) {
        case redis.text(reply) {
          Some(id) -> run(id)
          None -> Nil
        }
      })
    _ -> Nil
  }
}

/// The same file inventory used to build the ordinary workspace index. The
/// offline migration CLI uses it to compare the staged baseline before activation.
pub fn legacy_entries(
  ws: Workspace,
) -> Result(#(List(service.Folder), List(service.Entry)), service.DocError) {
  service.scan_all(ws)
}
