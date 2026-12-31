//// A storage that does not answer for a while is never taken for one that
//// says "not there": nothing is written over, no credential is called bad, and
//// nothing disappears from a list.  The simulation (`server/sim`) found these.

import gleam/bit_array
import gleam/bool
import gleam/erlang/process
import gleam/http.{Delete, Get, Post}
import gleam/http/request
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/httpc_fetch
import kozo/auth/problem
import kozo/auth/session
import kozo/auth/signing
import kozo/auth/tokens
import kozo/http/router
import kozo/index/index
import kozo/index/reconcile
import kozo/index/redis
import kozo/index/sync_index
import kozo/media/asset
import kozo/mem_storage.{type Tree}
import kozo/redis_mock
import kozo/sim as simulate
import kozo/storage/port.{type Storage, IoError}
import kozo/store/control
import kozo/store/model as account
import kozo/support
import kozo/sync/content
import kozo/sync/engine
import kozo/sync/model
import kozo/sync/state
import kozo/workspace/workspace

/// A storage on which reads and writes of the paths `bad` names fail while
/// `trouble` is on.
fn breakable(bad: fn(String) -> Bool) -> #(Tree, Storage) {
  let #(tree, s) = mem_storage.new()
  let on = fn(path) { bad(path) && result.is_ok(s.stat("trouble")) }
  #(
    tree,
    port.Storage(
      ..s,
      list: fn(p) {
        bool.guard(on(p), Error(IoError("no answer")), fn() { s.list(p) })
      },
      stat: fn(p) {
        bool.guard(on(p), Error(IoError("no answer")), fn() { s.stat(p) })
      },
      read_all: fn(p) {
        bool.guard(on(p), Error(IoError("no answer")), fn() { s.read_all(p) })
      },
      read_range: fn(p, a, n) {
        bool.guard(on(p), Error(IoError("no answer")), fn() {
          s.read_range(p, a, n)
        })
      },
      write_atomic: fn(p, b) {
        bool.guard(on(p), Error(IoError("no answer")), fn() {
          s.write_atomic(p, b)
        })
      },
      delete: fn(p) {
        bool.guard(on(p), Error(IoError("no answer")), fn() { s.delete(p) })
      },
      read_head: fn(p) {
        bool.guard(on(p), Error(IoError("no answer")), fn() { s.read_head(p) })
      },
      publish: fn(p, expected, bytes) {
        bool.guard(on(p), Error(IoError("no answer")), fn() {
          s.publish(p, expected, bytes)
        })
      },
    ),
  )
}

fn trouble(tree: Tree, on: Bool) -> Nil {
  case on {
    True -> mem_storage.plant(tree, "trouble", "")
    False -> {
      let assert Ok(_) = mem_storage.storage(tree).delete("trouble")
      Nil
    }
  }
}

const ws_id = "ws_TEST"

const original = <<"# Original\n">>

fn owner() -> model.Actor {
  model.Actor("usr_TEST", account.all_scopes, fn() { Ok(Nil) })
}

fn seed(storage: Storage, body: BitArray) -> state.View {
  let actor = owner()
  let ws =
    account.Workspace(
      ws_id,
      "Research",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let audience = model.Audience(state.members_rev(initial), 0)
  let folder =
    model.CreateFolder("notes", model.Target("", 0), "Notes", audience)
  let file =
    model.CreateDocument(
      "plan",
      model.Target("notes", 1),
      "Plan.md",
      model.Inline(body),
      audience,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      ws_id,
      actor,
      batch(initial, "seed", [
        model.Operation("folder", [], folder),
        model.Operation("doc", [], file),
      ]),
    )
  current(storage)
}

fn current(storage: Storage) -> state.View {
  let assert Ok(Some(view)) = state.probe(storage, ws_id)
  view
}

fn batch(
  view: state.View,
  key: String,
  commands: List(model.Operation),
) -> model.Batch {
  model.Batch(
    model.Idempotent(key),
    engine.digest(commands),
    state.cursor(view),
    0,
    commands,
  )
}

fn one(view: state.View, key: String, command: model.Command) -> model.Batch {
  batch(view, key, [model.Operation(key, [], command)])
}

pub fn a_failed_head_read_never_changes_paths_or_trash_test() {
  let #(tree, storage) = breakable(string.ends_with(_, "/head"))
  let before = seed(storage, original)
  let actor = owner()
  let assert Ok(doc) = state.object(before, "plan")
  let assert Ok(folder) = state.object(before, "notes")
  let audience = model.Audience(state.members_rev(before), doc.share_rev)
  let target = model.Target(doc.id, doc.generation)
  let destination = model.Target("", 0)
  let move =
    model.Move(target, doc.location_rev, destination, "Moved.md", audience)
  let remove =
    model.Delete(target, doc.location_rev, doc.content_rev, doc.tree_rev, False)
  let delete_folder =
    model.Delete(
      model.Target(folder.id, folder.generation),
      folder.location_rev,
      folder.content_rev,
      folder.tree_rev,
      True,
    )
  let duplicate =
    model.CreateDocument(
      "duplicate",
      model.Target(folder.id, folder.generation),
      doc.name,
      model.Inline(<<"replacement">>),
      audience,
    )

  trouble(tree, True)
  list.each(
    [
      #("create", duplicate),
      #("move", move),
      #("delete", remove),
      #("folder", delete_folder),
    ],
    fn(change) {
      let assert Error(problem.Unavailable(_)) =
        engine.push(storage, ws_id, actor, one(before, change.0, change.1))
      Nil
    },
  )
  trouble(tree, False)
  let fresh = current(storage)
  assert state.cursor(fresh) == state.cursor(before)
  assert state.body(fresh, doc.id) == Ok(original)
  let assert Ok(live) = state.at_path(fresh, "Notes/Plan.md")
  assert live.id == doc.id
  let assert Ok(empty) = state.trash(fresh, None, 10)
  assert empty.items == []

  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, ws_id, actor, one(fresh, "trash", remove))
  let trashed = current(storage)
  let assert Ok(deleted) = state.object(trashed, doc.id)
  let restore =
    one(
      trashed,
      "restore",
      model.Restore(
        model.Target(deleted.id, deleted.generation),
        model.Target(folder.id, folder.generation),
        doc.name,
        model.Audience(state.members_rev(trashed), deleted.share_rev),
      ),
    )
  trouble(tree, True)
  let assert Error(problem.Unavailable(_)) =
    engine.push(storage, ws_id, actor, restore)
  trouble(tree, False)
  let assert Ok(page) = state.trash(current(storage), None, 10)
  assert page.items == [deleted]
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, ws_id, actor, restore)
  let assert Ok(restored) = state.at_path(current(storage), "Notes/Plan.md")
  assert restored.id == doc.id
}

