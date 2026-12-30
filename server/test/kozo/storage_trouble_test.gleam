//// A storage that does not answer for a while is never taken for one that
//// says "not there": nothing is written over, no credential is called bad, and
//// nothing disappears from a list.  The simulation (`server/sim`) found these.

import gleam/bool
import gleam/erlang/process
import gleam/http.{Delete, Get, Post}
import gleam/http/request
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/httpc_fetch
import kozo/auth/session
import kozo/auth/signing
import kozo/auth/tokens
import kozo/doc/service
import kozo/http/router
import kozo/index/index
import kozo/index/reconcile
import kozo/index/redis
import kozo/media/asset
import kozo/mem_storage.{type Tree}
import kozo/redis_mock
import kozo/share/share
import kozo/share/store as share_store
import kozo/sim as simulate
import kozo/storage/port.{type Storage, IoError}
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/support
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

fn docs(bad: fn(String) -> Bool) -> #(Tree, service.Workspace) {
  let #(tree, storage) = breakable(bad)
  let ws =
    service.workspace(
      "trouble-" <> support.unique(),
      storage,
      fn(_) { Nil },
      fn(_) { Ok(Nil) },
    )
  // Everything is deleted at one moment: names in the trash meet.
  #(tree, service.Workspace(..ws, now_ms: fn() { 1_796_627_045_123 }))
}

pub fn a_name_is_free_only_when_the_storage_says_so_test() {
  // Only `stat` fails: a write that dared to go on would land.
  let #(tree, storage) = mem_storage.new()
  let ws =
    service.workspace(
      "trouble-" <> support.unique(),
      storage,
      fn(_) { Nil },
      fn(_) { Ok(Nil) },
    )
  let ws = service.Workspace(..ws, now_ms: fn() { 1_796_627_045_123 })
  let create = fn(ws, title, body) {
    service.create(
      ws,
      folder: "",
      title:,
      body:,
      font: None,
      tags: [],
      actor: "u",
    )
  }
  let read = fn(path) { storage.read_all(path) }
  let assert Ok(_) = create(ws, "Plan", "first\n")
  let assert Ok(_) = create(ws, "Other", "other\n")
  let assert Ok(gone) = service.delete(ws, "plan.md", "u")
  let assert Ok(_) = create(ws, "Plan", "second\n")
  let blind =
    service.Workspace(
      ..ws,
      storage: port.Storage(..storage, stat: fn(p) {
        case string.ends_with(p, ".md") {
          True -> Error(IoError("no answer"))
          False -> storage.stat(p)
        }
      }),
    )
  let assert Error(service.Storage(_)) = create(blind, "Plan", "third\n")
  let assert Error(service.Storage(_)) =
    service.add_file(
      blind,
      folder: "",
      name: "Plan",
      content: "x\n",
      actor: "u",
    )
  let assert Error(service.Storage(_)) =
    service.move(blind, from: "other.md", to: "Plan", actor: "u")
  let assert Error(service.Storage(_)) =
    service.trash_restore(blind, gone.name, "u")
  let assert Error(service.Storage(_)) = service.delete(blind, "plan.md", "u")
  assert read("plan.md") == Ok(<<"second\n":utf8>>)
  assert read("other.md") == Ok(<<"other\n":utf8>>)
  assert read(".trash/" <> gone.name <> ".md") == Ok(<<"first\n":utf8>>)
  assert list.length(mem_storage_files(tree)) == 4
}

/// The root's documents and what is in the trash.
fn mem_storage_files(tree: Tree) -> List(String) {
  let s = mem_storage.storage(tree)
  let assert Ok(top) = s.list("")
  let assert Ok(trash) = s.list(".trash")
  list.append(top, trash)
  |> list.filter(fn(e) { !e.is_dir })
  |> list.map(fn(e) { e.path })
}

pub fn a_trashed_document_goes_back_to_its_folder_or_stays_test() {
  let #(tree, ws) = docs(string.ends_with(_, ".path"))
  mem_storage.plant(tree, "notes/plan.md", "text\n")
  let assert Ok(gone) = service.delete(ws, "notes/plan.md", "u")
  trouble(tree, True)
  let assert Error(service.Storage(_)) =
    service.trash_restore(ws, gone.name, "u")
  // The list does not need to know where it was.
  let assert Ok([listed]) = service.trash_list(ws)
  assert listed.name == gone.name && listed.original_path == None
  trouble(tree, False)
  let assert Ok(back) = service.trash_restore(ws, gone.name, "u")
  assert back.path == "notes/plan.md"
}

