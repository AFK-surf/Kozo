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
import kozo/share/share.{type Resolved, type Shares, Resolved, Shares}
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
  change: fn(List(Share)) -> #(List(Share), a),
) -> Result(a, String) {
  control.update(
    c,
    model.workspace_shares_path(workspace_id),
    model.shares_decoder(),
    model.shares_to_json,
    string.inspect,
    fn(current) {
      let prior = option.unwrap(current, [])
      let #(after, answer) = change(prior)
      case after == prior {
        True -> Ok(#(control.Keep, answer))
        False -> Ok(#(control.Put(after), answer))
      }
    },
  )
}

fn add(c: Control, new: Share) -> Result(Share, String) {
  use known <- result.try(
    legacy_list(c, new.workspace_id) |> result.map_error(string.inspect),
  )
  case list.find(known, fn(s) { s.path == new.path }) {
    Ok(existing) -> Ok(existing)
    Error(_) -> {
      use _ <- result.try(
        share_locator.reserve_ordinary(c, new)
        |> result.map_error(string.inspect),
      )
      update_list(c, new.workspace_id, fn(all) {
        case list.find(all, fn(s) { s.path == new.path }) {
          Ok(existing) -> #(all, existing)
          Error(_) -> #([new, ..all], new)
        }
      })
    }
  }
}

pub fn shares(c: Control) -> Shares {
  Shares(
    put: add(c, _),
    get: fn(token) {
      use record <- result.try(locator(c, token) |> result.replace_error(Nil))
      active_legacy(c, record.workspace_id, token) |> result.replace_error(Nil)
    },
    delete: fn(token) {
      case locator(c, token) {
        Error(Missing(_)) -> Ok(Nil)
        Error(error) -> Error(string.inspect(error))
        Ok(record) ->
          update_list(c, record.workspace_id, fn(all) {
            #(list.filter(all, fn(s) { s.token != token }), Nil)
          })
      }
    },
    of_workspace: fn(workspace_id) {
      legacy_list(c, workspace_id)
      |> result.unwrap([])
      |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
    },
    move: fn(workspace_id, moves) {
      let targets = dict.from_list(moves)
      update_list(c, workspace_id, fn(all) {
        let after =
          list.map(all, fn(s) {
            case dict.get(targets, s.path) {
              Ok(dest) -> Share(..s, path: dest)
              Error(_) -> s
            }
          })
        #(after, Nil)
      })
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
          Nil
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