pub fn valid_credentials_are_never_refused_test() {
  let #(tree, storage) =
    breakable(fn(p) {
      string.starts_with(p, ".kozo/tokens")
      || string.starts_with(p, ".kozo/users")
      || string.starts_with(p, ".kozo/session")
      || string.starts_with(p, ".kozo/workspaces")
    })
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let lin = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, lin)
  let assert Ok(token) =
    tokens.create_once(
      ctx,
      "t",
      [account.ScopeRead, account.ScopeAdmin],
      None,
      "trouble-pat",
    )
  let ask = fn(method, path, name, value) {
    simulate.request(method, path)
    |> request.set_header(name, value)
    |> router.handle(services)
  }
  let bearer = "Bearer " <> token.secret
  let access = session.access_cookie <> "=" <> lin.access
  let refresh = session.refresh_cookie <> "=" <> lin.refresh
  trouble(tree, True)
  let me = "/api/v1/auth/me"
  assert ask(Get, me, "authorization", bearer).status == 503
  assert ask(Get, me, "cookie", access).status == 503
  assert workspace.list_mine(ctx) |> is_unavailable
  assert tokens.list_mine(ctx) |> is_unavailable
  // Signing out is not said to be done.
  assert ask(Post, "/auth/logout", "cookie", refresh).status == 503
  trouble(tree, False)
  assert ask(Get, me, "authorization", bearer).status == 200
  assert ask(Get, me, "cookie", access).status == 200
  let assert Ok([_]) = workspace.list_mine(ctx)
  assert ask(Post, "/auth/logout", "cookie", refresh).status == 200
  assert ask(Post, "/auth/refresh", "cookie", refresh).status == 401
  assert ask(Get, me, "cookie", access).status == 401
  let assert Error(problem.Unauthenticated(_)) = workspace.list_mine(ctx)
  let signed_in = support.sign_in(services, 1, "lin")
  let new_access = session.access_cookie <> "=" <> signed_in.access
  assert ask(Delete, "/api/v1/tokens/" <> token.token.id, "cookie", new_access).status
    == 200
  assert ask(Get, me, "authorization", bearer).status == 401
}

fn is_unavailable(result: Result(a, problem.Problem)) -> Bool {
  case result {
    Error(problem.Unavailable(_)) -> True
    _ -> False
  }
}

