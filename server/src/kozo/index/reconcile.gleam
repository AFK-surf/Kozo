//// Build the optional index from the published workspace and replay later
//// commits under Redis's reconciliation lock.

import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/index/index.{type Index}
import kozo/index/redis
import kozo/index/sync_index
import kozo/store/id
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

const lock_seconds = "300"

const cooldown_seconds = "60"

pub const unlock_script =
  "-- kozo:unlock v1
if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) else return 0 end"

pub const renew_script =
  "-- kozo:renew v1
if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('EXPIRE', KEYS[1], ARGV[2]) else return 0 end"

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
  let started = id.now_ms()
  locked(index, state.workspace(view).id, fn(lock, token) {
    use counts <- result.map(
      sync_index.refresh(
        index,
        view,
        lock,
        token,
        lock_seconds,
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
      took_ms: id.now_ms() - started,
    )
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
