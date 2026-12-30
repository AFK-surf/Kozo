//// Check the recovered workspace before giving it a new publication epoch.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem
import kozo/maintenance/tree
import kozo/share/store as share_store
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/sync/engine
import kozo/sync/model
import kozo/sync/reachability
import kozo/sync/state.{type View}

const page_size = 128

pub fn verify(root: Storage) -> Result(Nil, String) {
  each_workspace(root, fn(_, view) {
    use _ <- result.try(verify_shares(root, view))
    reachability.verify(view) |> result.map_error(string.inspect)
  })
}

pub fn finish(root: Storage, restore_id: String) -> Result(Nil, String) {
  each_workspace(root, fn(workspace, view) {
    use _ <- result.try(verify_shares(root, view))
    engine.restore_epoch(root, workspace, restore_id)
    |> result.map_error(string.inspect)
    |> result.replace(Nil)
  })
}

/// Visit every canonical registration, including a synchronized workspace
/// whose payload is absent from the archive.
fn each_workspace(
  root: Storage,
  run: fn(String, View) -> Result(Nil, String),
) -> Result(Nil, String) {
  let dir = ".kozo/workspaces"
  use workspaces <- result.try(
    control.names(control.new(root), dir)
    |> result.map_error(tree.error(dir, _)),
  )
  list.try_each(workspaces, fn(workspace) {
    use view <- result.try(
      state.probe(root, workspace) |> result.map_error(string.inspect),
    )
    case view {
      None -> Ok(Nil)
      Some(view) -> run(workspace, view)
    }
  })
}

fn verify_shares(root: Storage, view: View) -> Result(Nil, String) {
  let workspace = state.workspace(view).id
  each_page(engine.shares(view, _, page_size), None, fn(share) {
    case state.public_object(view, share.token) {
      Error(problem.Missing(_)) -> Ok(Nil)
      Error(reason) -> Error(string.inspect(reason))
      Ok(_) ->
        case share_store.locator(control.new(root), share.token) {
          Ok(locator) if locator.workspace_id == workspace -> Ok(Nil)
          _ -> Error("restored public share locator differs from its workspace")
        }
    }
  })
}

fn each_page(
  read: fn(Option(String)) -> Result(model.Page(a), problem.Problem),
  after: Option(String),
  check: fn(a) -> Result(Nil, String),
) -> Result(Nil, String) {
  use page <- result.try(read(after) |> result.map_error(string.inspect))
  use _ <- result.try(list.try_each(page.items, check))
  case page.next {
    None -> Ok(Nil)
    Some(next) if Some(next) != after -> each_page(read, Some(next), check)
    _ -> Error("restored workspace pagination did not advance")
  }
}