pub fn nothing_is_in_the_trash_without_where_it_was_test() {
  let #(tree, ws) = docs(string.ends_with(_, ".path"))
  mem_storage.plant(tree, "notes/plan.md", "text\n")
  trouble(tree, True)
  let assert Error(service.Storage(_)) =
    service.delete(ws, "notes/plan.md", "u")
  trouble(tree, False)
  assert service.trash_list(ws) == Ok([])
  let assert Ok(_) = service.delete(ws, "notes/plan.md", "u")
  let assert Ok([listed]) = service.trash_list(ws)
  assert listed.original_path == Some("notes/plan.md")
}

pub fn a_folder_is_not_gone_because_the_storage_is_test() {
  let #(tree, ws) = docs(string.starts_with(_, "notes"))
  mem_storage.plant(tree, "notes/plan.md", "text\n")
  trouble(tree, True)
  let assert Error(service.Storage(_)) =
    service.move_folder(ws, from: "notes", to: "plans", actor: "u")
  let assert Error(service.Storage(_)) =
    service.delete_folder(ws, at: "notes", recursive: True, actor: "u")
  trouble(tree, False)
  let assert Ok(_) =
    service.move_folder(ws, from: "notes", to: "plans", actor: "u")
}

pub fn a_document_moves_only_with_its_shares_test() {
  let #(tree, storage) = mem_storage.new()
  let ws =
    service.workspace(
      "trouble-" <> support.unique(),
      storage,
      fn(_) { Nil },
      fn(_) { Error("no answer") },
    )
  mem_storage.plant(tree, "a.md", "# A\n")
  let assert Ok(doc) = service.get(ws, "a.md")
  let assert Error(service.Storage(_)) =
    service.move(ws, from: "a.md", to: "b", actor: "u")
  let assert Error(service.Storage(_)) =
    service.write_with(
      ws,
      path: "a.md",
      content: "# C\n",
      base_rev: Some(doc.rev),
      auto_rename: True,
      actor: "u",
    )
  assert storage.read_all("a.md") == Ok(<<"# A\n":utf8>>)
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
    tokens.create(ctx, "t", [model.ScopeRead, model.ScopeAdmin], None)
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
  assert ask(Post, "/auth/logout", "cookie", refresh).status == 200
  assert ask(Post, "/auth/refresh", "cookie", refresh).status == 401
  assert ask(Get, me, "cookie", access).status == 401
  let assert Ok([_]) = workspace.list_mine(ctx)
  let signed_in = support.sign_in(services, 1, "lin")
  let new_access = session.access_cookie <> "=" <> signed_in.access
  assert ask(Delete, "/api/v1/tokens/" <> token.token.id, "cookie", new_access).status
    == 200
  assert ask(Get, me, "authorization", bearer).status == 401
}

fn is_unavailable(result: Result(a, e)) -> Bool {
  case result {
    Ok(_) -> False
    Error(e) -> string.starts_with(string.inspect(e), "Unavailable(")
  }
}

