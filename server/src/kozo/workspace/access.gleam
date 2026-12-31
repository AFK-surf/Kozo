//// Workspace RBAC: owner > admin > member. A caller outside the workspace
//// sees Missing, including before authorization to start a legacy upgrade.

import gleam/option.{None, Some}
import gleam/result
import kozo/auth/context.{type AuthContext}
import kozo/auth/problem.{type Problem, Forbidden, Missing}
import kozo/maintenance/upgrade
import kozo/store/control.{type Control}
import kozo/store/model.{type Membership, type Role, type Workspace}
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

/// Read just the summary for an account's list, without starting migration.
pub fn summary(c: Control, ws_id: String) -> Result(Workspace, Problem) {
  use registration <- result.try(workspace_record.read(c, ws_id))
  case registration {
    Some(workspace_record.Ordinary(ws)) -> Ok(ws)
    Some(workspace_record.Migrating(origin))
    | Some(workspace_record.Verified(origin, _)) -> Ok(origin.workspace)
    Some(workspace_record.Synced(location)) -> {
      use view <- result.try(state.open_registered(
        control.storage(c),
        ws_id,
        location,
      ))
      use _ <- result.map(state.not_terminated(view))
      state.workspace(view)
    }
    None | Some(workspace_record.Retired) -> Error(Missing("no such workspace"))
  }
}

/// Open the authoritative root after checking the current credential and
/// role. The same check gates upgrading an older registration.
pub fn resolve(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
) -> Result(state.View, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use view <- result.try(
    open(ctx.store, ws_id, fn(ws) {
      check(ws, user.id, min) |> result.replace(Nil)
    }),
  )
  use _ <- result.map(state.not_terminated(view))
  view
}

/// Authorization runs on the legacy ACL before scheduling the upgrade and
/// on the published view before use. A caller replaying a deletion can ask
/// for its terminal receipt through the engine.
pub fn open(
  c: Control,
  ws_id: String,
  authorize: fn(Workspace) -> Result(Nil, Problem),
) -> Result(state.View, Problem) {
  use registration <- result.try(workspace_record.read(c, ws_id))
  use record <- result.try(case registration {
    None | Some(workspace_record.Retired) -> Error(Missing("no such workspace"))
    Some(record) -> Ok(record)
  })
  use _ <- result.try(case record {
    workspace_record.Ordinary(ws) -> authorize(ws)
    workspace_record.Migrating(origin) | workspace_record.Verified(origin, _) ->
      authorize(origin.workspace)
    workspace_record.Synced(_) | workspace_record.Retired -> Ok(Nil)
  })
  use view <- result.try(upgrade.ensure(c, ws_id, record))
  use _ <- result.map(authorize(state.workspace(view)))
  view
}

/// Workspace IDs name instance storage paths.
pub fn valid_id(ws_id: String) -> Result(Nil, Problem) {
  case model.valid_workspace_id(ws_id) {
    True -> Ok(Nil)
    False -> Error(Missing("no such workspace"))
  }
}
