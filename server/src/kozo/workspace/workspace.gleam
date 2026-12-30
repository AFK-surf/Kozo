//// Multi-tenant workspaces: `.kozo/workspaces/<id>.json`
//// holds the name, members with roles, and pending invites; the files live
//// in `workspaces/<id>/` of the instance storage.  Each user's record
//// indexes their workspaces, so listing reads only the caller's own.
////
//// Index updates are ordered so a crash leaves only stale index entries,
//// which readers skip: added to the index before joining, removed after
//// leaving.

import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{type AuthContext, type Services}
import kozo/auth/problem.{type Problem, Conflict, Forbidden, Invalid, Missing}
import kozo/auth/tokens
import kozo/auth/users
import kozo/store/control.{type Control, Put, Remove}
import kozo/store/id
import kozo/store/model.{
  type Invite, type Membership, type Role, type User, type Workspace, Invite,
  Membership, Workspace,
}
import kozo/workspace/access

// ---------------------------------------------------------------- workspaces

/// The workspace made on a user's first sign-in.
pub fn create_personal(
  services: Services,
  user: User,
) -> Result(Workspace, Problem) {
  let name = case user.name {
    "" -> "My workspace"
    n -> n
  }
  create_for(services.control, services, user, name)
}

pub fn create(ctx: AuthContext, name: String) -> Result(Workspace, Problem) {
  use user <- result.try(context.require_user(ctx))
  create_for(ctx.store, ctx.services, user, name)
}

fn create_for(
  c: Control,
  services: Services,
  user: User,
  name: String,
) -> Result(Workspace, Problem) {
  use name <- result.try(check_name(name))
  let ws_id = id.new("ws")
  let now = id.now_ms()
  let ws =
    Workspace(
      id: ws_id,
      name:,
      created_by: user.id,
      created_at: now,
      members: [Membership(user.id, model.Owner, now)],
      invites: [],
    )
  use _ <- result.try(index_add(c, user.id, ws_id))
  use _ <- result.try(
    control.write(c, model.workspace_path(ws_id), model.workspace_to_json(ws))
    |> result.map_error(problem.storage_problem),
  )
  use _ <- result.map(
    { context.workspace_storage(services.storage, ws_id) }.mkdir_p("")
    |> result.map_error(problem.storage_problem),
  )
  control.audit(
    c,
    tokens.event("workspace.create", user.id, [
      #("workspace_id", json.string(ws_id)),
    ]),
  )
  ws
}

fn index_add(
  c: Control,
  user_id: String,
  ws_id: String,
) -> Result(Nil, Problem) {
  users.update(c, user_id, fn(u) {
    case list.contains(u.workspace_ids, ws_id) {
      True -> Ok(u)
      False ->
        Ok(
          model.User(..u, workspace_ids: list.append(u.workspace_ids, [ws_id])),
        )
    }
  })
  |> result.replace(Nil)
}

/// Best effort: a stale entry is harmless.
fn index_remove(c: Control, user_id: String, ws_id: String) -> Nil {
  let _ =
    users.update(c, user_id, fn(u) {
      Ok(
        model.User(
          ..u,
          workspace_ids: list.filter(u.workspace_ids, fn(w) { w != ws_id }),
        ),
      )
    })
  Nil
}

fn check_name(name: String) -> Result(String, Problem) {
  let name = string.trim(name)
  case string.length(name) {
    0 -> Error(Invalid("a workspace needs a name"))
    n if n > 100 -> Error(Invalid("a workspace name has at most 100 characters"))
    _ -> Ok(name)
  }
}

/// The caller's workspaces with their role, in the order they joined.
pub fn list_mine(
  ctx: AuthContext,
) -> Result(List(#(Workspace, Role)), Problem) {
  use user <- result.try(context.require_user(ctx))
  use user <- result.try(users.current(ctx.store, user.id))
  use found <- result.map(
    list.try_map(user.workspace_ids, fn(ws_id) {
      access.read(ctx.store, ws_id) |> there
    }),
  )
  list.filter_map(option.values(found), fn(ws) {
    use m <- result.map(access.membership(ws, user.id))
    #(ws, m.role)
  })
}

/// `None` for what is not there; a storage that cannot say so stays an error.
fn there(found: Result(a, Problem)) -> Result(Option(a), Problem) {
  case found {
    Ok(it) -> Ok(Some(it))
    Error(Missing(_)) -> Ok(None)
    Error(e) -> Error(e)
  }
}

pub fn get(
  ctx: AuthContext,
  ws_id: String,
) -> Result(#(Workspace, Role), Problem) {
  use user <- result.try(context.require_user(ctx))
  use #(ws, m) <- result.map(access.require(
    ctx.store,
    user,
    ws_id,
    model.Member,
  ))
  #(ws, m.role)
}

