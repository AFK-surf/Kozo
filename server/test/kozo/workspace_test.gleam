//// Multi-tenant workspaces: cross-tenant isolation, roles, invites, the
//// last-owner rule, deletion, the user's workspace index, and the
//// `workspaces/<id>/` sandbox of each workspace's storage.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{Get, Patch, Post}
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/login
import kozo/auth/problem.{Conflict, Forbidden, Invalid, Missing, Unavailable}
import kozo/auth/provider
import kozo/auth/session
import kozo/auth/tokens
import kozo/doc/published
import kozo/events/event
import kozo/events/hub
import kozo/events/hubs
import kozo/http/router
import kozo/sim as simulate
import kozo/storage/port
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/store/workspace_record
import kozo/support
import kozo/sync/engine
import kozo/sync/model as sync
import kozo/sync/state
import kozo/workspace/access
import kozo/workspace/workspace

fn user_id(ctx: context.AuthContext) -> String {
  let assert Some(u) = ctx.user
  u.id
}

fn first(ctx: context.AuthContext) -> String {
  let assert Ok([#(ws, model.Owner)]) = workspace.list_mine(ctx)
  ws.id
}

fn guard(ctx: context.AuthContext, ws: String, member_write: Bool) {
  let assert Ok(view) = access.resolve(ctx, ws, model.Member)
  let rev = case member_write {
    True -> state.members_rev(view)
    False -> state.revision(view)
  }
  workspace.WriteGuard(id.new("test_op"), rev, state.cursor(view))
}

pub fn cross_tenant_isolation_and_roles_test() {
  let services = support.services()
  let lin = support.ctx(services, support.sign_in(services, 1, "lin"))
  let kai = support.ctx(services, support.sign_in(services, 2, "kai"))
  let ws = first(lin)

  let unauthorized = guard(lin, ws, False)

  // Kai cannot see, read, change or use Lin's workspace: all `Missing`.
  let assert Error(Missing(_)) = workspace.get(kai, ws)
  let assert Error(Missing(_)) = workspace.members(kai, ws)
  let assert Error(Missing(_)) =
    workspace.rename_guarded(kai, ws, "mine", unauthorized)
  let assert Error(Missing(_)) = workspace.delete_at(kai, ws, unauthorized)
  let assert Error(Missing(_)) =
    workspace.create_invite_guarded(kai, ws, model.Member, 600, unauthorized)
  let assert Error(Missing(_)) = access.resolve(kai, ws, model.Member)
  let assert Error(Missing(_)) = workspace.get(lin, first(kai))
  // Ids that are not workspace ids never reach the storage.
  let assert Error(Missing(_)) = workspace.get(lin, "../users/1")
  let assert Error(Missing(_)) = workspace.get(lin, "ws_a/../b")

  let assert Ok(view) = access.resolve(lin, ws, model.Member)
  let assert Ok(actor) = context.sync_actor(lin)
  let command =
    sync.Operation(
      "test-doc",
      [],
      sync.CreateDocument(
        "doc_hello",
        sync.Target("", 0),
        "hello.md",
        sync.Inline(<<"hi">>),
        sync.Audience(state.members_rev(view), 0),
      ),
    )
  let commands = [command]
  let assert Ok(sync.Receipt(decision: sync.Accepted(_), ..)) =
    engine.push(
      services.storage,
      ws,
      actor,
      sync.Batch(
        sync.Idempotent("test-doc"),
        engine.digest(commands),
        state.cursor(view),
        0,
        commands,
      ),
    )
  let assert Error(port.InvalidPath(_)) =
    view.space.read_all("../../.kozo/signing_key.json")
  assert view.space.read_all("hello.md") == Error(port.NotFound)

  // An invite is single-use across accounts. The original recipient can
  // replay their receipt while they are a current member.
  let assert Ok(#(_, secret)) =
    workspace.create_invite_guarded(
      lin,
      ws,
      model.Member,
      600,
      guard(lin, ws, False),
    )
  let assert Ok(#(_, model.Member)) = workspace.accept_invite(kai, secret)
  let assert Ok(#(_, model.Member)) = workspace.accept_invite(kai, secret)
  let mia = support.ctx(services, support.sign_in(services, 3, "mia"))
  let assert Error(Missing(_)) = workspace.accept_invite(mia, secret)
  let assert Error(Missing(_)) = workspace.accept_invite(kai, "kozo_inv.x.y")
  let assert Ok(#(_, model.Member)) = workspace.get(kai, ws)
  let assert Ok(read_view) = access.resolve(kai, ws, model.Member)
  let files = published.files(read_view, view.space)
  assert files.read_all("hello.md") == Ok(<<"hi">>)
  // Kai's index lists it.
  let assert Ok(mine) = workspace.list_mine(kai)
  assert list.map(mine, fn(p) { { p.0 }.id }) == [first_of(mine), ws]

  // Members cannot manage; admins cannot touch owners.
  let assert Error(Forbidden(_)) =
    workspace.rename_guarded(kai, ws, "x", guard(kai, ws, False))
  let assert Error(Forbidden(_)) =
    workspace.create_invite_guarded(
      kai,
      ws,
      model.Member,
      600,
      guard(kai, ws, False),
    )
  let assert Error(Forbidden(_)) = workspace.invites(kai, ws)
  let assert Error(Forbidden(_)) =
    workspace.update_role_guarded(
      kai,
      ws,
      user_id(kai),
      model.Admin,
      guard(kai, ws, True),
    )
  let assert Ok(_) =
    workspace.update_role_guarded(
      lin,
      ws,
      user_id(kai),
      model.Admin,
      guard(lin, ws, True),
    )
  let assert Ok(_) =
    workspace.rename_guarded(kai, ws, "Team", guard(kai, ws, False))
  let assert Error(Forbidden(_)) =
    workspace.update_role_guarded(
      kai,
      ws,
      user_id(kai),
      model.Owner,
      guard(kai, ws, True),
    )
  let assert Error(Forbidden(_)) =
    workspace.update_role_guarded(
      kai,
      ws,
      user_id(lin),
      model.Member,
      guard(kai, ws, True),
    )
  let assert Error(Forbidden(_)) =
    workspace.remove_member_guarded(kai, ws, user_id(lin), guard(kai, ws, True))
  let assert Error(Forbidden(_)) =
    workspace.create_invite_guarded(
      kai,
      ws,
      model.Owner,
      600,
      guard(kai, ws, False),
    )
  let assert Error(Forbidden(_)) =
    workspace.delete_at(kai, ws, guard(kai, ws, False))
  let assert Error(Invalid(_)) =
    workspace.create_invite_guarded(
      lin,
      ws,
      model.Member,
      1,
      guard(lin, ws, False),
    )

  // The last owner stays.
  let assert Error(Conflict(_)) =
    workspace.update_role_guarded(
      lin,
      ws,
      user_id(lin),
      model.Admin,
      guard(lin, ws, True),
    )
  let assert Error(Conflict(_)) =
    workspace.remove_member_guarded(lin, ws, user_id(lin), guard(lin, ws, True))
  // With a second owner, the first may step down.
  let assert Ok(_) =
    workspace.update_role_guarded(
      lin,
      ws,
      user_id(kai),
      model.Owner,
      guard(lin, ws, True),
    )
  let assert Ok(_) =
    workspace.update_role_guarded(
      lin,
      ws,
      user_id(lin),
      model.Member,
      guard(lin, ws, True),
    )
  let assert Error(Conflict(_)) =
    workspace.remove_member_guarded(kai, ws, user_id(kai), guard(kai, ws, True))

  // Revoked invites do not work. A member who leaves disappears from discovery.
  let assert Ok(#(inv, secret2)) =
    workspace.create_invite_guarded(
      kai,
      ws,
      model.Admin,
      600,
      guard(kai, ws, False),
    )
  let assert Ok([_]) = workspace.invites(kai, ws)
  let assert Ok(Nil) =
    workspace.revoke_invite_guarded(kai, ws, inv.id, guard(kai, ws, False))
  let assert Error(Missing(_)) = workspace.accept_invite(mia, secret2)
  let assert Ok(Nil) =
    workspace.remove_member_guarded(lin, ws, user_id(lin), guard(lin, ws, True))
  let assert Error(Missing(_)) = workspace.get(lin, ws)
  assert workspace.list_mine(lin) == Ok([])

  // Deletion is durable in the published root. It stays hidden from its
  // former owner, and the immutable historical bytes remain available.
  let assert Ok(before_delete) = access.resolve(kai, ws, model.Owner)
  let assert Ok(Nil) = workspace.delete_at(kai, ws, guard(kai, ws, False))
  let assert Error(Missing(_)) = workspace.get(kai, ws)
  let assert Ok(Some(workspace_record.Synced(_))) =
    workspace_record.read(services.control, ws)
  let assert Ok(Some(terminated)) = state.probe(services.storage, ws)
  assert state.terminated(terminated)
  let archived = published.files(before_delete, view.space)
  assert archived.read_all("hello.md") == Ok(<<"hi">>)
  let assert Ok([#(remaining, model.Owner)]) = workspace.list_mine(kai)
  assert remaining.id != ws
}

fn first_of(l: List(#(model.Workspace, model.Role))) -> String {
  let assert [#(w, _), ..] = l
  w.id
}

pub fn rejoin_keeps_the_workspace_discoverable_after_published_removal_test() {
  let services = support.services()
  let owner = support.ctx(services, support.sign_in(services, 1, "owner"))
  let member = support.ctx(services, support.sign_in(services, 2, "member"))
  let ws = first(owner)
  let member_id = user_id(member)
  let assert Ok(#(_, first_token)) =
    workspace.create_invite_guarded(
      owner,
      ws,
      model.Member,
      600,
      guard(owner, ws, False),
    )
  let assert Ok(_) = workspace.accept_invite(member, first_token)
  let assert Ok(#(_, new_token)) =
    workspace.create_invite_guarded(
      owner,
      ws,
      model.Member,
      600,
      guard(owner, ws, False),
    )
  let removal = guard(owner, ws, True)
  let published = process.new_subject()
  let completed = process.new_subject()
  let root = services.storage
  let paused =
    port.Storage(..root, publish: fn(path, expected, bytes) {
      use _ <- result.map(root.publish(path, expected, bytes))
      case
        string.starts_with(path, "workspaces/" <> ws <> "/")
        && string.ends_with(path, "/head")
      {
        True -> {
          let resume = process.new_subject()
          process.send(published, resume)
          let assert Ok(Nil) = process.receive(resume, 2000)
          Nil
        }
        False -> Nil
      }
    })
  let paused_owner = context.AuthContext(..owner, store: control.new(paused))
  process.spawn(fn() {
    process.send(
      completed,
      workspace.remove_member_guarded(paused_owner, ws, member_id, removal),
    )
  })
  let assert Ok(resume) = process.receive(published, 2000)
  let assert Error(Missing(_)) = workspace.get(member, ws)
  let assert Ok([#(_, model.Owner)]) = workspace.list_mine(member)
  let assert Error(Missing(_)) = workspace.accept_invite(member, first_token)
  let assert Ok(_) = workspace.accept_invite(member, new_token)
  process.send(resume, Nil)
  let assert Ok(Ok(Nil)) = process.receive(completed, 2000)
  let assert Ok(Nil) =
    workspace.remove_member_guarded(owner, ws, member_id, removal)
  let assert Ok(#(_, model.Member)) = workspace.get(member, ws)
  let assert Ok(mine) = workspace.list_mine(member)
  assert list.any(mine, fn(found) { found.0.id == ws })
}

pub fn workspaces_survive_a_restart_test() {
  let services = support.services()
  let pair = support.sign_in(services, 1, "lin")
  let lin = support.ctx(services, pair)
  let assert Ok(ws) = workspace.create_sync(lin, "Second", "second-workspace")
  let restarted = support.services_on(services.storage, "http://127.0.0.1:9")
  let lin2 = support.ctx(restarted, pair)
  let assert Ok([_, #(again, model.Owner)]) = workspace.list_mine(lin2)
  assert again == ws
}

pub fn interrupted_first_login_reuses_the_same_user_and_personal_space_test() {
  let services = support.services()
  let root = services.storage
  let interrupted =
    port.Storage(..root, publish: fn(path, expected, bytes) {
      case string.starts_with(path, ".kozo/workspaces/") {
        True -> Error(port.IoError("interrupted workspace registration"))
        False -> root.publish(path, expected, bytes)
      }
    })
  let interrupted =
    context.Services(
      ..services,
      storage: interrupted,
      control: control.new(interrupted),
    )
  let profile = provider.ExternalProfile("fixture", "account-1", "Lin", "", "")
  let assert Error(Unavailable("interrupted workspace registration")) =
    login.sign_in(interrupted, profile)
  let assert Ok(path) = model.identity_path(profile.provider, profile.subject)
  let assert Ok(Some(link)) =
    control.read(services.control, path, model.identity_link_decoder())
  assert link.pending
  let assert Ok(#(user, pair)) = login.sign_in(services, profile)
  assert user.id == link.user_id
  let assert [ws_id] = user.workspace_ids
  let assert Ok(Some(workspace_record.Synced(_))) =
    workspace_record.read(services.control, ws_id)
  assert control.names(services.control, ".kozo/workspaces") == Ok([ws_id])
  assert control.names(services.control, ".kozo/users") == Ok([user.id])
  let ctx = support.ctx(services, pair)
  let assert Ok([#(personal, model.Owner)]) = workspace.list_mine(ctx)
  assert personal.id == ws_id
  let assert Ok(#(same, _)) = login.sign_in(services, profile)
  assert same.workspace_ids == [ws_id]
}

pub fn untrusted_requests_cannot_start_a_legacy_workspace_upgrade_test() {
  let services = support.services()
  let owner = support.ctx(services, support.sign_in(services, 1, "owner"))
  let outsider = support.ctx(services, support.sign_in(services, 2, "outsider"))
  let ws_id = "ws_old"
  let old =
    model.Workspace(
      ws_id,
      "Legacy workspace",
      user_id(owner),
      0,
      [model.Membership(user_id(owner), model.Owner, 0)],
      [],
    )
  let root = services.storage
  let assert Ok(Nil) =
    root.write_atomic(model.workspace_path(ws_id), <<
      json.to_string(model.workspace_to_json(old)):utf8,
    >>)
  let assert Error(Missing(_)) = access.resolve(outsider, ws_id, model.Member)
  let assert Error(Missing(_)) =
    workspace.accept_invite(outsider, "kozo_inv.ws_old.unknown")
  assert workspace_record.read(services.control, ws_id)
    == Ok(Some(workspace_record.Ordinary(old)))
  assert workspace_record.pinned(services.control, ws_id) == Ok(option.None)
}

pub fn rest_and_mcp_enforce_rbac_test() {
  let services = support.services()
  let lin = support.sign_in(services, 1, "lin")
  let kai = support.sign_in(services, 2, "kai")
  let ws = first(support.ctx(services, lin))
  let as_user = fn(req, pair: session.Pair) {
    request.set_header(
      req,
      "cookie",
      session.access_cookie <> "=" <> pair.access,
    )
  }
  let get = fn(path, pair) {
    simulate.request(Get, path) |> as_user(pair) |> router.handle(services)
  }
  assert get("/api/v1/workspaces/" <> ws, lin).status == 200
  assert get("/api/v1/workspaces/" <> ws, kai).status == 404
  assert get("/api/v1/workspaces/" <> ws <> "/members", kai).status == 404

  let mcp = fn(pair, tool, args) {
    simulate.request(Post, "/mcp")
    |> as_user(pair)
    |> simulate.json_body(
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("id", json.int(1)),
        #("method", json.string("tools/call")),
        #(
          "params",
          json.object([#("name", json.string(tool)), #("arguments", args)]),
        ),
      ]),
    )
    |> router.handle(services)
    |> simulate.read_body
  }
  let is_error = fn(body) {
    let assert Ok(e) =
      json.parse(body, decode.at(["result", "isError"], decode.bool))
    e
  }
  let ws_arg = json.object([#("workspace_id", json.string(ws))])
  assert !is_error(mcp(lin, "workspace_get", ws_arg))
  let denied = mcp(kai, "workspace_get", ws_arg)
  assert is_error(denied)
  assert string.contains(denied, "not_found")
  assert is_error(mcp(kai, "workspace_delete", ws_arg))
  let created =
    mcp(
      kai,
      "workspace_create",
      json.object([
        #("name", json.string("Two")),
        #("creation_id", json.string("mcp-workspace")),
      ]),
    )
  assert !is_error(created)
  let assert Ok("owner") =
    json.parse(
      created,
      decode.at(
        ["result", "structuredContent", "workspace", "role"],
        decode.string,
      ),
    )
}

pub fn workspace_updates_use_admin_scope_and_notify_listeners_test() {
  let services = support.services()
  let lin = support.ctx(services, support.sign_in(services, 1, "lin"))
  let kai = support.ctx(services, support.sign_in(services, 2, "kai"))
  let ws = first(lin)
  let assert Ok(issued) =
    tokens.create_once(lin, "Fixture", [model.ScopeWrite], None, "write-only")
  let response =
    simulate.request(Patch, "/api/v1/workspaces/" <> ws)
    |> simulate.header("authorization", "Bearer " <> issued.secret)
    |> simulate.json_body(json.object([#("name", json.string("New name"))]))
    |> router.handle(services)
  assert response.status == 403

  let assert Ok(#(_, secret)) =
    workspace.create_invite_guarded(
      lin,
      ws,
      model.Member,
      600,
      guard(lin, ws, False),
    )
  let inbox = process.new_subject()
  let assert Ok(_) =
    hubs.subscribe(
      services.events,
      ws,
      process.self(),
      process.send(inbox, _),
      None,
    )
  let assert Ok(_) = workspace.accept_invite(kai, secret)
  let assert Ok(hub.Delivery(event: event.WorkspaceChanged("sync", _, _), ..)) =
    process.receive(inbox, 2000)
}

pub fn self_removal_recovers_a_lost_publication_reply_test() {
  let services = support.services()
  let owner = support.ctx(services, support.sign_in(services, 1, "lin"))
  let member = support.ctx(services, support.sign_in(services, 2, "kai"))
  let ws = first(owner)
  let assert Ok(#(_, invite)) =
    workspace.create_invite_guarded(
      owner,
      ws,
      model.Member,
      600,
      guard(owner, ws, False),
    )
  let assert Ok(_) = workspace.accept_invite(member, invite)
  let leave = guard(member, ws, True)
  let root = services.storage
  let interrupted =
    port.Storage(..root, publish: fn(path, expected, value) {
      use _ <- result.try(root.publish(path, expected, value))
      Error(port.OutcomeUnknown("commit reply dropped"))
    })
  let writer = context.AuthContext(..member, store: control.new(interrupted))
  let target = user_id(member)
  let assert Ok(Nil) =
    workspace.remove_member_guarded(writer, ws, target, leave)
  let assert Error(Missing(_)) = workspace.get(member, ws)
  let assert Ok(_) =
    workspace.rename_guarded(owner, ws, "Later", guard(owner, ws, False))
  let before = guard(owner, ws, True)
  let assert Ok(Nil) =
    workspace.remove_member_guarded(member, ws, target, leave)
  let assert Error(Missing(_)) =
    workspace.remove_member_guarded(
      member,
      ws,
      target,
      workspace.WriteGuard(..leave, revision: leave.revision + 1),
    )
  let assert Error(Missing(_)) =
    workspace.remove_member_guarded(
      member,
      ws,
      target,
      workspace.WriteGuard(..leave, operation_id: "other"),
    )
  let assert Error(Missing(_)) =
    workspace.remove_member_guarded(member, ws, user_id(owner), leave)
  assert guard(owner, ws, True).cursor == before.cursor
}
