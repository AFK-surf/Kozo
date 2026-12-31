//// The stateless control plane: entities live only in the instance
//// storage, so a fresh server (nothing but the storage) sees everything,
//// and concurrent read-modify-write cycles use storage conditions.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/problem
import kozo/auth/signing
import kozo/auth/tokens
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/control.{Keep, Put, Remove}
import kozo/store/id
import kozo/store/model
import kozo/store/workspace_record
import kozo/support
import kozo/sync/engine
import kozo/sync/state
import kozo/workspace/access
import kozo/workspace/workspace

fn counter_decoder() {
  decode.at(["n"], decode.int)
}

fn counter_json(n: Int) {
  json.object([#("n", json.int(n))])
}

fn exercise(storage: Storage) -> Nil {
  let c = control.new(storage)
  assert control.read(c, ".kozo/things/a.json", counter_decoder()) == Ok(None)
  let assert Ok(Nil) =
    control.create(c, ".kozo/things/a.json", counter_decoder(), counter_json, 1)
  let assert Ok(Nil) =
    control.create(c, ".kozo/things/b.json", counter_decoder(), counter_json, 2)
  assert control.read(c, ".kozo/things/a.json", counter_decoder())
    == Ok(Some(1))
  let assert Ok(names) = control.names(c, ".kozo/things")
  assert list.sort(names, fn(a, b) { string_compare(a, b) }) == ["a", "b"]
  assert control.names(c, ".kozo/none") == Ok([])

  // A second instance on the same storage (a restart, or a replica) sees
  // every write at once: nothing is cached.
  let other = control.new(storage)
  assert control.read(other, ".kozo/things/b.json", counter_decoder())
    == Ok(Some(2))
  let assert Ok(Nil) =
    control.update(
      other,
      ".kozo/things/b.json",
      counter_decoder(),
      counter_json,
      fn(e) { e },
      fn(_) { Ok(#(Put(3), Nil)) },
    )
  assert control.read(c, ".kozo/things/b.json", counter_decoder())
    == Ok(Some(3))

  // Every competing writer retries against the winner's storage version.
  // Checking the count after all 20 replies catches lost increments.
  let done = process.new_subject()
  list.each(support.seq(1, 20), fn(_) {
    process.spawn(fn() { process.send(done, bump(c)) })
  })
  list.each(support.seq(1, 20), fn(_) {
    assert process.receive(done, 30_000) == Ok(Ok(Nil))
  })
  assert control.read(c, ".kozo/things/a.json", counter_decoder())
    == Ok(Some(21))

  // `update` decisions: keep, remove; errors pass through untouched.
  assert update(c, fn(_) { Ok(#(Keep, "kept")) }) == Ok("kept")
  assert update(c, fn(_) { Error("no") }) == Error("no")
  assert update(c, fn(_) { Ok(#(Remove, "gone")) }) == Ok("gone")
  assert control.read(c, ".kozo/things/a.json", counter_decoder()) == Ok(None)
  assert update(c, fn(_) { Ok(#(Remove, Nil)) }) == Ok(Nil)

  // Corrupt files are errors, not silently empty.
  let assert Ok(Nil) =
    storage.write_atomic(".kozo/things/corrupt.json", <<"{">>)
  let assert Error(port.IoError(_)) =
    control.read(c, ".kozo/things/corrupt.json", counter_decoder())
  Nil
}

fn bump(c) {
  control.update(
    c,
    ".kozo/things/a.json",
    counter_decoder(),
    counter_json,
    fn(_) { "storage" },
    fn(found) {
      case found {
        Some(n) -> Ok(#(Put(n + 1), Nil))
        None -> Error("missing")
      }
    },
  )
}

fn update(c, decide) {
  control.update(
    c,
    ".kozo/things/a.json",
    counter_decoder(),
    counter_json,
    fn(_) { "storage" },
    decide,
  )
}

fn string_compare(a: String, b: String) {
  string.compare(a, b)
}

pub fn entities_on_local_fs_test() {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  exercise(storage)
}

/// Sign in, invite a member, then reopen the same control and publication
/// records from a separate LocalFs handle.
pub fn control_plane_restarts_from_durable_storage_test() {
  let dir = support.tmp_dir()
  let assert Ok(storage) = local_fs.open(dir)
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 1, "lin")
  let lin = support.ctx(services, pair)
  let assert Ok(ws) = workspace.create_sync(lin, "Remote", "remote-workspace")
  let kai_pair = support.sign_in(services, 2, "kai")
  let assert Ok(#(_, secret)) =
    workspace.create_invite_guarded(
      lin,
      ws.id,
      model.Member,
      600,
      guard(lin, ws.id),
    )
  let assert Ok(_) =
    workspace.accept_invite(support.ctx(services, kai_pair), secret)

  let assert Ok(reopened) = local_fs.open(dir)
  let restarted = support.services_on(reopened, "http://127.0.0.1:9")
  let kai = support.ctx(restarted, kai_pair)
  let assert Ok(#(again, _)) = workspace.get(kai, ws.id)
  assert again.name == "Remote"
  assert list.length(again.members) == 2
}

pub fn writers_recompute_after_losing_the_same_storage_version_test() {
  let dir = support.tmp_dir()
  let assert Ok(first) = local_fs.open(dir)
  let assert Ok(second) = local_fs.open(dir)
  let ready = process.new_subject()
  let done = process.new_subject()
  list.each([first, second], fn(storage) {
    process.spawn(fn() {
      let receive_go = process.new_subject()
      let c = control.new(storage)
      let result =
        update(c, fn(current) {
          case current {
            None -> {
              process.send(ready, receive_go)
              let assert Ok(Nil) = process.receive(receive_go, 10_000)
              Ok(#(Put(1), Nil))
            }
            Some(n) -> Ok(#(Put(n + 1), Nil))
          }
        })
      process.send(done, result)
    })
  })
  let assert Ok(first_ready) = process.receive(ready, 10_000)
  let assert Ok(second_ready) = process.receive(ready, 10_000)
  process.send(first_ready, Nil)
  process.send(second_ready, Nil)
  assert process.receive(done, 10_000) == Ok(Ok(Nil))
  assert process.receive(done, 10_000) == Ok(Ok(Nil))
  assert control.read(
      control.new(first),
      ".kozo/things/a.json",
      counter_decoder(),
    )
    == Ok(Some(2))
}

pub fn unknown_publication_reads_the_exact_committed_control_record_test() {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  let lost_reply =
    port.Storage(..storage, publish: fn(path, expected, value) {
      use _ <- result.try(storage.publish(path, expected, value))
      Error(port.OutcomeUnknown("test dropped successful reply"))
    })
  let writer = control.new(lost_reply)
  let reader = control.new(storage)
  assert update(writer, fn(_) { Ok(#(Put(12), "published")) })
    == Ok("published")
  assert control.read(reader, ".kozo/things/a.json", counter_decoder())
    == Ok(Some(12))
}

pub fn first_signing_key_is_shared_by_concurrent_starts_test() {
  let dir = support.tmp_dir()
  let assert Ok(first) = local_fs.open(dir)
  let assert Ok(second) = local_fs.open(dir)
  let done = process.new_subject()
  list.each([first, second], fn(storage) {
    process.spawn(fn() {
      process.send(done, signing.load_or_create(control.new(storage)))
    })
  })
  let assert Ok(Ok(a)) = process.receive(done, 10_000)
  let assert Ok(Ok(b)) = process.receive(done, 10_000)
  assert signing.verify(b, signing.sign(a, "fixture")) == Ok("fixture")
}

pub fn discovery_propagates_a_failed_workspace_read_test() {
  let services = support.services()
  let pair = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, pair)
  let assert Ok(ws) =
    workspace.create_sync(ctx, "Read through", "lookup-workspace")
  let storage = services.storage
  let failed =
    port.Storage(..storage, read_head: fn(path) {
      case path == model.workspace_path(ws.id) {
        True -> Error(port.IoError("injected workspace lookup failure"))
        False -> storage.read_head(path)
      }
    })
  let broken = context.AuthContext(..ctx, store: control.new(failed))
  assert workspace.list_mine(broken)
    == Error(problem.Unavailable("injected workspace lookup failure"))
}

pub fn creation_retry_cannot_replace_a_terminated_space_test() {
  let dir = support.tmp_dir()
  let assert Ok(storage) = local_fs.open(dir)
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, pair)
  let assert Ok(created) =
    workspace.create_sync(ctx, "Research", "create-from-phone")
  let assert Ok(second_process) = local_fs.open(dir)
  let restarted = support.services_on(second_process, "http://127.0.0.1:9")
  let ctx = support.ctx(restarted, pair)
  let assert Ok(again) =
    workspace.create_sync(ctx, "Research", "create-from-phone")
  assert created.id == again.id
  let assert Error(problem.Conflict(_)) =
    workspace.create_sync(ctx, "Other", "create-from-phone")
  let assert Ok(actor) = context.sync_actor(ctx)
  let assert Ok(view) =
    state.current(second_process, created.id, actor, model.Owner)
  let ancestor = state.cursor(view)
  let assert Ok(_) =
    workspace.rename_guarded(
      ctx,
      created.id,
      "Renamed research",
      workspace.WriteGuard(
        "rename-before-delete",
        state.revision(view),
        ancestor,
      ),
    )
  let assert Ok(view) =
    state.current(second_process, created.id, actor, model.Owner)
  let guard =
    workspace.WriteGuard(
      "delete-from-phone",
      state.revision(view),
      state.cursor(view),
    )
  let assert Ok(Nil) = workspace.delete_at(ctx, created.id, guard)
  let assert Ok(Nil) = workspace.delete_at(ctx, created.id, guard)
  let changed_cursor = workspace.WriteGuard(..guard, cursor: ancestor)
  assert result.is_error(workspace.delete_at(ctx, created.id, changed_cursor))
  let assert Error(problem.Missing(_)) = workspace.get(ctx, created.id)
  let assert Error(problem.Missing(_)) =
    workspace.create_sync(ctx, "Research", "create-from-phone")
}

pub fn admin_only_token_can_replay_the_original_workspace_mutation_test() {
  let services = support.services()
  let web = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) =
    workspace.create_sync(web, "Original", "create-renamed-space")
  let assert Ok(issued) =
    tokens.create_once(
      web,
      "Administration",
      [model.ScopeAdmin],
      None,
      "admin-test-token",
    )
  let assert Ok(#(user, token)) = tokens.authenticate(web, issued.secret)
  let admin =
    context.AuthContext(
      ..web,
      user: Some(user),
      via: context.PersonalToken(token),
      token_scopes: token.scopes,
    )
  let assert Ok(actor) = context.sync_actor(admin)
  let assert Ok(view) =
    state.current(services.storage, ws.id, actor, model.Owner)
  let guard =
    workspace.WriteGuard(
      "rename-from-token",
      state.revision(view),
      state.cursor(view),
    )
  let assert Ok(#(renamed, _)) =
    workspace.rename_guarded(admin, ws.id, "Renamed", guard)
  assert renamed.name == "Renamed"
  let assert Ok(view) =
    state.current(services.storage, ws.id, actor, model.Owner)
  let newer =
    workspace.WriteGuard(
      "change-again",
      state.revision(view),
      state.cursor(view),
    )
  let assert Ok(_) = workspace.rename_guarded(admin, ws.id, "Latest", newer)
  let assert Ok(#(replayed, _)) =
    workspace.rename_guarded(admin, ws.id, "Renamed", guard)
  assert replayed.name == "Renamed"
  let assert Error(problem.Conflict(_)) =
    workspace.rename_guarded(admin, ws.id, "Different request", guard)
  let assert Ok(#(current, _)) = workspace.get(admin, ws.id)
  assert current.name == "Latest"
}

pub fn invite_acceptance_replays_across_epochs_only_for_a_current_member_test() {
  let services = support.services()
  let owner = support.ctx(services, support.sign_in(services, 1, "lin"))
  let recipient = support.ctx(services, support.sign_in(services, 2, "mei"))
  let assert Ok(ws) = workspace.create_sync(owner, "Shared", "shared-space")
  let root = services.storage
  let assert Ok(owner_actor) = context.sync_actor(owner)
  let assert Ok(recipient_actor) = context.sync_actor(recipient)
  let assert Ok(initial) = state.current(root, ws.id, owner_actor, model.Owner)
  let assert Ok(#(_, secret)) =
    workspace.create_invite_guarded(
      owner,
      ws.id,
      model.Member,
      3600,
      workspace.WriteGuard(
        "invite-member",
        state.revision(initial),
        state.cursor(initial),
      ),
    )

  let assert Ok(#(_, model.Member)) = workspace.accept_invite(recipient, secret)
  let assert Ok(joined) = state.current(root, ws.id, owner_actor, model.Owner)
  let assert Ok(rotated) = engine.rotate(root, ws.id, state.cursor(joined))
  assert state.cursor(rotated).epoch != state.cursor(joined).epoch
  let assert Ok(#(_, model.Member)) = workspace.accept_invite(recipient, secret)
  let assert Ok(replayed) = state.current(root, ws.id, owner_actor, model.Owner)
  assert state.cursor(replayed) == state.cursor(rotated)

  let assert Ok(Nil) =
    workspace.remove_member_guarded(
      owner,
      ws.id,
      recipient_actor.user_id,
      workspace.WriteGuard(
        "remove-member",
        state.members_rev(replayed),
        state.cursor(replayed),
      ),
    )
  let assert Error(problem.Missing(_)) =
    workspace.accept_invite(recipient, secret)
  let assert Error(problem.Missing(_)) = workspace.get(recipient, ws.id)
}

fn guard(ctx: context.AuthContext, ws_id: String) -> workspace.WriteGuard {
  let assert Ok(view) = access.resolve(ctx, ws_id, model.Owner)
  workspace.WriteGuard(
    id.new("test_op"),
    state.revision(view),
    state.cursor(view),
  )
}

pub fn registration_locks_a_verified_candidate_before_pinning_it_test() {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  let c = control.new(storage)
  let ws =
    model.Workspace(
      "ws_fixture",
      "Original",
      "usr_1",
      0,
      [model.Membership("usr_1", model.Owner, 0)],
      [],
    )
  let path = model.workspace_path(ws.id)
  let assert Ok(Nil) = storage.mkdir_p(".kozo/workspaces")
  let stale = <<json.to_string(model.workspace_to_json(ws)):utf8>>
  let approved = model.Workspace(..ws, name: "Approved")
  let assert Ok(Nil) =
    storage.write_atomic(path, <<
      json.to_string(model.workspace_to_json(approved)):utf8,
    >>)

  assert workspace_record.read(c, ws.id)
    == Ok(Some(workspace_record.Ordinary(approved)))
  let assert Error(problem.Conflict(_)) = workspace_record.fence(c, ws)
  let assert Ok(workspace_record.Migrating(first)) =
    workspace_record.fence(c, approved)
  let assert Ok(workspace_record.Migrating(second)) =
    workspace_record.replace_candidate(c, first)
  assert first.namespace != second.namespace
  assert workspace_record.pinned(c, ws.id) == Ok(None)
  // The frozen ACL is nested. Even an old reader that unwraps the control
  // envelope cannot read it as an ordinary writable workspace.
  let assert Ok(fenced) = storage.read_all(path)
  let assert Error(_) =
    json.parse_bits(fenced, decode.at(["entity"], model.workspace_decoder()))
  let digest = Some(id.sha256_hex("approved source"))
  let loser = workspace_record.Location(first.namespace, first.format, digest)
  let winner =
    workspace_record.Location(second.namespace, second.format, digest)
  let assert Error(problem.Conflict(_)) =
    workspace_record.verify_candidate(c, first, loser)
  let assert Error(problem.Conflict(_)) =
    workspace_record.activate(c, ws.id, Some(approved), winner)
  // Lose the first pin after locking the candidate and resume on the
  // original namespace. The verified registration now refuses replacement.
  let lost_pin =
    port.Storage(..storage, publish: fn(at, expected, bytes) {
      case string.ends_with(at, "/migration-origin.json") {
        True -> Error(port.OutcomeUnknown("injected interrupted pin"))
        False -> storage.publish(at, expected, bytes)
      }
    })
  let assert Error(problem.OutcomeUnknown(_)) =
    workspace_record.verify_candidate(control.new(lost_pin), second, winner)
  assert workspace_record.read(c, ws.id)
    == Ok(Some(workspace_record.Verified(second, winner)))
  assert workspace_record.replace_candidate(c, second)
    == Ok(workspace_record.Verified(second, winner))
  assert workspace_record.verify_candidate(c, second, winner) == Ok(winner)
  assert workspace_record.activate(c, ws.id, Some(approved), winner)
    == Ok(winner)
  assert workspace_record.activate(c, ws.id, Some(approved), winner)
    == Ok(winner)
  let assert Error(problem.Conflict(_)) =
    workspace_record.activate(c, ws.id, Some(approved), loser)
  assert workspace_record.read(c, ws.id)
    == Ok(Some(workspace_record.Synced(winner)))

  // Simulate an old registration replacing the JSON after activation.
  let assert Ok(Nil) = storage.write_atomic(path, stale)
  let assert Error(problem.Unavailable(_)) = workspace_record.read(c, ws.id)
  let assert Error(problem.Unavailable(_)) = workspace_record.fence(c, ws)
  assert workspace_record.pinned(c, ws.id) == Ok(Some(winner))
}
