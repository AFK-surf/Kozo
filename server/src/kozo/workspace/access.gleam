//// Workspace RBAC: `owner` > `admin` > `member`.  A workspace the caller is
//// not a member of answers `Missing`, so ids cannot be probed.

import gleam/list
import gleam/option.{Some}
import gleam/result
import kozo/auth/context.{type AuthContext}
import kozo/auth/problem.{type Problem, Forbidden, Missing}
import kozo/storage/port.{type Storage}
import kozo/store/control.{type Control}
import kozo/store/model.{type Membership, type Role, type User, type Workspace}

pub fn rank(role: Role) -> Int {
  case role {
    model.Member -> 1
    model.Admin -> 2
    model.Owner -> 3
  }
}

pub fn role_name(role: Role) -> String {
  model.role_name(role)
}

pub fn parse_role(name: String) -> Result(Role, Problem) {
  model.parse_role(name)
  |> result.replace_error(problem.Invalid("role must be owner, admin or member"))
}

pub fn membership(ws: Workspace, user_id: String) -> Result(Membership, Nil) {
  list.find(ws.members, fn(m) { m.user_id == user_id })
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
  case control.read(c, model.workspace_path(ws_id), model.workspace_decoder()) {
    Ok(Some(ws)) -> Ok(ws)
    Ok(_) -> Error(Missing("no such workspace"))
    Error(e) -> Error(problem.storage_problem(e))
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
  case ws_id {
    "ws_" <> rest ->
      case rest != "" && is_alnum(rest) {
        True -> Ok(Nil)
        False -> Error(Missing("no such workspace"))
      }
    _ -> Error(Missing("no such workspace"))
  }
}

@external(erlang, "kozo_control_ffi", "is_alnum")
fn is_alnum(s: String) -> Bool

/// The storage of a workspace the caller holds at least `min` in
/// (`workspaces/<id>/` of the instance storage): the entry point for
/// document operations.
pub fn storage(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
) -> Result(Storage, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.map(require(ctx.store, user, ws_id, min))
  context.workspace_storage(ctx.services.storage, ws_id)
}
