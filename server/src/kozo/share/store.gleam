//// Token files locate a workspace. The workspace's live share records
//// decide whether anything is visible and which document may be read.

import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/problem.{type Problem, Missing}
import kozo/doc/service
import kozo/share/share.{
  type Resolved, type ShareError, type Shares, NotFound, Resolved, Shares, Store,
}
import kozo/store/control.{type Control}
import kozo/store/model.{type Share, Share}
import kozo/store/share_locator
import kozo/store/workspace_record
import kozo/sync/model as sync
import kozo/sync/state

/// Read a link's discovery record during migration or public resolution.
pub fn locator(c: Control, token: String) -> Result(Share, Problem) {
  share_locator.read(c, token)
}

/// Used by explicit migration to verify each locator independently.
pub fn legacy_list(
  c: Control,
  workspace_id: String,
) -> Result(List(Share), Problem) {
  use _ <- result.try(case model.valid_workspace_id(workspace_id) {
    True -> Ok(Nil)
    False -> Error(Missing("no such workspace"))
  })
  use found <- result.map(
    control.read(
      c,
      model.workspace_shares_path(workspace_id),
      model.shares_decoder(),
    )
    |> result.map_error(problem.storage_problem),
  )
  option.unwrap(found, [])
}

fn active_legacy(
  c: Control,
  workspace_id: String,
  token: String,
) -> Result(Share, Problem) {
  use all <- result.try(legacy_list(c, workspace_id))
  list.find(all, fn(record) {
    record.token == token && record.workspace_id == workspace_id
  })
  |> result.replace_error(Missing("no such share"))
}

