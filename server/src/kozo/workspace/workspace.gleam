//// Workspace discovery uses the user's index. The published root alone
//// authorizes writes, records receipts and decides current membership.

import gleam/erlang/process
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{type AuthContext, type Services}
import kozo/auth/problem.{type Problem, Conflict, Forbidden, Invalid, Missing}
import kozo/auth/tokens
import kozo/auth/users
import kozo/events/event
import kozo/events/hubs
import kozo/index/index
import kozo/storage/port
import kozo/store/control.{type Control, Put}
import kozo/store/id
import kozo/store/model.{
  type Invite, type Membership, type Role, type User, type Workspace, Invite,
  Membership, Workspace,
}
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/model as sync
import kozo/sync/state
import kozo/workspace/access

// ---------------------------------------------------------------- workspaces

/// The first sign-in reserves the same personal workspace on every retry,
/// including before a web session exists.
pub fn create_personal(
  services: Services,
  user: User,
) -> Result(Workspace, Problem) {
  let name = case string.trim(user.name) {
    "" -> "My workspace"
    name -> string.slice(name, 0, 100)
  }
  let path = model.operation_path(user.id, "personal_workspace", "initial")
  create_at(services.control, user, name, path, False, fn() { Ok(Nil) })
}

/// Create a workspace once for this account and operation.
pub fn create_sync(
  ctx: AuthContext,
  name: String,
  creation_id: String,
) -> Result(Workspace, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use name <- result.try(check_name(name))
  use _ <- result.try(case creation_id {
    "" -> Error(Invalid("a workspace needs a creation_id"))
    _ -> Ok(Nil)
  })
  let path = model.operation_path(user.id, "workspace_create", creation_id)
  create_at(ctx.store, user, name, path, True, fn() { context.revalidate(ctx) })
}