pub fn a_share_survives_locator_failure_and_a_revocation_survives_retry_test() {
  let #(tree, storage) = breakable(string.starts_with(_, ".kozo/shares/"))
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let before = seed(storage, original)
  let assert Ok(doc) = state.object(before, "plan")
  let target = model.Target(doc.id, doc.generation)
  let share =
    one(
      before,
      "share",
      model.OpenShare(
        target,
        "intent_48f22776ac5832093544f67e",
        doc.content_rev,
        model.Audience(state.members_rev(before), doc.share_rev),
      ),
    )
  let assert Ok(model.Receipt(decision: model.Accepted([opened]), ..)) =
    engine.push(storage, ws_id, owner(), share)
  let assert Some(token) = opened.token
  let get = fn() {
    simulate.request(Get, "/s/" <> token <> ".md")
    |> router.handle(services)
  }
  assert get().status == 200
  trouble(tree, True)
  assert get().status == 503
  trouble(tree, False)
  assert get().status == 200

  let shared = current(storage)
  let assert Ok(shared_doc) = state.object(shared, doc.id)
  let revoke =
    one(
      shared,
      "revoke",
      model.RevokeShare(token, target, shared_doc.share_rev),
    )
  let lost_reply =
    port.Storage(..storage, publish: fn(path, expected, value) {
      use _ <- result.try(storage.publish(path, expected, value))
      case string.ends_with(path, "/head") {
        True -> Error(port.OutcomeUnknown("publication response lost"))
        False -> Ok(Nil)
      }
    })
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as receipt) =
    engine.push(lost_reply, ws_id, owner(), revoke)
  assert engine.push(storage, ws_id, owner(), revoke) == Ok(receipt)
  assert get().status == 404

  let stale_move =
    one(
      shared,
      "stale-move",
      model.Move(
        target,
        shared_doc.location_rev,
        model.Target("", 0),
        "Moved.md",
        model.Audience(state.members_rev(shared), shared_doc.share_rev),
      ),
    )
  let assert Ok(_) = engine.push(storage, ws_id, owner(), stale_move)
  assert get().status == 404
  let assert Error(problem.Missing(_)) =
    state.public_object(current(storage), token)
}

pub fn a_file_is_not_missing_because_the_storage_is_test() {
  let #(tree, storage) = breakable(string.starts_with(_, "assets/"))
  let hash = string.repeat("a", 64)
  let at = asset.path_of(hash, "png")
  mem_storage.plant(tree, at, "bytes")
  let get = fn() {
    asset.serve_published(storage, at, hash, "png", None, None).status
  }
  trouble(tree, True)
  assert get() == 502
  trouble(tree, False)
  assert get() == 200
}

pub fn replicas_that_start_together_use_one_key_test() {
  let #(_, storage) = mem_storage.new()
  let tasks = process.new_subject()
  let keys = process.new_subject()
  list.each([1, 2, 3], fn(_) {
    let _ =
      process.spawn_unlinked(fn() {
        let go = process.new_subject()
        process.send(tasks, go)
        let assert Ok(Nil) = process.receive(go, 2000)
        let assert Ok(ring) = signing.load_or_create(control.new(storage))
        process.send(keys, signing.kid(ring))
      })
    Nil
  })
  let assert Ok(start) =
    list.try_map([1, 2, 3], fn(_) { process.receive(tasks, 2000) })
  list.each(start, fn(go) { process.send(go, Nil) })
  let assert Ok(a) = process.receive(keys, 2000)
  let assert Ok(b) = process.receive(keys, 2000)
  let assert Ok(c) = process.receive(keys, 2000)
  assert a == b && b == c
}

pub fn unsupported_publication_never_creates_a_signing_key_test() {
  let #(_, storage) = mem_storage.new()
  let unsupported =
    port.Storage(..storage, publication: port.PublicationUnsupported)
  assert signing.load_or_create(control.new(unsupported))
    == Error(port.UnsupportedPublication)
  assert storage.read_head(signing.key_path) == Error(port.NotFound)
}

pub fn a_provider_that_hangs_up_is_an_error_test() {
  let assert Ok(req) =
    request.to("http://127.0.0.1:" <> int.to_string(hang_up()) <> "/")
  let assert Error(_) = httpc_fetch.fetch(req)
}

/// The port of a server that closes every connection without an answer.
@external(erlang, "kozo_test_ffi", "hang_up")
fn hang_up() -> Int

pub fn the_index_waits_for_a_published_body_in_trouble_test() {
  let #(tree, storage) = breakable(string.contains(_, "/body/"))
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let #(services, mock) = support.with_index(services, "plain")
  let assert Some(idx) = services.index
  connected(idx.client, 300)
  let body =
    bit_array.from_string(
      "# Plan\n" <> string.repeat("a", content.inline_bytes),
    )
  let published = seed(storage, body)
  let index_key = index.doc_key(ws_id, "Notes/Plan.md")
  trouble(tree, True)
  let assert Error(reconcile.Failed(_)) = reconcile.run_sync(idx, published)
  assert !list.contains(redis_mock.keys(mock), index_key)
  trouble(tree, False)
  let assert Ok(_) = reconcile.run_sync(idx, published)
  assert list.contains(redis_mock.keys(mock), index_key)
  trouble(tree, True)
  let assert Error(reconcile.Failed(_)) = reconcile.run_sync(idx, published)
  assert sync_index.ready(idx, published) == Ok(False)
  trouble(tree, False)
  let assert Ok(_) = reconcile.run_sync(idx, published)
  assert sync_index.ready(idx, published) == Ok(True)
}

/// The client connects beside its caller.
fn connected(client: redis.Client, tries: Int) -> Nil {
  case redis.command(client, ["GET", "kozo:none"]) {
    Ok(_) -> Nil
    Error(_) if tries > 0 -> {
      process.sleep(20)
      connected(client, tries - 1)
    }
    Error(why) -> panic as why
  }
}
