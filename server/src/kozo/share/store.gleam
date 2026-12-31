//// A public locator identifies the workspace. A published document's
//// identity and effective media references decide what the link can read.

import gleam/list
import gleam/option
import gleam/result
import kozo/auth/problem.{type Problem, Missing}
import kozo/doc/published
import kozo/doc/service
import kozo/maintenance/upgrade
import kozo/share/share.{type Resolved, Resolved}
import kozo/store/control.{type Control}
import kozo/store/model.{type Share}
import kozo/store/share_locator
import kozo/store/workspace_record
import kozo/sync/model as sync
import kozo/sync/state

/// Resolve exactly one published view, after authorizing an old locator
/// against the legacy active index or the verified candidate.
pub fn resolve_public(c: Control, token: String) -> Result(Resolved, Problem) {
  use record <- result.try(share_locator.read(c, token))
  use registration <- result.try(workspace_record.read(c, record.workspace_id))
  use registration <- result.try(option.to_result(
    registration,
    Missing("no such share"),
  ))
  use _ <- result.try(authorize_upgrade(c, record, registration))
  use view <- result.try(upgrade.ensure(c, record.workspace_id, registration))
  use object <- result.try(state.public_object(view, token))
  use path <- result.try(state.path_of(view, object.id))
  let storage = published.files(view, view.space)
  let workspace = service.workspace(storage)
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
  Resolved(
    storage,
    doc,
    media_authorizer(c, record.workspace_id, token, view, object),
  )
}

fn authorize_upgrade(
  c: Control,
  record: Share,
  registration: workspace_record.Registration,
) -> Result(Nil, Problem) {
  case registration {
    workspace_record.Retired -> Error(Missing("no such share"))
    workspace_record.Synced(_) -> Ok(Nil)
    workspace_record.Verified(_, location) -> {
      use view <- result.try(state.open_registered(
        control.storage(c),
        record.workspace_id,
        location,
      ))
      state.public_object(view, record.token) |> result.replace(Nil)
    }
    workspace_record.Ordinary(_) | workspace_record.Migrating(_) -> {
      use candidates <- result.try(share_locator.legacy_list(
        c,
        record.workspace_id,
      ))
      case list.filter(candidates, fn(share) { share.token == record.token }) {
        [active] ->
          case share_locator.matches_legacy(record, active) {
            True -> Ok(Nil)
            False -> Error(Missing("no such share"))
          }
        _ -> Error(Missing("no such share"))
      }
    }
  }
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
    use original <- result.try(state.asset(pinned, hash, ext))
    use referenced <- result.try(state.document_references_asset(
      pinned,
      document.id,
      hash,
      ext,
    ))
    use _ <- result.map(case referenced {
      True -> Ok(Nil)
      False -> Error(Missing("no such shared asset"))
    })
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
