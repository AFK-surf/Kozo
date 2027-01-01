//// Published folders through the directory index and the REST/MCP routes.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/auth/context
import kozo/auth/problem
import kozo/auth/session
import kozo/auth/signing
import kozo/doc/published
import kozo/doc/service
import kozo/doc_service_test as fixture
import kozo/http/router
import kozo/mem_storage
import kozo/sim
import kozo/storage/local_fs
import kozo/storage/port
import kozo/store/control
import kozo/store/model as account
import kozo/support
import kozo/sync/content
import kozo/sync/data
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model
import kozo/sync/state
import kozo/workspace/workspace

pub fn directory_pages_are_disjoint_and_pinned_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, view) = fixture.initialize(store)
  let assert Ok(keys) = signing.load_or_create(control.new(store))
  let visible = fixture.audience(view, 0)
  let root = fixture.workspace_root
  let folder = model.Target("folder", 1)
  let sub = model.Target("sub", 1)
  let files =
    list.map(support.seq(1, 9), fn(i) {
      let name = "day-" <> int.to_string(i)
      model.CreateDocument(
        name,
        folder,
        name <> ".md",
        model.Inline(<<"draft\r\n">>),
        visible,
      )
    })
  let view =
    fixture.submit(store, actor, view, "seed", [
      model.CreateFolder("folder", root, "Notes", visible),
      model.CreateFolder("sub", folder, "Daily", visible),
      model.CreateFolder("empty", folder, "Empty", visible),
      model.CreateDocument(
        "deep",
        sub,
        "deep.md",
        model.Inline(<<"deep">>),
        visible,
      ),
      ..files
    ])

  let assert Ok(first) =
    published.list_page(view, keys, actor.user_id, "Notes", False, 3, None)
  let assert Some(cursor) = first.next_cursor
  let original = state.workspace(view)
  let assert Ok(other) =
    engine.initialize(store, account.Workspace(..original, id: "ws_OTHER"))
  let assert Error(problem.Invalid(_)) =
    published.list_page(
      other,
      keys,
      actor.user_id,
      "Notes",
      False,
      3,
      Some(cursor),
    )
  let assert Ok(payload) = signing.verify(keys, cursor)
  let unsigned = bit_array.base64_url_encode(<<payload:utf8>>, False)
  let assert Error(problem.Invalid(_)) =
    published.list_page(
      view,
      keys,
      actor.user_id,
      "Notes",
      False,
      3,
      Some(unsigned),
    )

  let assert Error(problem.Invalid(_)) =
    published.list_page(
      view,
      keys,
      "usr_other",
      "Notes",
      False,
      3,
      Some(cursor),
    )
  let assert Error(problem.Invalid(_)) =
    published.list_page(
      view,
      keys,
      actor.user_id,
      "Notes",
      False,
      3,
      Some(cursor <> "a"),
    )

  let updated =
    fixture.submit(store, actor, view, "new", [
      model.CreateDocument(
        "new",
        folder,
        "day-15.md",
        model.Inline(<<"new">>),
        visible,
      ),
    ])
  let assert Error(problem.Conflict(_)) =
    published.list_page(
      updated,
      keys,
      actor.user_id,
      "Notes",
      False,
      3,
      Some(cursor),
    )
  let assert Error(problem.Invalid(_)) =
    published.list_page(
      view,
      keys,
      actor.user_id,
      "Notes",
      True,
      3,
      Some(cursor),
    )
  let assert Error(problem.Invalid(_)) =
    published.list_page(
      view,
      keys,
      actor.user_id,
      "Notes",
      False,
      3,
      Some("bad"),
    )
  let assert Error(service.Invalid(_)) = service.check_limit(Some(0))
  let assert Error(service.Invalid(_)) = service.check_limit(Some(501))
  let assert Error(_) =
    published.list_page(view, keys, actor.user_id, ".trash", False, 3, None)
  let assert Error(_) =
    published.list_page(view, keys, actor.user_id, "absent", False, 3, None)

  let later = pages(view, keys, actor.user_id, "Notes", False, Some(cursor))
  let assert Ok(last) = list.last(later)
  assert !last.has_more && last.next_cursor == None
  let paths =
    list.map(support.seq(1, 9), fn(i) {
      "Notes/day-" <> int.to_string(i) <> ".md"
    })
  let daily = service.Folder("Notes/Daily", "Daily")
  let empty = service.Folder("Notes/Empty", "Empty")
  // The published index orders all siblings by case-folded name. A page
  // splits folders and documents into separate arrays after applying its limit.
  assert list.map([first, ..later], fn(page) {
      #(page.folders, list.map(page.docs, fn(entry) { entry.path }))
    })
    == [
      #([daily], list.take(paths, 2)),
      #([], list.take(list.drop(paths, 2), 3)),
      #([], list.take(list.drop(paths, 5), 3)),
      #([empty], list.drop(paths, 8)),
    ]
  let nested = pages(view, keys, actor.user_id, "Notes", True, None)
  assert list.flat_map(nested, fn(page) { page.folders }) == [daily, empty]
  let nested_docs =
    nested |> list.flat_map(fn(page) { list.map(page.docs, fn(e) { e.path }) })
  assert nested_docs == ["Notes/Daily/deep.md", ..paths]
  assert published.list_page(
      view,
      keys,
      actor.user_id,
      "Notes/Empty",
      False,
      3,
      None,
    )
    == Ok(service.Page([], [], None, False))
}

