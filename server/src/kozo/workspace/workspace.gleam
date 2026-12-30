//// Multi-tenant workspaces: `.kozo/workspaces/<id>.json`
//// holds the name, members with roles, and pending invites; the files live
//// in `workspaces/<id>/` of the instance storage.  Each user's record
//// indexes their workspaces, so listing reads only the caller's own.
////
//// Index updates are ordered so a crash leaves only stale index entries,
//// which readers skip. Hints are added before joining. Removing a hint
//// after a membership change could race with a new invitation being accepted.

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
import kozo/storage/port
import kozo/store/control.{type Control, Put, Remove}
import kozo/store/id
import kozo/store/model.{
  type Invite, type Membership, type Role, type User, type Workspace, Invite,
  Membership, Workspace,
}
import kozo/store/workspace_record
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/model as sync
import kozo/sync/state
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

/// Create a synchronized workspace once for this account and operation.
pub fn create_sync(
  ctx: AuthContext,
  name: String,
  creation_id: String,
) -> Result(Workspace, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use name <- result.try(check_name(name))
  use _ <- result.try(case creation_id {
    "" -> Error(Invalid("a synchronized workspace needs a creation_id"))
    _ -> Ok(Nil)
  })
  let c = ctx.store
  let root = control.storage(c)
  use _ <- result.try(case root.publication {
    port.PublicationUnsupported ->
      Error(problem.Unavailable(
        "this storage cannot publish synchronized workspaces",
      ))
    _ -> Ok(Nil)
  })
  let path = model.operation_path(user.id, "workspace_create", creation_id)
  use reserved <- result.try(
    control.update(
      c,
      path,
      model.workspace_decoder(),
      model.workspace_to_json,
      problem.storage_problem,
      fn(found) {
        case found {
          Some(ws) if ws.created_by == user.id && ws.name == name ->
            Ok(#(control.Keep, ws))
          Some(_) ->
            Error(Conflict(
              "creation_id was already used for different parameters",
            ))
          None -> {
            let ws = new_workspace(user, name)
            Ok(#(Put(ws), ws))
          }
        }
      },
    ),
  )
  use _ <- result.try(index_add(c, user.id, reserved.id))
  use _ <- result.try(context.revalidate(ctx))
  use view <- result.try(engine.initialize(root, reserved))
  case state.terminated(view) {
    True -> Error(Missing("no such workspace"))
    False -> {
      let ws = state.workspace(view)
      use _ <- result.map(access.check(ws, user.id, model.Member))
      ws
    }
  }
}

fn new_workspace(user: User, name: String) -> Workspace {
  let now = id.now_ms()
  Workspace(
    id: id.new("ws"),
    name:,
    created_by: user.id,
    created_at: now,
    members: [Membership(user.id, model.Owner, now)],
    invites: [],
  )
}

fn create_for(
  c: Control,
  services: Services,
  user: User,
  name: String,
) -> Result(Workspace, Problem) {
  use name <- result.try(check_name(name))
  let ws = new_workspace(user, name)
  let ws_id = ws.id
  use _ <- result.try(index_add(c, user.id, ws_id))
  use _ <- result.try(
    { context.workspace_storage(services.storage, ws_id) }.mkdir_p("")
    |> result.map_error(problem.storage_problem),
  )
  use _ <- result.map(workspace_record.create_files(c, ws))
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

/// Clean ordinary discovery after the ACL commits. A rejoin can have
/// pre-indexed the user while the removal was still in progress.
fn index_remove(c: Control, user_id: String, ws_id: String) -> Nil {
  let updated =
    users.update(c, user_id, fn(user) {
      let departed = case access.read_plain(c, ws_id) {
        Ok(ws) -> !result.is_ok(access.membership(ws, user_id))
        Error(Missing(_)) -> True
        Error(_) -> False
      }
      case departed {
        True ->
          Ok(
            model.User(
              ..user,
              workspace_ids: list.filter(user.workspace_ids, fn(w) {
                w != ws_id
              }),
            ),
          )
        False -> Ok(user)
      }
    })
  case
    result.map(updated, fn(user) { list.contains(user.workspace_ids, ws_id) })
  {
    Ok(False) -> {
      let _ = {
        use #(ws, _) <- result.try(access.read_with_mode(c, ws_id))
        case access.membership(ws, user_id) {
          Ok(_) -> index_add(c, user_id, ws_id)
          Error(_) -> Ok(Nil)
        }
      }
      Nil
    }
    _ -> Nil
  }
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
  list_mine_with_mode(ctx)
  |> result.map(list.map(_, fn(found) { #(found.0, found.1) }))
}

pub fn list_mine_with_mode(
  ctx: AuthContext,
) -> Result(List(#(Workspace, Role, String)), Problem) {
  use user <- result.try(context.require_user(ctx))
  use user <- result.try(users.current(ctx.store, user.id))
  list.try_fold(user.workspace_ids, [], fn(found, ws_id) {
    case access.read_with_mode(ctx.store, ws_id) {
      Ok(#(ws, mode)) ->
        case access.membership(ws, user.id) {
          Ok(m) -> Ok([#(ws, m.role, mode), ..found])
          Error(_) -> Ok(found)
        }
      Error(Missing(_)) -> Ok(found)
      Error(error) -> Error(error)
    }
  })
  |> result.map(list.reverse)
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
  get_with_mode(ctx, ws_id) |> result.map(fn(found) { #(found.0, found.1) })
}

pub fn get_with_mode(
  ctx: AuthContext,
  ws_id: String,
) -> Result(#(Workspace, Role, String), Problem) {
  use user <- result.try(context.require_user(ctx))
  use #(ws, mode) <- result.try(access.read_with_mode(ctx.store, ws_id))
  use m <- result.map(access.check(ws, user.id, model.Member))
  #(ws, m.role, mode)
}

pub type WriteGuard {
  WriteGuard(operation_id: String, revision: Int, cursor: sync.Cursor)
}

type MutationRequest {
  Guarded(guard: option.Option(WriteGuard), action: String, args: List(Json))
  InviteAcceptance(hash: String)
}

type Mutation(a) {
  Applied(a, String)
  Published(sync.Cursor)
}

/// Decide a workspace change against its authoritative current membership.
fn change(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
  request: MutationRequest,
  f: fn(Workspace, Membership) ->
    Result(#(control.Change(Workspace), a), Problem),
  replay: fn(Workspace, Membership) -> Result(a, Problem),
) -> Result(a, Problem) {
  use user <- result.try(context.require_user(ctx))
  use outcome <- result.try(
    mutate(ctx, ws_id, request, fn(ws, revision) {
      use me <- result.try(access.check(ws, user.id, min))
      use _ <- result.try(check_revision(request, revision))
      f(ws, me)
    }),
  )
  case outcome {
    Applied(result, _) -> Ok(result)
    Published(at) -> {
      use actor <- result.try(context.sync_actor(ctx))
      use current <- result.try(state.current(
        control.storage(ctx.store),
        ws_id,
        actor,
        model.Member,
      ))
      use view <- result.try(state.checked_view(current, at))
      let ws = state.workspace(view)
      use me <- result.try(access.check(ws, user.id, min))
      replay(ws, me)
    }
  }
}

fn check_revision(
  request: MutationRequest,
  revision: option.Option(Int),
) -> Result(Nil, Problem) {
  case request, revision {
    Guarded(guard: Some(guard), ..), Some(revision)
      if guard.revision != revision
    -> Error(Conflict("workspace changed since confirmation"))
    _, _ -> Ok(Nil)
  }
}

fn query_for(
  request: MutationRequest,
  view: state.View,
) -> Result(sync.Query, Problem) {
  case request {
    Guarded(guard: Some(guard), action:, args:) if guard.operation_id != "" -> {
      let digest =
        json.array(
          [
            json.string(action),
            json.int(guard.revision),
            json.string(guard.cursor.epoch),
            json.int(guard.cursor.seq),
            json.string(guard.cursor.commit_id),
            ..args
          ],
          fn(x) { x },
        )
        |> json.to_string
        |> id.sha256_hex
      Ok(sync.Query(
        sync.Idempotent(guard.operation_id),
        digest,
        guard.cursor,
        0,
      ))
    }
    Guarded(..) ->
      Error(problem.PreconditionRequired(
        "this mutation requires operation_id and if_revision",
      ))
    InviteAcceptance(hash) -> {
      // The invitation itself is the caller's precondition. Sequence 1 is
      // stable across retries and epoch changes while its result is retained.
      use first <- result.map(state.at_sequence(view, 1))
      sync.Query(
        sync.Idempotent("invite.accept:" <> hash),
        hash,
        state.cursor(first),
        0,
      )
    }
  }
}

fn mutate(
  ctx: AuthContext,
  ws_id: String,
  request: MutationRequest,
  f: fn(Workspace, option.Option(Int)) ->
    Result(#(control.Change(Workspace), a), Problem),
) -> Result(Mutation(a), Problem) {
  let root = control.storage(ctx.store)
  use record <- result.try(workspace_record.read(ctx.store, ws_id))
  case record {
    None | Some(workspace_record.Retired) -> Error(Missing("no such workspace"))
    Some(workspace_record.Ordinary(ws)) -> {
      use _ <- result.try(case request_is_sync(request) {
        True -> {
          use user <- result.try(context.require_user(ctx))
          use _ <- result.try(guard_member(request, ws, user.id))
          Error(Conflict("sync_not_enabled"))
        }
        False -> Ok(Nil)
      })
      workspace_record.update_files(ctx.store, ws_id, fn(ws) {
        use _ <- result.try(context.revalidate(ctx))
        use #(decision, value) <- result.map(f(ws, None))
        #(decision, Applied(value, "files"))
      })
    }
    Some(workspace_record.Synced(location)) -> {
      use view <- result.try(state.open_registered(root, ws_id, location))
      use actor <- result.try(context.sync_actor(ctx))
      use _ <- result.try(guard_member(
        request,
        state.workspace(view),
        actor.user_id,
      ))
      use query <- result.try(query_for(request, view))
      use #(receipt, applied) <- result.try(
        engine.alter_workspace(root, ws_id, actor, query, fn(view) {
          let ws = state.workspace(view)
          use #(decision, value) <- result.try(f(ws, Some(state.revision(view))))
          case decision {
            Put(updated) -> Ok(#(updated, value))
            control.Keep -> Ok(#(ws, value))
            Remove ->
              Error(problem.PreconditionRequired(
                "workspace deletion requires if_revision",
              ))
          }
        }),
      )
      use _ <- result.map(accepted(receipt))
      case applied {
        Some(value) -> Applied(value, "sync_v1")
        None -> Published(receipt.cursor)
      }
    }
  }
}

fn request_is_sync(request: MutationRequest) -> Bool {
  case request {
    Guarded(guard: Some(_), ..) -> True
    _ -> False
  }
}

fn guard_member(
  request: MutationRequest,
  workspace: Workspace,
  user_id: String,
) -> Result(Nil, Problem) {
  case request {
    Guarded(..) ->
      access.check(workspace, user_id, model.Member) |> result.replace(Nil)
    InviteAcceptance(_) -> Ok(Nil)
  }
}

fn accepted(receipt: sync.Receipt) -> Result(Nil, Problem) {
  case receipt.decision {
    sync.Accepted(_) -> Ok(Nil)
    sync.Rejected(code) -> Error(Conflict(code))
    sync.Cancelled -> Error(Conflict("workspace operation was cancelled"))
  }
}

pub fn rename(
  ctx: AuthContext,
  ws_id: String,
  name: String,
) -> Result(#(Workspace, Role), Problem) {
  rename_guarded(ctx, ws_id, name, None)
}

pub fn rename_guarded(
  ctx: AuthContext,
  ws_id: String,
  name: String,
  guard: option.Option(WriteGuard),
) -> Result(#(Workspace, Role), Problem) {
  let request = Guarded(guard, "rename", [json.string(name)])
  use name <- result.try(check_name(name))
  change(
    ctx,
    ws_id,
    model.Admin,
    request,
    fn(ws, me) {
      let ws = Workspace(..ws, name:)
      Ok(#(Put(ws), #(ws, me.role)))
    },
    fn(ws, me) { Ok(#(ws, me.role)) },
  )
}

/// Owners only. The access record is retired and the files under
/// `workspaces/<id>/` stay for the operator to recover or remove.
pub fn delete(ctx: AuthContext, ws_id: String) -> Result(Nil, Problem) {
  use previous_members <- result.map(
    change(
      ctx,
      ws_id,
      model.Owner,
      Guarded(None, "delete", []),
      fn(ws, _) { Ok(#(Remove, ws.members)) },
      fn(_, _) { Ok([]) },
    ),
  )
  list.each(previous_members, fn(member) {
    index_remove(ctx.store, member.user_id, ws_id)
  })
  control.audit(
    ctx.store,
    tokens.event("workspace.delete", actor(ctx), [
      #("workspace_id", json.string(ws_id)),
    ]),
  )
}

/// A synchronized workspace terminates through the same sequence as
/// document writes, using the revision shown in the deletion confirmation.
pub fn delete_at(
  ctx: AuthContext,
  ws_id: String,
  guard: WriteGuard,
) -> Result(Nil, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(case guard.operation_id {
    "" ->
      Error(problem.PreconditionRequired(
        "workspace deletion requires operation_id",
      ))
    _ -> Ok(Nil)
  })
  use _ <- result.try(access.valid_id(ws_id))
  let root = control.storage(ctx.store)
  use actor <- result.try(context.sync_actor(ctx))
  let key = guard.operation_id
  let operations = [
    sync.Operation(key, [], sync.RemoveWorkspace(guard.revision)),
  ]
  use receipt <- result.try(engine.push(
    root,
    ws_id,
    actor,
    sync.Batch(
      sync.Idempotent(key),
      digest.digest(operations),
      guard.cursor,
      0,
      operations,
    ),
  ))
  use _ <- result.map(accepted(receipt))
  control.audit(
    ctx.store,
    tokens.event("workspace.delete", user.id, [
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

/// The authorized roster and its version come from the same published workspace.
pub fn members(
  ctx: AuthContext,
  ws_id: String,
) -> Result(#(List(#(Membership, User)), option.Option(Int)), Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use #(ws, revision) <- result.try(access.read_with_revision(ctx.store, ws_id))
  use _ <- result.try(access.check(ws, user.id, model.Member))
  use found <- result.map(
    list.try_map(ws.members, fn(member) {
      use current <- result.try(there(users.get(ctx.store, member.user_id)))
      case current, revision {
        None, Some(_) ->
          Error(problem.Unavailable("workspace member profile is missing"))
        _, _ -> Ok(option.map(current, fn(user) { #(member, user) }))
      }
    }),
  )
  #(option.values(found), revision)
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
  update_role_guarded(ctx, ws_id, target_id, role, None)
}

pub fn update_role_guarded(
  ctx: AuthContext,
  ws_id: String,
  target_id: String,
  role: Role,
  guard: option.Option(WriteGuard),
) -> Result(Membership, Problem) {
  let request =
    Guarded(guard, "update_role", [
      json.string(target_id),
      json.string(model.role_name(role)),
    ])
  use updated <- result.map(
    change(
      ctx,
      ws_id,
      model.Admin,
      request,
      fn(ws, me) {
        use target <- result.try(
          access.membership(ws, target_id)
          |> result.replace_error(Missing("no such member")),
        )
        use _ <- result.try(
          case
            { target.role == model.Owner || role == model.Owner }
            && me.role != model.Owner
          {
            True ->
              Error(Forbidden("only owners grant or change the owner role"))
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
      },
      fn(ws, _) {
        access.membership(ws, target_id)
        |> result.replace_error(Missing("no such member"))
      },
    ),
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
  remove_member_guarded(ctx, ws_id, target_id, None)
}

pub fn remove_member_guarded(
  ctx: AuthContext,
  ws_id: String,
  target_id: String,
  guard: option.Option(WriteGuard),
) -> Result(Nil, Problem) {
  let request = Guarded(guard, "remove_member", [json.string(target_id)])
  use user <- result.try(context.require_user(ctx))
  let min = case target_id == user.id {
    True -> model.Member
    False -> model.Admin
  }
  use _ <- result.map(
    change(
      ctx,
      ws_id,
      min,
      request,
      fn(ws, me) {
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
      },
      fn(_, _) { Ok(Nil) },
    ),
  )
  case guard {
    None -> index_remove(ctx.store, target_id, ws_id)
    Some(_) -> Nil
  }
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
  create_invite_guarded(ctx, ws_id, role, ttl_seconds, None)
}

pub fn create_invite_guarded(
  ctx: AuthContext,
  ws_id: String,
  role: Role,
  ttl_seconds: Int,
  guard: option.Option(WriteGuard),
) -> Result(#(Invite, String), Problem) {
  let request =
    Guarded(guard, "create_invite", [
      json.string(model.role_name(role)),
      json.int(ttl_seconds),
    ])
  use _ <- result.try(
    case ttl_seconds < 60 || ttl_seconds > max_invite_ttl_seconds {
      True -> Error(Invalid("ttl_seconds must be between 60 and 2592000"))
      False -> Ok(Nil)
    },
  )
  let secret = "kozo_inv." <> ws_id <> "." <> id.random_hex(32)
  let now = id.now_ms()
  use #(invite, secret) <- result.map(change(
    ctx,
    ws_id,
    model.Admin,
    request,
    fn(ws, me) {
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
    },
    fn(_, _) {
      Error(Conflict("invite already created; its secret cannot be recovered"))
    },
  ))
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
  accept_invite_with_mode(ctx, secret)
  |> result.map(fn(found) { #(found.0, found.1) })
}

pub fn accept_invite_with_mode(
  ctx: AuthContext,
  secret: String,
) -> Result(#(Workspace, Role, String), Problem) {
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
  // Index first. If the token has already been consumed the caller may
  // still be looking up a receipt, which itself cannot grant membership.
  use _ <- result.try(case access.read_with_mode(ctx.store, ws_id) {
    Ok(#(ws, mode)) ->
      case
        list.any(ws.invites, fn(i) {
          i.hash == hash && i.expires_at > id.now_ms()
        })
        || { mode == "sync_v1" && result.is_ok(access.membership(ws, user.id)) }
      {
        True -> index_add(ctx.store, user.id, ws_id)
        False -> Error(gone)
      }
    Error(Missing(_)) -> Error(gone)
    Error(error) -> Error(error)
  })
  use result <- result.try(
    mutate(ctx, ws_id, InviteAcceptance(hash), fn(ws, _) {
      let now = id.now_ms()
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
    }),
  )
  use #(ws, role, mode, joined) <- result.try(case result {
    Applied(#(ws, role, joined), mode) -> Ok(#(ws, role, mode, joined))
    Published(_) ->
      get_with_mode(ctx, ws_id)
      |> result.map(fn(found) { #(found.0, found.1, found.2, False) })
  })
  case mode {
    "files" -> {
      let _ = index_add(ctx.store, user.id, ws_id)
      Nil
    }
    _ -> Nil
  }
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
  Ok(#(ws, role, mode))
}

pub fn revoke_invite(
  ctx: AuthContext,
  ws_id: String,
  invite_id: String,
) -> Result(Nil, Problem) {
  revoke_invite_guarded(ctx, ws_id, invite_id, None)
}

pub fn revoke_invite_guarded(
  ctx: AuthContext,
  ws_id: String,
  invite_id: String,
  guard: option.Option(WriteGuard),
) -> Result(Nil, Problem) {
  let request = Guarded(guard, "revoke_invite", [json.string(invite_id)])
  use _ <- result.map(
    change(
      ctx,
      ws_id,
      model.Admin,
      request,
      fn(ws, _) {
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
      },
      fn(_, _) { Ok(Nil) },
    ),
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
  to_json_mode(ws, role, "files")
}

pub fn to_json_mode(ws: Workspace, role: Role, sync_mode: String) -> Json {
  json.object([
    #("sync_mode", json.string(sync_mode)),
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
