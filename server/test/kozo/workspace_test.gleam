//// Multi-tenant workspaces: cross-tenant isolation, roles, invites, the
//// last-owner rule, deletion, the user's workspace index, and the
//// `workspaces/<id>/` sandbox of each workspace's storage.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{Get, Post}
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/problem.{Conflict, Forbidden, Invalid, Missing}
import kozo/auth/session
import kozo/auth/users
import kozo/http/router
import kozo/sim as simulate
import kozo/storage/port
import kozo/store/control
import kozo/store/model
import kozo/store/workspace_record
import kozo/support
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

pub fn cross_tenant_isolation_and_roles_test() {
  let services = support.services()
  let lin = support.ctx(services, support.sign_in(services, 1, "lin"))
  let kai = support.ctx(services, support.sign_in(services, 2, "kai"))
  let ws = first(lin)

  // Kai cannot see, read, change or use Lin's workspace: all `Missing`.
  let assert Error(Missing(_)) = workspace.get(kai, ws)
  let assert Error(Missing(_)) = workspace.members(kai, ws)
  let assert Error(Missing(_)) = workspace.rename(kai, ws, "mine")
  let assert Error(Missing(_)) = workspace.delete(kai, ws)
  let assert Error(Missing(_)) =
    workspace.create_invite(kai, ws, model.Member, 600)
  let assert Error(Missing(_)) = access.storage(kai, ws, model.Member)
  let assert Error(Missing(_)) = workspace.get(lin, first(kai))
  // Ids that are not workspace ids never reach the storage.
  let assert Error(Missing(_)) = workspace.get(lin, "../users/1")
  let assert Error(Missing(_)) = workspace.get(lin, "ws_a/../b")

  // Lin's storage is `workspaces/<id>/` of the instance storage.
  let assert Ok(s) = access.storage(lin, ws, model.Member)
  let assert Ok(Nil) = s.write_atomic("hello.md", <<"hi">>)
  assert { services.storage }.read_all("workspaces/" <> ws <> "/hello.md")
    == Ok(<<"hi">>)
  let assert Error(port.InvalidPath(_)) =
    s.read_all("../../.kozo/signing_key.json")

  // Invite Kai as a member; the invite is single-use.
  let assert Ok(#(_, secret)) =
    workspace.create_invite(lin, ws, model.Member, 600)
  let assert Ok(#(_, model.Member)) = workspace.accept_invite(kai, secret)
  let assert Error(Missing(_)) = workspace.accept_invite(kai, secret)
  let assert Error(Missing(_)) = workspace.accept_invite(kai, "kozo_inv.x.y")
  let assert Ok(#(_, model.Member)) = workspace.get(kai, ws)
  let assert Ok(ks) = access.storage(kai, ws, model.Member)
  assert ks.read_all("hello.md") == Ok(<<"hi">>)
  // Kai's index lists it.
  let assert Ok(mine) = workspace.list_mine(kai)
  assert list.map(mine, fn(p) { { p.0 }.id }) == [first_of(mine), ws]

  // Members cannot manage; admins cannot touch owners.
  let assert Error(Forbidden(_)) = workspace.rename(kai, ws, "x")
  let assert Error(Forbidden(_)) =
    workspace.create_invite(kai, ws, model.Member, 600)
  let assert Error(Forbidden(_)) = workspace.invites(kai, ws)
  let assert Error(Forbidden(_)) =
    workspace.update_role(kai, ws, user_id(kai), model.Admin)
  let assert Ok(_) = workspace.update_role(lin, ws, user_id(kai), model.Admin)
  let assert Ok(_) = workspace.rename(kai, ws, "Team")
  let assert Error(Forbidden(_)) =
    workspace.update_role(kai, ws, user_id(kai), model.Owner)
  let assert Error(Forbidden(_)) =
    workspace.update_role(kai, ws, user_id(lin), model.Member)
  let assert Error(Forbidden(_)) =
    workspace.remove_member(kai, ws, user_id(lin))
  let assert Error(Forbidden(_)) =
    workspace.create_invite(kai, ws, model.Owner, 600)
  let assert Error(Forbidden(_)) = workspace.delete(kai, ws)
  let assert Error(Invalid(_)) =
    workspace.create_invite(lin, ws, model.Member, 1)

  // The last owner stays.
  let assert Error(Conflict(_)) =
    workspace.update_role(lin, ws, user_id(lin), model.Admin)
  let assert Error(Conflict(_)) = workspace.remove_member(lin, ws, user_id(lin))
  // With a second owner, the first may step down.
  let assert Ok(_) = workspace.update_role(lin, ws, user_id(kai), model.Owner)
  let assert Ok(_) = workspace.update_role(lin, ws, user_id(lin), model.Member)
  let assert Error(Conflict(_)) = workspace.remove_member(kai, ws, user_id(kai))

  // Revoked invites do not work; members may leave (and drop from their
  // index).
  let assert Ok(#(inv, secret2)) =
    workspace.create_invite(kai, ws, model.Admin, 600)
  let assert Ok([_]) = workspace.invites(kai, ws)
  let assert Ok(Nil) = workspace.revoke_invite(kai, ws, inv.id)
  let mia = support.ctx(services, support.sign_in(services, 3, "mia"))
  let assert Error(Missing(_)) = workspace.accept_invite(mia, secret2)
  let assert Ok(Nil) = workspace.remove_member(lin, ws, user_id(lin))
  let assert Error(Missing(_)) = workspace.get(lin, ws)
  let assert Ok(lin_user) = users.get(services.control, user_id(lin))
  assert !list.contains(lin_user.workspace_ids, ws)

  // The owner deletes: the registration retires and the files stay.
  let assert Ok(Nil) = workspace.delete(kai, ws)
  let assert Error(Missing(_)) = workspace.get(kai, ws)
  assert workspace_record.read(services.control, ws)
    == Ok(Some(workspace_record.Retired))
  assert { services.storage }.read_all("workspaces/" <> ws <> "/hello.md")
    == Ok(<<"hi">>)
  let assert Ok(kai_user) = users.get(services.control, user_id(kai))
  assert !list.contains(kai_user.workspace_ids, ws)
}

fn first_of(l: List(#(model.Workspace, model.Role))) -> String {
  let assert [#(w, _), ..] = l
  w.id
}

pub fn a_concurrent_ordinary_rejoin_keeps_the_workspace_in_the_index_test() {
  let services = support.services()
  let owner = support.ctx(services, support.sign_in(services, 1, "owner"))
  let member = support.ctx(services, support.sign_in(services, 2, "member"))
  let ws = first(owner)
  let member_id = user_id(member)
  let assert Ok(#(_, first_token)) =
    workspace.create_invite(owner, ws, model.Member, 600)
  let assert Ok(_) = workspace.accept_invite(member, first_token)
  let assert Ok(#(_, new_token)) =
    workspace.create_invite(owner, ws, model.Member, 600)
  let storage = services.storage
  let assert Ok(member_path) = model.user_path(member_id)
  let publishing = process.new_subject()
  let paused_storage =
    port.Storage(..storage, publish: fn(path, expected, bytes) {
      let keeping_workspace =
        bit_array.to_string(bytes)
        |> result.map(string.contains(_, ws))
        |> result.unwrap(False)
      case path == member_path && !keeping_workspace {
        True -> {
          let resume = process.new_subject()
          process.send(publishing, resume)
          let assert Ok(_) = process.receive(resume, 1000)
          Nil
        }
        False -> Nil
      }
      storage.publish(path, expected, bytes)
    })
  let owner = context.AuthContext(..owner, store: control.new(paused_storage))
  let removed = process.new_subject()
  process.spawn(fn() {
    process.send(removed, workspace.remove_member(owner, ws, member_id))
  })
  let assert Ok(resume) = process.receive(publishing, 1000)
  let assert Error(Missing(_)) = workspace.get(member, ws)
  let assert Ok(_) = workspace.accept_invite(member, new_token)
  process.send(resume, Nil)
  let assert Ok(Ok(Nil)) = process.receive(removed, 1000)
  let assert Ok(#(_, model.Member)) = workspace.get(member, ws)
  let assert Ok(user) = users.get(services.control, member_id)
  assert list.contains(user.workspace_ids, ws)
}

pub fn workspaces_survive_a_restart_test() {
  let services = support.services()
  let pair = support.sign_in(services, 1, "lin")
  let lin = support.ctx(services, pair)
  let assert Ok(ws) = workspace.create(lin, "Second")
  let restarted = support.services_on(services.storage, "http://127.0.0.1:9")
  let lin2 = support.ctx(restarted, pair)
  let assert Ok([_, #(again, model.Owner)]) = workspace.list_mine(lin2)
  assert again == ws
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
    mcp(kai, "workspace_create", json.object([#("name", json.string("Two"))]))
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