fn pages(
  view: state.View,
  keys: signing.Keyring,
  user_id: String,
  folder: String,
  recursive: Bool,
  cursor: Option(String),
) -> List(service.Page) {
  let assert Ok(page) =
    published.list_page(view, keys, user_id, folder, recursive, 3, cursor)
  assert list.length(page.folders) + list.length(page.docs) <= 3
  case page.next_cursor {
    Some(next) -> [
      page,
      ..pages(view, keys, user_id, folder, recursive, Some(next))
    ]
    None -> [page]
  }
}

pub fn moving_tree_updates_paths_and_shares_in_one_commit_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, base) = fixture.initialize(store)
  let visible = fixture.audience(base, 0)
  let root = fixture.workspace_root
  let folder = model.Target("folder", 1)
  let sub = model.Target("sub", 1)
  let archive = model.Target("archive", 1)
  let seeded =
    fixture.submit(store, actor, base, "seed", [
      model.CreateFolder("folder", root, "Notes", visible),
      model.CreateFolder("sub", folder, "Daily", visible),
      model.CreateFolder("empty", folder, "Empty", visible),
      model.CreateFolder("archive", root, "Archive", visible),
      model.CreateDocument(
        "note",
        sub,
        "note.md",
        model.Inline(<<"original\r\n">>),
        visible,
      ),
      model.CreateDocument(
        "retired",
        sub,
        "retired.md",
        model.Inline(<<"older draft">>),
        visible,
      ),
    ])
  let assert Ok(doc) = state.object(seeded, "note")
  let share =
    fixture.batch(seeded, "share", [
      model.OpenShare(
        fixture.target(doc),
        "abcdefghijklmnop",
        doc.content_rev,
        visible,
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted([outcome]), ..)) =
    engine.push(store, fixture.ws_id, actor, share)
  let assert Some(token) = outcome.token
  let shared = fixture.current(store, actor)
  let assert Ok(item) = state.object(shared, "folder")
  let move = fn(parent, name) {
    model.Move(
      folder,
      item.location_rev,
      parent,
      name,
      fixture.audience(shared, 0),
    )
  }
  list.each(
    [move(sub, "cycle"), move(folder, "self"), move(root, "Archive")],
    fn(command) {
      let key = case command {
        model.Move(name:, ..) -> name
        _ -> panic
      }
      let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
        engine.push(
          store,
          fixture.ws_id,
          actor,
          fixture.batch(shared, key, [command]),
        )
      Nil
    },
  )
  let current = fixture.current(store, actor)
  assert state.path_of(current, doc.id) == Ok("Notes/Daily/note.md")
  let assert Ok(retired) = state.object(current, "retired")
  let _ =
    fixture.submit(store, actor, current, "retire", [
      fixture.delete(retired, False),
    ])
  let moved =
    fixture.submit(store, actor, current, "move", [move(archive, "Moved")])
  assert state.trash_origin(moved, retired.id)
    == Ok(Some("Notes/Daily/retired.md"))
  let assert Error(_) = state.at_path(moved, "Archive/Moved/Daily/retired.md")
  assert state.path_of(moved, doc.id) == Ok("Archive/Moved/Daily/note.md")
  assert state.path_of(moved, "empty") == Ok("Archive/Moved/Empty")
  assert state.body(moved, doc.id) == Ok(<<"original\r\n">>)
  let assert Ok(public) = state.public_object(moved, token)
  assert public.id == doc.id && public.generation == doc.generation
  let assert Error(_) = state.at_path(moved, "Notes/Daily/note.md")
}