fn create_at(
  c: Control,
  user: User,
  name: String,
  path: String,
  check_original_name: Bool,
  revalidate: fn() -> Result(Nil, Problem),
) -> Result(Workspace, Problem) {
  let root = control.storage(c)
  use _ <- result.try(case root.publication {
    port.PublicationUnsupported ->
      Error(problem.Unavailable("this storage cannot publish workspaces"))
    _ -> Ok(Nil)
  })
  use #(reserved, first) <- result.try(
    control.update(
      c,
      path,
      model.workspace_decoder(),
      model.workspace_to_json,
      problem.storage_problem,
      fn(found) {
        case found {
          Some(ws)
            if ws.created_by == user.id
            && { !check_original_name || ws.name == name }
          -> Ok(#(control.Keep, #(ws, False)))
          Some(_) ->
            Error(Conflict(
              "creation_id was already used for different parameters",
            ))
          None -> {
            let ws = new_workspace(user, name)
            Ok(#(Put(ws), #(ws, True)))
          }
        }
      },
    ),
  )
  use _ <- result.try(index_add(c, user.id, reserved.id))
  use _ <- result.try(revalidate())
  use view <- result.try(engine.initialize(root, reserved))
  use _ <- result.try(state.not_terminated(view))
  let ws = state.workspace(view)
  use _ <- result.map(access.check(ws, user.id, model.Member))
  case first {
    True ->
      control.audit(
        c,
        tokens.event("workspace.create", user.id, [
          #("workspace_id", json.string(ws.id)),
        ]),
      )
    False -> Nil
  }
  ws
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

fn check_name(name: String) -> Result(String, Problem) {
  model.workspace_name(name) |> result.map_error(Invalid)
}

/// The caller's workspaces with their role, in the order they joined.
pub fn list_mine(
  ctx: AuthContext,
) -> Result(List(#(Workspace, Role)), Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use user <- result.try(users.current(ctx.store, user.id))
  list.try_fold(user.workspace_ids, [], fn(found, ws_id) {
    case access.summary(ctx.store, ws_id) {
      Ok(ws) ->
        case access.membership(ws, user.id) {
          Ok(member) -> Ok([#(ws, member.role), ..found])
          Error(_) -> Ok(found)
        }
      Error(Missing(_)) -> Ok(found)
      Error(error) -> Error(error)
    }
  })
  |> result.map(list.reverse)
}

pub fn get(
  ctx: AuthContext,
  ws_id: String,
) -> Result(#(Workspace, Role), Problem) {
  use #(view, role) <- result.map(get_view(ctx, ws_id))
  #(state.workspace(view), role)
}

/// Return the exact view that authorizes the role. Response fields with
/// narrower visibility, such as an owner's migration report, use this view.
pub fn get_view(
  ctx: AuthContext,
  ws_id: String,
) -> Result(#(state.View, Role), Problem) {
  use user <- result.try(context.require_user(ctx))
  use view <- result.try(access.resolve(ctx, ws_id, model.Member))
  use member <- result.map(access.check(
    state.workspace(view),
    user.id,
    model.Member,
  ))
  #(view, member.role)
}

pub type WriteGuard {
  WriteGuard(operation_id: String, revision: Int, cursor: sync.Cursor)
}

type MutationRequest {
  Guarded(guard: WriteGuard, action: String, args: List(Json))
  InviteAcceptance(hash: String)
}

type Mutation(a) {
  Applied(a)
  Published(sync.Cursor)
}

/// Decide a workspace change against its authoritative current membership.
fn change(
  ctx: AuthContext,
  ws_id: String,
  min: Role,
  request: MutationRequest,
  f: fn(Workspace, Membership) -> Result(#(Workspace, a), Problem),
  replay: fn(Workspace, Membership) -> Result(a, Problem),
) -> Result(a, Problem) {
  use user <- result.try(context.require_user(ctx))
  use view <- result.try(access.resolve(ctx, ws_id, min))
  use outcome <- result.try(
    mutate(ctx, view, request, fn(current) {
      let ws = state.workspace(current)
      use me <- result.try(access.check(ws, user.id, min))
      use _ <- result.try(check_revision(request, current))
      f(ws, me)
    }),
  )
  case outcome {
    Applied(result) -> Ok(result)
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
  view: state.View,
) -> Result(Nil, Problem) {
  let revision = case request {
    Guarded(action: "update_role", ..) | Guarded(action: "remove_member", ..) ->
      state.members_rev(view)
    _ -> state.revision(view)
  }
  case request {
    Guarded(guard, ..) if guard.revision != revision ->
      Error(Conflict("workspace changed since confirmation"))
    _ -> Ok(Nil)
  }
}

fn query_for(
  request: MutationRequest,
  view: state.View,
) -> Result(sync.Query, Problem) {
  case request {
    Guarded(guard:, action:, args:) if guard.operation_id != "" -> {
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
  view: state.View,
  request: MutationRequest,
  change: fn(state.View) -> Result(#(Workspace, a), Problem),
) -> Result(Mutation(a), Problem) {
  let root = control.storage(ctx.store)
  let ws_id = state.workspace(view).id
  use actor <- result.try(context.sync_actor(ctx))
  use query <- result.try(query_for(request, view))
  use #(receipt, applied) <- result.try(engine.alter_workspace(
    root,
    ws_id,
    actor,
    query,
    change,
  ))
  use _ <- result.map(accepted(receipt))
  case applied {
    Some(value) -> {
      notify_change(ctx, ws_id)
      Applied(value)
    }
    None -> Published(receipt.cursor)
  }
}

fn accepted(receipt: sync.Receipt) -> Result(Nil, Problem) {
  case receipt.decision {
    sync.Accepted(_) -> Ok(Nil)
    sync.Rejected(code) -> Error(Conflict(code))
    sync.Cancelled -> Error(Conflict("workspace operation was cancelled"))
  }
}

pub fn rename_guarded(
  ctx: AuthContext,
  ws_id: String,
  name: String,
  guard: WriteGuard,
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
      Ok(#(ws, #(ws, me.role)))
    },
    fn(ws, me) { Ok(#(ws, me.role)) },
  )
}

/// Terminate the workspace through the same publication as document writes.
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
  use _ <- result.try(context.revalidate(ctx))
  use _ <- result.try(
    access.open(ctx.store, ws_id, fn(ws) {
      access.check(ws, user.id, model.Owner) |> result.replace(Nil)
    }),
  )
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
  after_delete(ctx, ws_id)
}

pub fn notify_change(ctx: AuthContext, ws_id: String) -> Nil {
  hubs.publish(
    ctx.services.events,
    ws_id,
    event.WorkspaceChanged("sync", "", 0),
  )
}

/// Derived state and audit effects shared by workspace.delete and sync.push.
pub fn after_delete(ctx: AuthContext, ws_id: String) -> Nil {
  control.audit(
    ctx.store,
    tokens.event("workspace.delete", actor(ctx), [
      #("workspace_id", json.string(ws_id)),
    ]),
  )
  notify_change(ctx, ws_id)
  case ctx.services.index {
    Some(idx) -> {
      let _ =
        process.spawn_unlinked(fn() {
          let _ = index.purge(idx, ws_id)
          Nil
        })
      Nil
    }
    None -> Nil
  }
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
) -> Result(#(List(#(Membership, User)), Int), Problem) {
  use view <- result.try(access.resolve(ctx, ws_id, model.Member))
  use found <- result.map(
    list.try_map(state.workspace(view).members, fn(member) {
      use user <- result.map(
        users.get(ctx.store, member.user_id)
        |> result.map_error(fn(error) {
          case error {
            Missing(_) ->
              problem.Unavailable("workspace member profile is missing")
            _ -> error
          }
        }),
      )
      #(member, user)
    }),
  )
  #(found, state.members_rev(view))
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
pub fn update_role_guarded(
  ctx: AuthContext,
  ws_id: String,
  target_id: String,
  role: Role,
  guard: WriteGuard,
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
        #(replace_member(ws, updated), updated)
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
pub fn remove_member_guarded(
  ctx: AuthContext,
  ws_id: String,
  target_id: String,
  guard: WriteGuard,
) -> Result(Nil, Problem) {
  let request = Guarded(guard, "remove_member", [json.string(target_id)])
  use user <- result.try(context.require_user(ctx))
  let min = case target_id == user.id {
    True -> model.Member
    False -> model.Admin
  }
  let result =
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
        #(ws, Nil)
      },
      fn(_, _) { Ok(Nil) },
    )
  // A retry can lose membership before resolve, during an uncertain publish,
  // or during replay. Only a matching self-removal may confirm success.
  use _ <- result.map(case result {
    Error(Missing(_) as missing) if target_id == user.id -> {
      use actor <- result.try(context.sync_actor(ctx))
      use _ <- result.try(actor.revalidate())
      let confirmed = {
        use current <- result.try(state.require_view(
          control.storage(ctx.store),
          ws_id,
        ))
        use query <- result.try(query_for(request, current))
        engine.confirm_leave(current, actor, query)
      }
      result.replace_error(confirmed, missing)
    }
    other -> other
  })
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
pub fn create_invite_guarded(
  ctx: AuthContext,
  ws_id: String,
  role: Role,
  ttl_seconds: Int,
  guard: WriteGuard,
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
      #(Workspace(..ws, invites: [invite, ..live]), #(invite, secret))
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
  use view <- result.map(access.resolve(ctx, ws_id, model.Admin))
  let now = id.now_ms()
  list.filter(state.workspace(view).invites, fn(i) { i.expires_at > now })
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
  use _ <- result.try(context.revalidate(ctx))
  let find_invite = fn(ws: Workspace) {
    let now = id.now_ms()
    list.find(ws.invites, fn(i) { i.hash == hash && i.expires_at > now })
    |> result.replace_error(gone)
  }
  use view <- result.try(
    access.open(ctx.store, ws_id, fn(ws) {
      // A current member may be retrieving the receipt for their own join.
      case access.membership(ws, user.id) {
        Ok(_) -> Ok(Nil)
        Error(_) -> find_invite(ws) |> result.replace(Nil)
      }
    })
    |> result.map_error(fn(error) {
      case error {
        Missing(_) -> gone
        _ -> error
      }
    }),
  )
  use _ <- result.try(state.not_terminated(view))
  // Keep the discovery hint before joining. Stale hints never grant access.
  use _ <- result.try(index_add(ctx.store, user.id, ws_id))
  use outcome <- result.try(
    mutate(ctx, view, InviteAcceptance(hash), fn(current) {
      let ws = state.workspace(current)
      let now = id.now_ms()
      use invite <- result.try(find_invite(ws))
      let invites = list.filter(ws.invites, fn(i) { i.hash != hash })
      case access.membership(ws, user.id) {
        Ok(m) -> {
          let ws = Workspace(..ws, invites:)
          Ok(#(ws, #(ws, m.role, False)))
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
          Ok(#(ws, #(ws, invite.role, True)))
        }
      }
    }),
  )
  use #(ws, role, joined) <- result.try(case outcome {
    Applied(value) -> Ok(value)
    Published(_) ->
      get(ctx, ws_id)
      |> result.map(fn(found) { #(found.0, found.1, False) })
  })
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
  Ok(#(ws, role))
}

pub fn revoke_invite_guarded(
  ctx: AuthContext,
  ws_id: String,
  invite_id: String,
  guard: WriteGuard,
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
              Workspace(
                ..ws,
                invites: list.filter(ws.invites, fn(i) { i.id != invite_id }),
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
  json.object([
    #("sync_mode", json.string("sync_v1")),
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
