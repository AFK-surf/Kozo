//// Share records in the control plane (AGENTS.md §1.1): one entity per token
//// for the public routes, and one per workspace listing its shares.

import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/share/share.{type ShareError, type Shares, NotFound, Shares, Store}
import kozo/storage/port.{type StorageError}
import kozo/store/control.{type Control}
import kozo/store/model.{type Share, Share}

/// Tokens name files: 32 URL-safe characters and nothing else.
fn valid(token: String) -> Bool {
  string.length(token) == 32
  && list.all(string.to_graphemes(token), string.contains(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
    _,
  ))
}

fn get(c: Control, token: String) -> Result(Share, ShareError) {
  case valid(token) {
    False -> Error(NotFound)
    True ->
      case control.read(c, model.share_path(token), model.share_decoder()) {
        Ok(Some(found)) -> Ok(found)
        Ok(None) -> Error(NotFound)
        Error(e) -> Error(failed(e))
      }
  }
}

fn failed(error: StorageError) -> ShareError {
  Store(string.inspect(error))
}

/// Change a workspace's shares, one change at a time in this node: its list
/// and each token's own entity together, so that a move never writes back a
/// share that was revoked meanwhile.
fn change(
  c: Control,
  workspace_id: String,
  work: fn(List(Share)) -> Result(a, ShareError),
) -> Result(a, ShareError) {
  control.update(
    c,
    model.workspace_shares_path(workspace_id),
    model.shares_decoder(),
    model.shares_to_json,
    failed,
    fn(current) {
      use answer <- result.map(work(option.unwrap(current, [])))
      #(control.Keep, answer)
    },
  )
}

fn write_list(
  c: Control,
  workspace_id: String,
  all: List(Share),
) -> Result(Nil, ShareError) {
  control.write(
    c,
    model.workspace_shares_path(workspace_id),
    model.shares_to_json(all),
  )
  |> result.map_error(failed)
}

fn write_token(c: Control, share: Share) -> Result(Nil, ShareError) {
  control.write(c, model.share_path(share.token), model.share_to_json(share))
  |> result.map_error(failed)
}

/// Those of the listed shares whose links work.  A share is over when its own
/// entity is gone, whatever the list says: a revocation that stopped halfway,
/// or another replica that wrote the list at the same time, leaves it there.
/// To write its entity again would bring a revoked link back.
fn living(c: Control, listed: List(Share)) -> Result(List(Share), ShareError) {
  list.try_fold(listed, [], fn(live, s) {
    case get(c, s.token) {
      Ok(_) -> Ok([s, ..live])
      Error(NotFound) -> Ok(live)
      Error(e) -> Error(e)
    }
  })
  |> result.map(list.reverse)
}

pub fn shares(c: Control) -> Shares {
  Shares(
    // Listed first: a crash in between leaves a listed share that answers
    // 404 and can be revoked, never a live link that nobody can see.
    add: fn(new) {
      use all <- change(c, new.workspace_id)
      let #(same, others) = list.partition(all, fn(s) { s.path == new.path })
      use live <- result.try(living(c, same))
      case live {
        // Its entity at the listed path again: a move may have stopped halfway.
        [existing, ..] -> write_token(c, existing) |> result.replace(existing)
        [] -> {
          use _ <- result.try(write_list(c, new.workspace_id, [new, ..others]))
          write_token(c, new) |> result.replace(new)
        }
      }
    },
    get: get(c, _),
    // The link dies first, then leaves the list.
    remove: fn(workspace_id, token) {
      use all <- change(c, workspace_id)
      let is_listed = list.any(all, fn(s) { s.token == token })
      use is_ours <- result.try(case get(c, token) {
        Ok(found) -> Ok(found.workspace_id == workspace_id)
        Error(NotFound) -> Ok(is_listed)
        Error(e) -> Error(e)
      })
      case is_ours {
        False -> Error(NotFound)
        True -> {
          use _ <- result.try(
            control.remove(c, model.share_path(token))
            |> result.map_error(failed),
          )
          case is_listed {
            False -> Ok(Nil)
            True ->
              list.filter(all, fn(s) { s.token != token })
              |> write_list(c, workspace_id, _)
          }
        }
      }
    },
    // The links first, then the list: until the list has them, the same move
    // finds them again.
    follow: fn(workspace_id, moves) {
      let to = dict.from_list(moves)
      use all <- change(c, workspace_id)
      let #(going, staying) =
        list.partition(all, fn(s) { dict.has_key(to, s.path) })
      case going {
        [] -> Ok(Nil)
        _ -> {
          use live <- result.try(living(c, going))
          let moved =
            list.map(live, fn(s) {
              Share(..s, path: dict.get(to, s.path) |> result.unwrap(s.path))
            })
          use _ <- result.try(list.try_each(moved, write_token(c, _)))
          write_list(c, workspace_id, list.append(moved, staying))
        }
      }
    },
    of_workspace: fn(workspace_id) {
      control.read(
        c,
        model.workspace_shares_path(workspace_id),
        model.shares_decoder(),
      )
      |> result.map_error(failed)
      |> result.map(fn(all) {
        option.unwrap(all, [])
        |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
      })
    },
  )
}