pub fn directory_deletion_respects_tree_version_and_restores_original_bytes_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, base) = fixture.initialize(store)
  let visible = fixture.audience(base, 0)
  let root = fixture.workspace_root
  let folder = model.Target("folder", 1)
  let seeded =
    fixture.submit(store, actor, base, "create", [
      model.CreateFolder("folder", root, "Notes", visible),
      model.CreateFolder("empty", root, "Empty", visible),
    ])
  let assert Ok(unmodified) = state.object(seeded, "folder")
  let assert Ok(empty) = state.object(seeded, "empty")
  let filled =
    fixture.submit(store, actor, seeded, "add", [
      fixture.delete(empty, False),
      model.CreateDocument(
        "draft",
        folder,
        "draft.md",
        model.Inline(<<"bytes\r\n">>),
        visible,
      ),
    ])
  let assert Error(_) = state.at_path(filled, "Empty")
  let assert Ok(updated) = state.object(filled, "folder")
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(
      store,
      fixture.ws_id,
      actor,
      fixture.batch(seeded, "stale", [
        fixture.delete(unmodified, True),
      ]),
    )
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(
      store,
      fixture.ws_id,
      actor,
      fixture.batch(filled, "nonempty", [
        fixture.delete(updated, False),
      ]),
    )
  let current = fixture.current(store, actor)
  let trashed =
    fixture.submit(store, actor, current, "delete", [
      fixture.delete(updated, True),
    ])
  assert state.trash_origin(trashed, "draft") == Ok(Some("Notes/draft.md"))
  let assert Error(_) = state.at_path(trashed, "Notes/draft.md")
  let assert Ok(removed) = state.object(trashed, "folder")
  let restored =
    fixture.submit(store, actor, trashed, "restore", [
      model.Restore(
        fixture.target(removed),
        root,
        "Restored",
        fixture.audience(trashed, removed.share_rev),
      ),
    ])
  let assert Ok(draft) = state.at_path(restored, "Restored/draft.md")
  assert draft.id == "draft" && draft.generation == 2
  assert state.body(restored, draft.id) == Ok(<<"bytes\r\n">>)
}

