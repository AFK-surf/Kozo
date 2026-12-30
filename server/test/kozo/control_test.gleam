//// The stateless control plane: entities live only in the instance
//// storage, so a fresh server (nothing but the storage) sees everything,
//// on `LocalFs` and on `OtpSsh`; read-modify-write cycles of this node are
//// serialized.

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
import kozo/sshd
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/control.{Keep, Put, Remove}
import kozo/store/model
import kozo/store/workspace_record
import kozo/support
import kozo/sync/engine
import kozo/sync/state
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
  let assert Ok(Nil) = control.write(c, ".kozo/things/a.json", counter_json(1))
  let assert Ok(Nil) = control.write(c, ".kozo/things/b.json", counter_json(2))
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
    control.write(other, ".kozo/things/b.json", counter_json(3))
  assert control.read(c, ".kozo/things/b.json", counter_decoder())
    == Ok(Some(3))

  // Concurrent updates of one entity in this node are serialized: 20
  // writers at once, each reporting back when its update has returned, and
  // no increment is lost. The count is read only once all of them answered
  // (no polling of the storage beside the writers: the lock's retries can
  // take seconds on a slow runner).
  let done = process.new_subject()
  list.each(support.seq(1, 20), fn(_) {
    sshd.spawn_holder(fn() { process.send(done, bump(c)) })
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
  let assert Ok(Nil) = control.remove(c, ".kozo/things/a.json")

  // Corrupt files are errors, not silently empty.
  let assert Ok(Nil) = storage.write_atomic(".kozo/things/b.json", <<"{">>)
  let assert Error(port.IoError(_)) =
    control.read(c, ".kozo/things/b.json", counter_decoder())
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

pub fn entities_on_otp_ssh_test() {
  let s = sshd.start()
  exercise(sshd.storage(s))
  sshd.stop(s)
}

/// The whole control plane over SFTP: sign in, workspaces, invites, then a
/// fresh server on the same storage serves all of it.
pub fn control_plane_restarts_from_ssh_storage_test() {
  let s = sshd.start()
  let storage = sshd.storage(s)
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 1, "lin")
  let lin = support.ctx(services, pair)
  let assert Ok(ws) = workspace.create(lin, "Remote")
  let kai_pair = support.sign_in(services, 2, "kai")
  let assert Ok(#(_, secret)) =
    workspace.create_invite(lin, ws.id, model.Member, 600)
  let assert Ok(_) =
    workspace.accept_invite(support.ctx(services, kai_pair), secret)

  let restarted = support.services_on(storage, "http://127.0.0.1:9")
  let kai = support.ctx(restarted, kai_pair)
  let assert Ok(#(again, _)) = workspace.get(kai, ws.id)
  assert again.name == "Remote"
  assert list.length(again.members) == 2
  sshd.stop(s)
}

pub fn writers_recompute_after_losing_the_same_storage_version_test() {
  let dir = support.tmp_dir()
  let assert Ok(first) = local_fs.open(dir)
  let assert Ok(second) = local_fs.open(dir)
  let ready = process.new_subject()
  let done = process.new_subject()
  list.each([first, second], fn(storage) {
    sshd.spawn_holder(fn() {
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
    sshd.spawn_holder(fn() {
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
  let assert Ok(ws) = workspace.create(ctx, "Read through")
  let storage = services.storage
  let failed =
    port.Storage(..storage, read_head: fn(path) {
      case path == model.workspace_path(ws.id) {
        True -> Error(port.IoError("injected workspace lookup failure"))
        False -> storage.read_head(path)
      }
    })
  let broken = context.AuthContext(..ctx, store: control.new(failed))
  assert workspace.list_mine_with_mode(broken)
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
      Some(workspace.WriteGuard(
        "rename-before-delete",
        state.revision(view),
        ancestor,
      )),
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
    tokens.create(web, "Administration", [model.ScopeAdmin], None)
  let assert Ok(#(user, token)) =
    tokens.authenticate_current(web, issued.secret)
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
    workspace.rename_guarded(admin, ws.id, "Renamed", Some(guard))
  assert renamed.name == "Renamed"
  let assert Ok(view) =
    state.current(services.storage, ws.id, actor, model.Owner)
  let newer =
    workspace.WriteGuard(
      "change-again",
      state.revision(view),
      state.cursor(view),
    )
  let assert Ok(_) =
    workspace.rename_guarded(admin, ws.id, "Latest", Some(newer))
  let assert Ok(#(replayed, _)) =
    workspace.rename_guarded(admin, ws.id, "Renamed", Some(guard))
  assert replayed.name == "Renamed"
  let assert Error(problem.Conflict(_)) =
    workspace.rename_guarded(admin, ws.id, "Different request", Some(guard))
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
      Some(workspace.WriteGuard(
        "invite-member",
        state.revision(initial),
        state.cursor(initial),
      )),
    )

  let assert Ok(#(_, model.Member, "sync_v1")) =
    workspace.accept_invite_with_mode(recipient, secret)
  let assert Ok(joined) = state.current(root, ws.id, owner_actor, model.Owner)
  let assert Ok(rotated) = engine.rotate(root, ws.id, state.cursor(joined))
  assert state.cursor(rotated).epoch != state.cursor(joined).epoch
  let assert Ok(#(_, model.Member, "sync_v1")) =
    workspace.accept_invite_with_mode(recipient, secret)
  let assert Ok(replayed) = state.current(root, ws.id, owner_actor, model.Owner)
  assert state.cursor(replayed) == state.cursor(rotated)

  let assert Ok(Nil) =
    workspace.remove_member_guarded(
      owner,
      ws.id,
      recipient_actor.user_id,
      Some(workspace.WriteGuard(
        "remove-member",
        state.revision(replayed),
        state.cursor(replayed),
      )),
    )
  let assert Error(problem.Missing(_)) =
    workspace.accept_invite_with_mode(recipient, secret)
  let assert Error(problem.Missing(_)) = workspace.get(recipient, ws.id)
}

pub fn workspace_registration_can_only_activate_the_approved_ordinary_record_test() {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  let c = control.new(storage)
  let ws =
    model.Workspace(
      "ws_fixture",
      "Original",
      "usr_1",
      0,
      [
        model.Membership("usr_1", model.Owner, 0),
      ],
      [],
    )
  let assert Ok(Nil) = workspace_record.create_files(c, ws)
  let approved = model.Workspace(..ws, name: "Approved")
  let assert Ok(Nil) =
    workspace_record.update_files(c, ws.id, fn(_) { Ok(#(Put(approved), Nil)) })
  let first =
    workspace_record.Location(
      "0123456789abcdef0123456789abcdef",
      workspace_record.Head,
      Some("migration"),
    )
  let assert Error(problem.Conflict(_)) =
    workspace_record.activate(c, ws.id, Some(ws), first)
  assert workspace_record.read(c, ws.id)
    == Ok(Some(workspace_record.Ordinary(approved)))
  assert workspace_record.activate(c, ws.id, Some(approved), first) == Ok(first)
  let replay =
    workspace_record.Location(
      ..first,
      namespace: "11111111111111111111111111111111",
    )
  assert workspace_record.activate(c, ws.id, Some(approved), replay)
    == Ok(first)
  let assert Error(problem.PreconditionRequired(_)) =
    workspace_record.update_files(c, ws.id, fn(_) { Ok(#(Put(ws), Nil)) })
  assert workspace_record.read(c, ws.id)
    == Ok(Some(workspace_record.Synced(first)))
}