fn update_list(
  c: Control,
  workspace_id: String,
  change: fn(List(Share)) -> Result(#(List(Share), a), ShareError),
) -> Result(a, ShareError) {
  control.update(
    c,
    model.workspace_shares_path(workspace_id),
    model.shares_decoder(),
    model.shares_to_json,
    fn(error) { Store(string.inspect(error)) },
    fn(current) {
      let prior = option.unwrap(current, [])
      use #(after, answer) <- result.map(change(prior))
      case after == prior {
        True -> #(control.Keep, answer)
        False -> #(control.Put(after), answer)
      }
    },
  )
}

fn share_error(error: Problem) -> ShareError {
  case error {
    Missing(_) -> NotFound
    _ -> Store(string.inspect(error))
  }
}

fn living(c: Control, records: List(Share)) -> Result(List(Share), ShareError) {
  list.try_fold(records, [], fn(found, record) {
    case locator(c, record.token) {
      Error(Missing(_)) -> Ok(found)
      Error(error) -> Error(share_error(error))
      Ok(located) if located.workspace_id == record.workspace_id ->
        Ok([record, ..found])
      Ok(_) -> Ok(found)
    }
  })
  |> result.map(list.reverse)
}

fn add(c: Control, new: Share) -> Result(Share, ShareError) {
  use listed <- result.try(
    legacy_list(c, new.workspace_id) |> result.map_error(share_error),
  )
  let same_path = fn(share: Share) { share.path == new.path }
  use existing <- result.try(living(c, list.filter(listed, same_path)))
  case existing {
    [existing, ..] -> Ok(existing)
    [] -> {
      use _ <- result.try(
        share_locator.reserve_ordinary(c, new) |> result.map_error(share_error),
      )
      use all <- update_list(c, new.workspace_id)
      let #(same, others) = list.partition(all, same_path)
      use live <- result.map(living(c, same))
      case live {
        [existing, ..] -> #(all, existing)
        [] -> #([new, ..others], new)
      }
    }
  }
}

pub fn shares(c: Control) -> Shares {
  Shares(
    add: add(c, _),
    get: fn(token) {
      use record <- result.try(
        locator(c, token) |> result.map_error(share_error),
      )
      active_legacy(c, record.workspace_id, token)
      |> result.map_error(share_error)
    },
    remove: fn(workspace_id, token) {
      use all <- update_list(c, workspace_id)
      let listed = list.any(all, fn(s) { s.token == token })
      use belongs <- result.try(case locator(c, token) {
        Error(Missing(_)) -> Ok(listed)
        Error(error) -> Error(share_error(error))
        Ok(record) -> Ok(record.workspace_id == workspace_id)
      })
      case belongs {
        False -> Error(NotFound)
        True -> {
          use _ <- result.map(
            share_locator.retire_ordinary(c, workspace_id, token)
            |> result.map_error(share_error),
          )
          #(list.filter(all, fn(s) { s.token != token }), Nil)
        }
      }
    },
    of_workspace: fn(workspace_id) {
      use listed <- result.try(
        legacy_list(c, workspace_id) |> result.map_error(share_error),
      )
      use all <- result.map(living(c, listed))
      list.sort(all, fn(a, b) { string.compare(a.path, b.path) })
    },
    follow: fn(workspace_id, moves) {
      let targets = dict.from_list(moves)
      use all <- update_list(c, workspace_id)
      let #(going, staying) =
        list.partition(all, fn(s) { dict.has_key(targets, s.path) })
      use live <- result.map(living(c, going))
      let moved =
        list.map(live, fn(s) {
          Share(..s, path: dict.get(targets, s.path) |> result.unwrap(s.path))
        })
      #(list.append(moved, staying), Nil)
    },
  )
}

/// Resolve the token, document and the storage used to render its media.
/// In synchronized spaces the callback supplies a read-only workspace over
/// precisely the View that authorized the share.
pub fn resolve_public(
  c: Control,
  token: String,
  published: fn(state.View) -> Result(service.Workspace, Problem),
) -> Result(Resolved, Problem) {
  use record <- result.try(locator(c, token))
  let root = control.storage(c)
  use registration <- result.try(workspace_record.read(c, record.workspace_id))
  use #(workspace, path, media_authorizer) <- result.try(case registration {
    None | Some(workspace_record.Retired) -> Error(Missing("no such share"))
    Some(workspace_record.Ordinary(_)) -> {
      use share <- result.map(active_legacy(c, record.workspace_id, token))
      let storage = context.workspace_storage(root, record.workspace_id)
      #(
        service.workspace(record.workspace_id, storage, fn(_) { Nil }, fn(_) {
          Ok(Nil)
        }),
        share.path,
        None,
      )
    }
    Some(workspace_record.Synced(location)) -> {
      use view <- result.try(state.open_registered(
        root,
        record.workspace_id,
        location,
      ))
      use object <- result.try(state.public_object(view, token))
      use path <- result.try(state.path_of(view, object.id))
      use workspace <- result.map(published(view))
      #(
        workspace,
        path,
        Some(media_authorizer(c, record.workspace_id, token, view, object)),
      )
    }
  })
  use doc <- result.map(
    service.get(workspace, path)
    |> result.map_error(fn(error) {
      case error {
        service.NotFound -> Missing("no such share")
        service.Storage(error) -> problem.storage_problem(error)
        _ -> problem.Unavailable("shared document could not be read")
      }
    }),
  )
  Resolved(workspace, doc, media_authorizer)
}

fn media_authorizer(
  c: Control,
  workspace_id: String,
  token: String,
  pinned: state.View,
  document: sync.Object,
) -> fn(String, String) -> Result(fn() -> Result(Nil, Problem), Problem) {
  let root = control.storage(c)
  let at = state.cursor(pinned)
  fn(hash, ext) {
    use original <- result.map(state.asset(pinned, hash, ext))
    fn() {
      use current <- result.try(state.probe(root, workspace_id))
      use current <- result.try(option.to_result(
        current,
        Missing("no such share"),
      ))
      use shared <- result.try(state.public_object(current, token))
      use _ <- result.try(
        case
          shared.id == document.id && shared.generation == document.generation
        {
          True -> Ok(Nil)
          False -> Error(Missing("no such share"))
        },
      )
      use _ <- result.try(state.verify_cursor(current, at))
      use referenced <- result.try(state.document_references_asset(
        current,
        shared.id,
        hash,
        ext,
      ))
      use published <- result.try(state.asset(current, hash, ext))
      case
        referenced
        && published.payload_path == original.payload_path
        && published.size == original.size
      {
        True -> Ok(Nil)
        False -> Error(Missing("no such shared asset"))
      }
    }
  }
}