/// Change a workspace under its lock, after checking the caller's role in
/// the current version.  `change` gets the workspace and the caller's
/// membership.
fn change(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
  f: fn(Workspace, Membership) ->
    Result(#(control.Change(Workspace), a), Problem),
) -> Result(a, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(access.valid_id(ws_id))
  control.update(
    ctx.store,
    model.workspace_path(ws_id),
    model.workspace_decoder(),
    model.workspace_to_json,
    problem.storage_problem,
    fn(found) {
      case found {
        None -> Error(Missing("no such workspace"))
        Some(ws) -> {
          use me <- result.try(access.check(ws, user.id, min))
          f(ws, me)
        }
      }
    },
  )
}

pub fn rename(
  ctx: AuthContext,
  ws_id: String,
  name: String,
) -> Result(#(Workspace, Role), Problem) {
  use name <- result.try(check_name(name))
  change(ctx, ws_id, model.Admin, fn(ws, me) {
    let ws = Workspace(..ws, name:)
    Ok(#(Put(ws), #(ws, me.role)))
  })
}

/// Owners only.  The record goes; the files under `workspaces/<id>/` stay
/// in the storage for the operator to recover or remove.
pub fn delete(ctx: AuthContext, ws_id: String) -> Result(Nil, Problem) {
  use ws <- result.map(
    change(ctx, ws_id, model.Owner, fn(ws, _) { Ok(#(Remove, ws)) }),
  )
  list.each(ws.members, fn(m) { index_remove(ctx.store, m.user_id, ws_id) })
  control.audit(
    ctx.store,
    tokens.event("workspace.delete", actor(ctx), [
      #("workspace_id", json.string(ws_id)),
    ]),
  )
}

fn actor(ctx: AuthContext) -> String {
  case ctx.user {
    Some(u) -> u.id
    None -> ""
  }
}

// ---------------------------------------------------------------- members

pub fn members(
  ctx: AuthContext,
  ws_id: String,
) -> Result(List(#(Membership, User)), Problem) {
  use #(ws, _) <- result.try(get_with_membership(ctx, ws_id, model.Member))
  list.try_map(ws.members, fn(m) {
    use user <- result.map(users.get(ctx.store, m.user_id) |> there)
    option.map(user, fn(u) { #(m, u) })
  })
  |> result.map(option.values)
}

fn get_with_membership(ctx: AuthContext, ws_id: String, min: Role) {
  use user <- result.try(context.require_user(ctx))
  access.require(ctx.store, user, ws_id, min)
}

fn owners(ws: Workspace) -> Int {
  list.count(ws.members, fn(m) { m.role == model.Owner })
}

fn replace_member(ws: Workspace, m: Membership) -> Workspace {
  Workspace(
    ..ws,
    members: list.map(ws.members, fn(x) {
      case x.user_id == m.user_id {
        True -> m
        False -> x
      }
    }),
  )
}

/// Admins manage members and admins; only owners grant, change or take
/// away `owner`; the last owner always stays.
pub fn update_role(
  ctx: AuthContext,
  ws_id: String,
  target_id: String,
  role: Role,
) -> Result(Membership, Problem) {
  use updated <- result.map(
    change(ctx, ws_id, model.Admin, fn(ws, me) {
      use target <- result.try(
        access.membership(ws, target_id)
        |> result.replace_error(Missing("no such member")),
      )
      use _ <- result.try(
        case
          { target.role == model.Owner || role == model.Owner }
          && me.role != model.Owner
        {
          True -> Error(Forbidden("only owners grant or change the owner role"))
          False -> Ok(Nil)
        },
      )
      use _ <- result.map(
        case
          target.role == model.Owner && role != model.Owner && owners(ws) <= 1
        {
          True -> Error(Conflict("a workspace keeps at least one owner"))
          False -> Ok(Nil)
        },
      )
      let updated = Membership(..target, role:)
      #(Put(replace_member(ws, updated)), updated)
    }),
  )
  control.audit(
    ctx.store,
    tokens.event("member.update_role", actor(ctx), [
      #("workspace_id", json.string(ws_id)),
      #("user_id", json.string(target_id)),
      #("role", json.string(model.role_name(role))),
    ]),
  )
  updated
}

/// Anyone may leave; admins remove members and admins; owners remove
/// owners; the last owner always stays.
pub fn remove_member(
  ctx: AuthContext,
  ws_id: String,
  target_id: String,
) -> Result(Nil, Problem) {
  use user <- result.try(context.require_user(ctx))
  let min = case target_id == user.id {
    True -> model.Member
    False -> model.Admin
  }
  use _ <- result.map(
    change(ctx, ws_id, min, fn(ws, me) {
      use target <- result.try(
        access.membership(ws, target_id)
        |> result.replace_error(Missing("no such member")),
      )
      use _ <- result.try(
        case target.role == model.Owner && me.role != model.Owner {
          True -> Error(Forbidden("only owners remove owners"))
          False -> Ok(Nil)
        },
      )
      use _ <- result.map(case target.role == model.Owner && owners(ws) <= 1 {
        True -> Error(Conflict("a workspace keeps at least one owner"))
        False -> Ok(Nil)
      })
      let ws =
        Workspace(
          ..ws,
          members: list.filter(ws.members, fn(m) { m.user_id != target_id }),
        )
      #(Put(ws), Nil)
    }),
  )
  index_remove(ctx.store, target_id, ws_id)
  control.audit(
    ctx.store,
    tokens.event("member.remove", user.id, [
      #("workspace_id", json.string(ws_id)),
      #("user_id", json.string(target_id)),
    ]),
  )
}

// ---------------------------------------------------------------- invites

pub const max_invite_ttl_seconds = 2_592_000

/// A single-use invite.  The secret names its workspace
/// (`kozo_inv.<workspace id>.<random>`) and is shown only here.
pub fn create_invite(
  ctx: AuthContext,
  ws_id: String,
  role: Role,
  ttl_seconds: Int,
) -> Result(#(Invite, String), Problem) {
  use _ <- result.try(
    case ttl_seconds < 60 || ttl_seconds > max_invite_ttl_seconds {
      True -> Error(Invalid("ttl_seconds must be between 60 and 2592000"))
      False -> Ok(Nil)
    },
  )
  let secret = "kozo_inv." <> ws_id <> "." <> id.random_hex(32)
  let now = id.now_ms()
  use #(invite, secret) <- result.map(
    change(ctx, ws_id, model.Admin, fn(ws, me) {
      use _ <- result.map(case role == model.Owner && me.role != model.Owner {
        True -> Error(Forbidden("only owners invite owners"))
        False -> Ok(Nil)
      })
      let invite =
        Invite(
          id: id.new("inv"),
          hash: id.sha256_hex(secret),
          role:,
          created_by: me.user_id,
          created_at: now,
          expires_at: now + ttl_seconds * 1000,
        )
      // Expired invites are dropped whenever the list changes.
      let live = list.filter(ws.invites, fn(i) { i.expires_at > now })
      #(Put(Workspace(..ws, invites: [invite, ..live])), #(invite, secret))
    }),
  )
  control.audit(
    ctx.store,
    tokens.event("invite.create", actor(ctx), [
      #("workspace_id", json.string(ws_id)),
      #("invite_id", json.string(invite.id)),
      #("role", json.string(model.role_name(role))),
    ]),
  )
  #(invite, secret)
}

pub fn invites(
  ctx: AuthContext,
  ws_id: String,
) -> Result(List(Invite), Problem) {
  use #(ws, _) <- result.map(get_with_membership(ctx, ws_id, model.Admin))
  let now = id.now_ms()
  list.filter(ws.invites, fn(i) { i.expires_at > now })
  |> list.sort(fn(a, b) { int.compare(a.created_at, b.created_at) })
}

/// Join with an invite secret.  A current member keeps their role.
pub fn accept_invite(
  ctx: AuthContext,
  secret: String,
) -> Result(#(Workspace, Role), Problem) {
  use user <- result.try(context.require_user(ctx))
  let gone = Missing("no such invite, or it expired")
  use ws_id <- result.try(case string.split(secret, ".") {
    ["kozo_inv", ws_id, _] ->
      access.valid_id(ws_id)
      |> result.replace(ws_id)
      |> result.replace_error(gone)
    _ -> Error(gone)
  })
  let hash = id.sha256_hex(secret)
  let now = id.now_ms()
  // Index first (see the module notes).
  use _ <- result.try(case access.read(ctx.store, ws_id) {
    Ok(ws) ->
      case
        list.any(ws.invites, fn(i) { i.hash == hash && i.expires_at > now })
      {
        True -> index_add(ctx.store, user.id, ws_id)
        False -> Error(gone)
      }
    Error(Missing(_)) -> Error(gone)
    Error(e) -> Error(e)
  })
  use #(ws, role, joined) <- result.map(
    control.update(
      ctx.store,
      model.workspace_path(ws_id),
      model.workspace_decoder(),
      model.workspace_to_json,
      problem.storage_problem,
      fn(found) {
        use ws <- result.try(option.to_result(found, gone))
        use invite <- result.try(
          list.find(ws.invites, fn(i) { i.hash == hash && i.expires_at > now })
          |> result.replace_error(gone),
        )
        let invites = list.filter(ws.invites, fn(i) { i.hash != hash })
        case access.membership(ws, user.id) {
          Ok(m) -> {
            let ws = Workspace(..ws, invites:)
            Ok(#(Put(ws), #(ws, m.role, False)))
          }
          Error(_) -> {
            let ws =
              Workspace(
                ..ws,
                invites:,
                members: list.append(ws.members, [
                  Membership(user.id, invite.role, now),
                ]),
              )
            Ok(#(Put(ws), #(ws, invite.role, True)))
          }
        }
      },
    ),
  )
  case joined {
    True ->
      control.audit(
        ctx.store,
        tokens.event("member.join", user.id, [
          #("workspace_id", json.string(ws_id)),
          #("role", json.string(model.role_name(role))),
        ]),
      )
    False -> Nil
  }
  #(ws, role)
}

pub fn revoke_invite(
  ctx: AuthContext,
  ws_id: String,
  invite_id: String,
) -> Result(Nil, Problem) {
  use _ <- result.map(
    change(ctx, ws_id, model.Admin, fn(ws, _) {
      case list.any(ws.invites, fn(i) { i.id == invite_id }) {
        False -> Error(Missing("no such invite"))
        True ->
          Ok(#(
            Put(
              Workspace(
                ..ws,
                invites: list.filter(ws.invites, fn(i) { i.id != invite_id }),
              ),
            ),
            Nil,
          ))
      }
    }),
  )
  control.audit(
    ctx.store,
    tokens.event("invite.revoke", actor(ctx), [
      #("workspace_id", json.string(ws_id)),
      #("invite_id", json.string(invite_id)),
    ]),
  )
}

// ---------------------------------------------------------------- JSON

pub fn to_json(ws: Workspace, role: Role) -> Json {
  json.object([
    #("id", json.string(ws.id)),
    #("name", json.string(ws.name)),
    #("role", json.string(model.role_name(role))),
    #("created_at", json.int(ws.created_at)),
  ])
}

pub fn member_json(m: Membership, u: User) -> Json {
  json.object([
    #("user_id", json.string(u.id)),
    #("name", json.string(u.name)),
    #("email", json.string(u.email)),
    #("avatar_url", json.string(u.avatar_url)),
    #("role", json.string(model.role_name(m.role))),
    #("joined_at", json.int(m.joined_at)),
  ])
}

pub fn invite_json(ws_id: String, i: Invite) -> Json {
  json.object([
    #("id", json.string(i.id)),
    #("workspace_id", json.string(ws_id)),
    #("role", json.string(model.role_name(i.role))),
    #("created_by", json.string(i.created_by)),
    #("created_at", json.int(i.created_at)),
    #("expires_at", json.int(i.expires_at)),
  ])
}