pub fn rest_creates_and_mcp_moves_the_same_folder_test() {
  let reads = process.new_subject()
  let assert Ok(root) = local_fs.open(support.tmp_dir())
  let storage =
    port.Storage(..root, read_all: fn(at) {
      case string.contains(at, "/body/") {
        True -> process.send(reads, at)
        False -> Nil
      }
      root.read_all(at)
    })
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let login = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, login)
  let assert Ok(ws) = workspace.create_sync(ctx, "Folders", "new_folders")
  let assert Ok(actor) = context.sync_actor(ctx)
  let current = fn() {
    let assert Ok(view) =
      state.current(services.storage, ws.id, actor, account.Member)
    view
  }
  let request = fn(method, at) {
    sim.request(method, at)
    |> sim.header("cookie", session.access_cookie <> "=" <> login.access)
  }
  let folder_url = "/api/v1/workspaces/" <> ws.id <> "/folders"
  let initial = current()
  let guard = fn(view, key, extra) {
    json.object([
      #("idempotency_key", json.string(key)),
      #("cursor", head.cursor_json(state.cursor(view))),
      #("parent_id", json.null()),
      #("members_rev", json.int(state.members_rev(view))),
      #("object_id", json.string("notes")),
      ..extra
    ])
  }
  let create = fn(fields) {
    request(http.Post, folder_url)
    |> sim.json_body(json.object([#("path", json.string("Notes")), ..fields]))
    |> router.handle(services)
  }
  assert create([]).status == 428
  let created = create([#("sync", guard(initial, "create", []))])
  assert created.status == 200 || created.status == 201
  assert json.parse(
      sim.read_body(created),
      decode.at(["folder", "path"], decode.string),
    )
    == Ok("Notes")

  let view = current()
  let assert Ok(folder) = state.object(view, "notes")
  let open = fixture.audience(view, 0)
  // Each document has its own content chunk, beyond the inline threshold.
  let padding = string.repeat("x", content.inline_bytes)
  let first_body = <<"# First title\n\n":utf8, padding:utf8>>
  let second_body = <<"# Second title\n\n":utf8, padding:utf8>>
  let seeded =
    fixture.batch(view, "seed_notes", [
      model.CreateDocument(
        "first",
        fixture.target(folder),
        "first.md",
        model.Inline(first_body),
        open,
      ),
      model.CreateDocument(
        "second",
        fixture.target(folder),
        "second.md",
        model.Inline(second_body),
        open,
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, ws.id, actor, seeded)
  let move =
    guard(current(), "move", [
      #("generation", json.int(folder.generation)),
      #("location_rev", json.int(folder.location_rev)),
    ])
  let response =
    request(http.Post, "/mcp")
    |> sim.json_body(
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("id", json.int(1)),
        #("method", json.string("tools/call")),
        #(
          "params",
          json.object([
            #("name", json.string("folder_move")),
            #(
              "arguments",
              json.object([
                #("workspace_id", json.string(ws.id)),
                #("from", json.string("Notes")),
                #("to", json.string("Archive")),
                #("sync", move),
              ]),
            ),
          ]),
        ),
      ]),
    )
    |> router.handle(services)
  assert response.status == 200
  assert string.contains(sim.read_body(response), "Archive")
  assert state.path_of(current(), folder.id) == Ok("Archive")
  let listed =
    request(
      http.Get,
      "/api/v1/workspaces/" <> ws.id <> "/docs?recursive=false&limit=3",
    )
    |> router.handle(services)
  assert listed.status == 200
  assert json.parse(
      sim.read_body(listed),
      decode.at(["folders"], decode.list(decode.at(["path"], decode.string))),
    )
    == Ok(["Archive"])
  let _ = body_reads(reads)
  let page = fn(detail) {
    request(
      http.Get,
      "/api/v1/workspaces/"
        <> ws.id
        <> "/docs?folder=Archive&recursive=false&limit=1"
        <> detail,
    )
    |> router.handle(services)
  }
  let first = page("")
  assert first.status == 200
  assert body_reads(reads) == []
  let detailed = page("&detail=true")
  assert detailed.status == 200
  let assert [chunk] = body_reads(reads)
  let reference = data.key("body", service.rev_of(first_body))
  assert string.ends_with(chunk, "/" <> reference)
  assert json.parse(
      sim.read_body(detailed),
      decode.at(["docs"], decode.list(decode.at(["title"], decode.string))),
    )
    == Ok(["First title"])
}

fn body_reads(inbox: Subject(String)) -> List(String) {
  case process.receive(inbox, 0) {
    Ok(at) -> [at, ..body_reads(inbox)]
    Error(_) -> []
  }
}