pub fn shares_outlive_a_storage_in_trouble_test() {
  let #(tree, storage) = breakable(string.contains(_, "shares/"))
  let shares = share_store.shares(control.new(storage))
  let #(files, ws) = docs(fn(_) { False })
  mem_storage.plant(files, "plan.md", "# Plan\n")
  let open = fn(token) {
    share.respond(
      shares,
      fn(_) { Ok(ws) },
      share.Site(origin: "https://kozo.example", fonts_href: ""),
      share.Markdown(token),
      range: None,
      if_none_match: None,
    ).status
  }
  let assert Ok(made) = share.create(shares, ws, "ws_1", "plan.md", "u")
  trouble(tree, True)
  assert open(made.token) == 503
  let assert Error(share.Store(_)) = share.of_workspace(shares, "ws_1")
  let assert Error(share.Store(_)) = share.revoke(shares, "ws_1", made.token)
  let assert Error(share.Store(_)) =
    share.create(shares, ws, "ws_1", "plan.md", "u")
  let assert Error(_) =
    share.follow_moves(shares, "ws_1")([#("plan.md", "b.md")])
  trouble(tree, False)
  assert open(made.token) == 200
  // Shared again it is the same share: none was made on the way.
  assert share.create(shares, ws, "ws_1", "plan.md", "u") == Ok(made)
  assert share.of_workspace(shares, "ws_1") == Ok([made])
}

pub fn a_share_half_changed_is_mended_test() {
  // What a change that stopped between the link and the list leaves.
  let #(_, storage) = mem_storage.new()
  let c = control.new(storage)
  let shares = share_store.shares(c)
  let #(files, ws) = docs(fn(_) { False })
  mem_storage.plant(files, "plan.md", "# Plan\n")
  let assert Ok(made) = share.create(shares, ws, "ws_1", "plan.md", "u")
  // The link is gone and still listed: it can be revoked again.
  let assert Ok(_) = control.remove(c, model.share_path(made.token))
  assert share.revoke(shares, "ws_1", made.token) == Ok(Nil)
  assert share.of_workspace(shares, "ws_1") == Ok([])
  // Shared again, one that is listed without its link gives way to a new one.
  let assert Ok(made) = share.create(shares, ws, "ws_1", "plan.md", "u")
  let assert Ok(_) = control.remove(c, model.share_path(made.token))
  let assert Ok(new) = share.create(shares, ws, "ws_1", "plan.md", "u")
  assert new.token != made.token
  assert shares.get(made.token) == Error(share.NotFound)
  assert share.of_workspace(shares, "ws_1") == Ok([new])
}

/// Another replica wrote the list as it was before the revocation: nothing
/// that is done with the document later makes the old link work again.
pub fn a_revoked_share_back_in_the_list_stays_revoked_test() {
  let #(_, storage) = mem_storage.new()
  let c = control.new(storage)
  let shares = share_store.shares(c)
  let #(files, ws) = docs(fn(_) { False })
  mem_storage.plant(files, "plan.md", "# Plan\n")
  mem_storage.plant(files, "other.md", "# Other\n")
  let assert Ok(old) = share.create(shares, ws, "ws_1", "plan.md", "u")
  let assert Ok(kept) = share.create(shares, ws, "ws_1", "other.md", "u")
  let list = model.workspace_shares_path("ws_1")
  let assert Ok(before) = storage.read_all(list)
  assert share.revoke(shares, "ws_1", old.token) == Ok(Nil)
  let assert Ok(_) = storage.write_atomic(list, before)
  assert share.follow_moves(shares, "ws_1")([
      #("plan.md", "a/plan.md"),
      #("other.md", "a/other.md"),
    ])
    == Ok(Nil)
  assert shares.get(old.token) == Error(share.NotFound)
  assert share.of_workspace(shares, "ws_1")
    == Ok([model.Share(..kept, path: "a/other.md")])
}

pub fn a_move_never_brings_a_revoked_share_back_test() {
  let #(_, storage) = mem_storage.new()
  let paused = process.new_subject()
  let c = control.new(storage)
  let #(files, ws) = docs(fn(_) { False })
  mem_storage.plant(files, "plan.md", "# Plan\n")
  let assert Ok(made) =
    share.create(share_store.shares(c), ws, "ws_1", "plan.md", "u")
  // The move has read the list and is about to publish it.
  let slow =
    share_store.shares(control.new(
      port.Storage(..storage, publish: fn(p, expected, b) {
        case p == model.workspace_shares_path("ws_1") {
          True -> {
            let resume = process.new_subject()
            process.send(paused, resume)
            let assert Ok(_) = process.receive(resume, 1000)
            Nil
          }
          False -> Nil
        }
        storage.publish(p, expected, b)
      }),
    ))
  let moved = process.new_subject()
  process.spawn(fn() {
    process.send(
      moved,
      share.follow_moves(slow, "ws_1")([#("plan.md", "other.md")]),
    )
  })
  let assert Ok(resume) = process.receive(paused, 1000)
  let shares = share_store.shares(c)
  assert share.revoke(shares, "ws_1", made.token) == Ok(Nil)
  process.send(resume, Nil)
  assert process.receive(moved, 1000) == Ok(Ok(Nil))
  assert shares.get(made.token) == Error(share.NotFound)
  assert share.of_workspace(shares, "ws_1") == Ok([])
}

pub fn a_file_is_not_missing_because_the_storage_is_test() {
  let #(tree, storage) = breakable(string.starts_with(_, "assets/"))
  let hash = string.repeat("a", 64)
  let at = asset.path_of(hash, "png")
  mem_storage.plant(tree, at, "bytes")
  let get = fn() {
    asset.serve(storage, hash:, ext: "png", range: None, if_none_match: None).status
  }
  trouble(tree, True)
  assert get() == 502
  trouble(tree, False)
  assert get() == 200
}

pub fn replicas_that_start_together_use_one_key_test() {
  let #(_, storage) = mem_storage.new()
  let keys = process.new_subject()
  int.range(from: 0, to: 3, with: Nil, run: fn(_, _) {
    process.spawn(fn() {
      // Each finds no key before any of them has written one.
      let slow =
        port.Storage(
          ..storage,
          publication: port.PublicationUnsupported,
          write_atomic: fn(p, b) {
            process.sleep(int.random(200))
            storage.write_atomic(p, b)
          },
        )
      let c = control.new(slow)
      let assert Ok(_) = signing.settle(c)
      let assert Ok(ring) = signing.load_or_create(c)
      process.send(keys, signing.kid(ring))
    })
    Nil
  })
  let assert Ok(a) = process.receive(keys, 5000)
  let assert Ok(b) = process.receive(keys, 5000)
  let assert Ok(c) = process.receive(keys, 5000)
  assert a == b && b == c
}

pub fn a_replica_that_finds_a_new_key_waits_for_the_last_one_test() {
  let #(_, storage) = mem_storage.new()
  let #(_, peer_storage) = mem_storage.new()
  let peer =
    port.Storage(..peer_storage, publication: port.PublicationUnsupported)
  let assert Ok(last) = signing.load_or_create(control.new(peer))
  let assert Ok(late_write) = peer.read_all(signing.key_path)
  let checked = process.new_subject()
  let dated =
    port.Storage(
      ..storage,
      publication: port.PublicationUnsupported,
      stat: fn(p) {
        use s <- result.map(storage.stat(p))
        process.send(checked, Nil)
        port.Stat(..s, mtime_ms: id.now_ms())
      },
    )
  let c = control.new(dated)
  let assert Ok(first) = signing.load_or_create(c)
  assert signing.kid(first) != signing.kid(last)
  let keys = process.new_subject()
  process.spawn(fn() {
    let assert Ok(Nil) = signing.settle(c)
    let assert Ok(ring) = signing.load_or_create(c)
    process.send(keys, signing.kid(ring))
  })
  let assert Ok(Nil) = process.receive(checked, 1000)
  assert process.receive(keys, 200) == Error(Nil)
  // Complete the other replica's legacy PUT after the first key was seen.
  let assert Ok(Nil) = storage.write_atomic(signing.key_path, late_write)
  assert process.receive(keys, 5000) == Ok(signing.kid(last))
}

pub fn a_provider_that_hangs_up_is_an_error_test() {
  let assert Ok(req) =
    request.to("http://127.0.0.1:" <> int.to_string(hang_up()) <> "/")
  let assert Error(_) = httpc_fetch.fetch(req)
}

/// The port of a server that closes every connection without an answer.
@external(erlang, "kozo_test_ffi", "hang_up")
fn hang_up() -> Int

pub fn the_index_waits_for_a_storage_in_trouble_test() {
  let #(tree, storage) = breakable(string.ends_with(_, "plan.md"))
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let lin = support.sign_in(services, 1, "lin")
  let assert Ok([#(ws, _)]) = workspace.list_mine(support.ctx(services, lin))
  let #(services, mock) = support.with_index(services, "plain")
  let assert Some(idx) = services.index
  connected(idx.client, 300)
  mem_storage.plant(tree, "workspaces/" <> ws.id <> "/plan.md", "# Title\n")
  let files =
    service.workspace(
      ws.id,
      context.workspace_storage(storage, ws.id),
      fn(_) { Nil },
      fn(_) { Ok(Nil) },
    )
  trouble(tree, True)
  // Listed by its name alone it would never be read again.
  let assert Error(reconcile.Failed(_)) = reconcile.run(idx, files)
  assert !list.contains(redis_mock.keys(mock), index.doc_key(ws.id, "plan.md"))
  trouble(tree, False)
  let assert Ok(_) = reconcile.run(idx, files)
  assert list.contains(redis_mock.keys(mock), index.doc_key(ws.id, "plan.md"))
  // One that the storage never lets us read is listed by its name.
  let closed =
    service.Workspace(
      ..files,
      storage: port.Storage(..files.storage, read_all: fn(_) {
        Error(port.PermissionDenied)
      }),
    )
  mem_storage.plant(tree, "workspaces/" <> ws.id <> "/closed.md", "# No\n")
  let assert Ok(_) = reconcile.run(idx, closed)
  assert list.contains(redis_mock.keys(mock), index.doc_key(ws.id, "closed.md"))
  // Nor is the workspace taken for one that is gone.
  reconcile.sweep(idx, fn(_) { Error(Nil) })
  assert list.contains(redis_mock.keys(mock), index.doc_key(ws.id, "plan.md"))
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
