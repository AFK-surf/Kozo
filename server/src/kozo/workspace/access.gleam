//// Workspace RBAC: `owner` > `admin` > `member`.  A workspace the caller is
//// not a member of answers `Missing`, so ids cannot be probed.

import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/context.{type AuthContext}
import kozo/auth/problem.{type Problem, Forbidden, Missing}
import kozo/storage/port.{type Storage}
import kozo/store/control.{type Control}
import kozo/store/model.{type Membership, type Role, type User, type Workspace}
import kozo/store/workspace_record
import kozo/sync/state

pub fn rank(role: Role) -> Int {
  model.role_rank(role)
}

pub fn role_name(role: Role) -> String {
  model.role_name(role)
}

pub fn parse_role(name: String) -> Result(Role, Problem) {
  model.parse_role(name)
  |> result.replace_error(problem.Invalid("role must be owner, admin or member"))
}

pub fn membership(ws: Workspace, user_id: String) -> Result(Membership, Nil) {
  model.membership(ws, user_id)
}

/// The caller's membership if their role is at least `min`.
pub fn check(
  ws: Workspace,
  user_id: String,
  min: Role,
) -> Result(Membership, Problem) {
  case membership(ws, user_id) {
    Error(_) -> Error(Missing("no such workspace"))
    Ok(m) ->
      case rank(m.role) >= rank(min) {
        True -> Ok(m)
        False ->
          Error(Forbidden(
            "this needs the " <> role_name(min) <> " role in the workspace",
          ))
      }
  }
}

pub fn read(c: Control, ws_id: String) -> Result(Workspace, Problem) {
  read_with_mode(c, ws_id) |> result.map(fn(found) { found.0 })
}

/// Read membership and mode from the same source. A registered sync format
/// that is currently unreadable must never fall through to ordinary files.
pub fn read_with_mode(
  c: Control,
  ws_id: String,
) -> Result(#(Workspace, String), Problem) {
  use #(ws, revision) <- result.map(read_with_revision(c, ws_id))
  case revision {
    None -> #(ws, "files")
    Some(_) -> #(ws, "sync_v1")
  }
}

pub fn read_with_revision(
  c: Control,
  ws_id: String,
) -> Result(#(Workspace, Option(Int)), Problem) {
  use record <- result.try(workspace_record.read(c, ws_id))
  case record {
    Some(workspace_record.Ordinary(ws)) -> Ok(#(ws, None))
    Some(workspace_record.Synced(location)) -> {
      use view <- result.try(state.open_registered(
        control.storage(c),
        ws_id,
        location,
      ))
      use _ <- result.map(live(view))
      #(state.workspace(view), Some(state.members_rev(view)))
    }
    None | Some(workspace_record.Retired) -> Error(Missing("no such workspace"))
  }
}

/// Explicit migration can only read ordinary source metadata before activation.
pub fn read_plain(c: Control, ws_id: String) -> Result(Workspace, Problem) {
  use record <- result.try(workspace_record.read(c, ws_id))
  case record {
    Some(workspace_record.Ordinary(ws)) -> Ok(ws)
    Some(workspace_record.Synced(_)) ->
      Error(problem.Conflict("workspace is already synchronized"))
    None | Some(workspace_record.Retired) -> Error(Missing("no such workspace"))
  }
}

/// The workspace and the caller's membership, if their role is at least
/// `min`.
pub fn require(
  c: Control,
  user: User,
  ws_id: String,
  min: Role,
) -> Result(#(Workspace, Membership), Problem) {
  use _ <- result.try(valid_id(ws_id))
  use ws <- result.try(read(c, ws_id))
  use m <- result.map(check(ws, user.id, min))
  #(ws, m)
}

/// Workspace ids name files: only `ws_` and Crockford base32.
pub fn valid_id(ws_id: String) -> Result(Nil, Problem) {
  case model.valid_workspace_id(ws_id) {
    True -> Ok(Nil)
    False -> Error(Missing("no such workspace"))
  }
}

pub type Resolved {
  Ordinary(Storage)
  Synced(state.View)
}

/// Check the role once against the root that will serve the request.
pub fn resolve(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
) -> Result(Resolved, Problem) {
  use user <- result.try(context.require_user(ctx))
  use record <- result.try(workspace_record.read(ctx.store, ws_id))
  case record {
    Some(workspace_record.Ordinary(ws)) -> {
      use _ <- result.map(check(ws, user.id, min))
      Ordinary(context.workspace_storage(ctx.services.storage, ws_id))
    }
    Some(workspace_record.Synced(location)) -> {
      use _ <- result.try(context.revalidate(ctx))
      use view <- result.try(state.open_registered(
        control.storage(ctx.store),
        ws_id,
        location,
      ))
      use _ <- result.try(live(view))
      use _ <- result.map(check(state.workspace(view), user.id, min))
      Synced(view)
    }
    None | Some(workspace_record.Retired) -> Error(Missing("no such workspace"))
  }
}

fn live(view: state.View) -> Result(Nil, Problem) {
  case state.terminated(view) {
    True -> Error(Missing("no such workspace"))
    False -> Ok(Nil)
  }
}

/// The ordinary-file entry point. The synchronized publication tree cannot
/// be accessed as a writable directory.
pub fn storage(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
) -> Result(Storage, Problem) {
  use resolved <- result.try(resolve(ctx, ws_id, min))
  case resolved {
    Ordinary(storage) -> Ok(storage)
    Synced(_) ->
      Error(problem.PreconditionRequired(
        "synchronized operations need a published view",
      ))
  }
}
