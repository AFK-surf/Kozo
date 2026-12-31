import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/auth/context
import kozo/auth/problem
import kozo/auth/tokens
import kozo/doc/published
import kozo/doc_service_test as fixture
import kozo/http/router
import kozo/http/transport
import kozo/media/asset
import kozo/media/stage
import kozo/media_fixtures as fx
import kozo/mem_storage
import kozo/sim
import kozo/storage/port
import kozo/store/control
import kozo/store/model as account
import kozo/store/workspace_record
import kozo/support
import kozo/sync/content
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model
import kozo/sync/state
import kozo/transfer_test
import kozo/workspace/workspace

pub fn retained_original_is_downloadable_and_in_the_workspace_archive_test_() {
  #(
    atom.create("timeout"),
    20,
    retained_original_is_downloadable_and_in_the_workspace_archive,
  )
}

fn retained_original_is_downloadable_and_in_the_workspace_archive() {
  let services = support.services()
  let root = services.storage
  let ctx = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) = workspace.create_sync(ctx, "Archive", "new_archive")
  let assert Ok(actor) = context.sync_actor(ctx)
  let assert Ok(token) =
    tokens.create_once(ctx, "reader", [account.ScopeRead], None, "reader")
  let assert Ok(initial) = state.current(root, ws.id, actor, account.Member)
  let members_rev = state.members_rev(initial)
  let #(upload, hash, bytes) = stage_image(root, ws.id, actor, members_rev)

  let path = asset.path_of(hash, "png")
  let body = <<"![Image](":utf8, path:utf8, ")\r\n":utf8>>
  let audience = model.Audience(members_rev, 0)
  let id = "doc_retained"
  let commands = [
    model.Operation(
      "publish",
      [],
      model.PublishAsset(upload, hash, "png", None, audience),
    ),
    model.Operation(
      "create",
      [],
      model.CreateDocument(
        id,
        model.Target("", 0),
        "Note.md",
        model.Inline(body),
        audience,
      ),
    ),
  ]
  let published = commit(services, ws.id, actor, initial, "publish", commands)
  let assert Ok(note) = state.object(published, id)
  let deleted = [
    model.Operation("retain", [], model.RemoveAsset(hash, "png", True)),
    model.Operation(
      "trash",
      [],
      model.Delete(
        model.Target(id, note.generation),
        note.location_rev,
        note.content_rev,
        note.tree_rev,
        False,
      ),
    ),
  ]
  let _ = commit(services, ws.id, actor, published, "trash", deleted)

  let base = "/api/v1/workspaces/" <> ws.id
  let request = fn(method, path) {
    sim.request(method, path)
    |> sim.header("authorization", "Bearer " <> token.secret)
  }
  let listed = request(http.Get, base <> "/assets") |> router.handle(services)
  assert listed.status == 200
  assert json.parse(
      sim.read_body(listed),
      decode.at(["assets"], decode.list(decode.dynamic)),
    )
    == Ok([])

  let retained =
    request(http.Get, base <> "/assets/" <> hash <> ".png")
    |> router.handle(services)
  assert retained.status == 200
  assert sim.read_body_bits(retained) == bytes

  let whole =
    request(http.Post, base <> "/export/snapshot") |> router.handle(services)
  assert whole.status == 200
  let metadata = sim.read_body(whole)
  let assert Ok("workspace") =
    json.parse(metadata, decode.at(["scope"], decode.string))
  let assert Ok(True) =
    json.parse(metadata, decode.at(["includes_trash"], decode.bool))
  let assert Ok(url) = json.parse(metadata, decode.at(["url"], decode.string))
  let archive = request(http.Get, url) |> router.handle(services)
  assert archive.status == 200
  let assert Ok(files) =
    transfer_test.unpack(
      sim.read_body_bits(archive),
      transfer_test.fixture_limits,
    )
  assert list.key_find(files, path) == Ok(bytes)
  assert list.key_find(files, ".trash/" <> id <> ".md") == Ok(body)

  let single =
    request(http.Post, base <> "/export/snapshot")
    |> sim.json_body(json.object([#("object_id", json.string(id))]))
    |> router.handle(services)
  assert single.status == 404
}

pub fn export_keeps_migrated_broken_links_without_attaching_later_uploads_test() {
  let #(_, root) = mem_storage.new()
  let c = control.new(root)
  let actor = model.Actor("usr_TEST", account.all_scopes, fn() { Ok(Nil) })
  let ws =
    account.Workspace(
      fixture.ws_id,
      "Migrated",
      actor.user_id,
      1,
      [
        account.Membership(actor.user_id, account.Owner, 1),
      ],
      [],
    )
  let original = fx.decode(fx.png_37x21)
  let hash = stage.digest(original)
  let path = asset.path_of(hash, "png")
  let body = <<"![Missing image](":utf8, path:utf8, ")\r\n":utf8>>
  let id = "migrated_note"
  let at = account.workspace_path(ws.id)
  let assert Ok(_) = root.mkdir_p(".kozo/workspaces")
  let assert Ok(_) =
    root.write_atomic(at, <<json.to_string(account.workspace_to_json(ws)):utf8>>)
  let assert Ok(workspace_record.Migrating(origin)) =
    workspace_record.fence(c, ws)
  let assert Ok(prepared) =
    engine.prepare_migration(root, origin, stage.digest(body))
  let assert Ok(with_doc) =
    engine.import_items(prepared, [
      model.ImportDocument(id, "", "Note.md", body, 1),
    ])
  let assert Ok(candidate) = engine.finish_migration(with_doc)
  let checked = engine.prepared_view(candidate)
  let assert Ok(location) =
    workspace_record.verify_candidate(c, origin, checked.location)
  let assert Ok(view) = engine.activate_migration(root, origin, location)
  assert state.document_missing_asset(view, id, hash, "png") == Ok(True)

  let originals = context.workspace_storage(root, ws.id)
  let allow = fn() { Ok(Nil) }
  let unpack = fn(view, destination, document) {
    let assert Ok(source) =
      published.export_zip(view, originals, root, destination, document, allow)
    let assert Ok(bytes) = source.read(0, source.size)
    let assert Ok(entries) =
      transfer_test.unpack(bytes, transfer_test.fixture_limits)
    assert list.key_find(entries, "Note.md") == Ok(body)
    assert list.key_find(entries, path) == Error(Nil)
  }
  unpack(view, "workspace.zip", None)

  let #(upload, _, _) = stage_image(root, ws.id, actor, state.members_rev(view))
  let published =
    fixture.submit(root, actor, view, "new_attachment", [
      model.PublishAsset(upload, hash, "png", None, fixture.audience(view, 0)),
    ])
  let assert Ok(_) = state.asset(published, hash, "png")
  assert state.document_references_asset(published, id, hash, "png")
    == Ok(False)
  unpack(published, "note.zip", Some(id))
}

pub fn workspace_archive_reads_pinned_pages_and_aborts_on_revocation_test_() {
  #(
    atom.create("timeout"),
    30,
    workspace_archive_reads_pinned_pages_and_aborts_on_revocation,
  )
}

fn workspace_archive_reads_pinned_pages_and_aborts_on_revocation() {
  let services = support.services()
  let root = services.storage
  let owner = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) =
    workspace.create_sync(owner, "Pinned Archive", "pinned_archive")
  let assert Ok(actor) = context.sync_actor(owner)
  let assert Ok(token) =
    tokens.create_once(
      owner,
      "archive",
      [account.ScopeRead],
      None,
      "archive_reader",
    )
  let reader =
    context.AuthContext(
      ..owner,
      via: context.PersonalToken(token.token),
      token_scopes: [account.ScopeRead],
    )
  let assert Ok(reader) = context.sync_actor(reader)
  let assert Ok(base) = state.current(root, ws.id, actor, account.Member)
  let visible = fixture.audience(base, 0)
  let folder = model.Target("folder", 1)
  let large = string.repeat("z", 21 * content.chunk_bytes)
  let documents =
    list.map(support.seq(1, 101), fn(n) {
      let id = "note_" <> string.pad_start(int.to_string(n), 3, "0")
      let subject = "# 原始记录 " <> int.to_string(n) <> "\r\n"
      let bytes = case n {
        101 -> <<subject:utf8, large:utf8>>
        _ -> <<239, 187, 191, subject:utf8, "\r\n原件\r\n":utf8>>
      }
      #(id, bytes)
    })
  let commands =
    list.map(documents, fn(doc) {
      let #(id, body) = doc
      model.Operation(
        id,
        [],
        model.CreateDocument(
          id,
          folder,
          id <> ".md",
          model.Inline(body),
          visible,
        ),
      )
    })
  let pinned =
    commit(services, ws.id, actor, base, "seed_archive", [
      model.Operation(
        "parent",
        [],
        model.CreateFolder("parent", fixture.workspace_root, "Notes", visible),
      ),
      model.Operation(
        "folder",
        [],
        model.CreateFolder(
          "folder",
          model.Target("parent", 1),
          "Same folder",
          visible,
        ),
      ),
      ..commands
    ])
  let assert Ok(first) = state.object(pinned, "note_001")
  let _ =
    commit(services, ws.id, actor, pinned, "edit_after_pin", [
      model.Operation(
        "edit_new",
        [],
        model.Write(
          fixture.target(first),
          first.content_rev,
          model.Inline(<<"Later change\n">>),
          visible,
        ),
      ),
    ])
  let pin = state.cursor(pinned)
  let authorize = fn() {
    let result = published.authorize_cursor(root, ws.id, reader, pin)
    case result {
      Ok(_) -> Ok(Nil)
      Error(error) -> Error(error)
    }
  }
  let chunks = process.new_subject()
  let storage = pinned.storage
  let pinned =
    state.View(
      ..pinned,
      storage: port.Storage(..storage, read_all: fn(at) {
        case string.starts_with(at, "body/") {
          True -> process.send(chunks, Nil)
          False -> Nil
        }
        storage.read_all(at)
      }),
    )
  let originals = context.workspace_storage(root, ws.id)
  let assert Ok(source) =
    published.export_zip(pinned, originals, root, "fixed.zip", None, authorize)
  let assert Ok(archive) = source.read(0, source.size)
  let assert Ok(entries) =
    transfer_test.unpack(archive, transfer_test.fixture_limits)
  let bodies =
    list.filter(entries, fn(entry) { string.ends_with(entry.0, ".md") })
  assert list.length(bodies) == list.length(documents)
  list.each(documents, fn(doc) {
    let #(id, bytes) = doc
    assert list.key_find(bodies, "Notes/Same folder/" <> id <> ".md")
      == Ok(bytes)
  })
  let assert Ok(last) = list.key_find(documents, "note_101")
  let expected =
    { bit_array.byte_size(last) + content.chunk_bytes - 1 }
    / content.chunk_bytes
  assert count_reads(chunks, 0) == expected

  let halted = process.new_subject()
  let assert Ok(first_bytes) = list.key_find(documents, "note_001")
  let output =
    port.Storage(..root, open_temp_write: fn(directory) {
      case root.open_temp_write(directory) {
        Error(error) -> Error(error)
        Ok(handle) ->
          Ok(
            port.WriteHandle(..handle, write: fn(bytes) {
              case handle.write(bytes) {
                Ok(Nil) if bytes == first_bytes -> {
                  let assert Ok(Nil) = tokens.revoke(owner, token.token.id)
                  process.send(halted, Nil)
                  Ok(Nil)
                }
                result -> result
              }
            }),
          )
      }
    })
  let assert Error(problem.Forbidden(_)) =
    published.export_zip(
      pinned,
      originals,
      output,
      "revoked.zip",
      None,
      authorize,
    )
  assert process.receive(halted, 0) == Ok(Nil)
  assert root.stat("revoked.zip") == Error(port.NotFound)
}

fn count_reads(inbox: Subject(Nil), count: Int) -> Int {
  case process.receive(inbox, 0) {
    Ok(Nil) -> count_reads(inbox, count + 1)
    Error(_) -> count
  }
}

pub fn removed_asset_can_be_downloaded_at_its_pull_cursor_until_revoked_test_() {
  #(
    atom.create("timeout"),
    20,
    removed_asset_can_be_downloaded_at_its_pull_cursor_until_revoked,
  )
}

fn removed_asset_can_be_downloaded_at_its_pull_cursor_until_revoked() {
  let services = support.services()
  let root = services.storage
  let ctx = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) = workspace.create_sync(ctx, "Assets", "new_assets")
  let assert Ok(actor) = context.sync_actor(ctx)
  let assert Ok(token) =
    tokens.create_once(ctx, "reader", [account.ScopeRead], None, "reader")
  let assert Ok(initial) = state.current(root, ws.id, actor, account.Member)
  let members = state.members_rev(initial)
  let #(upload, hash, bytes) = stage_image(root, ws.id, actor, members)
  let published =
    commit(services, ws.id, actor, initial, "publish", [
      model.Operation(
        "add",
        [],
        model.PublishAsset(
          upload,
          hash,
          "png",
          None,
          model.Audience(members, 0),
        ),
      ),
    ])
  let base = "/api/v1/workspaces/" <> ws.id
  let path = base <> "/assets/" <> hash <> ".png"
  let request = fn(method, path) {
    sim.request(method, path)
    |> sim.header("authorization", "Bearer " <> token.secret)
  }
  let info =
    request(http.Get, base <> "/assets/" <> hash <> "/info")
    |> router.handle(services)
  assert info.status == 200
  let info = sim.read_body(info)
  assert json.parse(info, decode.at(["width"], decode.int)) == Ok(37)
  assert json.parse(info, decode.at(["height"], decode.int)) == Ok(21)

  let _ =
    commit(services, ws.id, actor, published, "remove", [
      model.Operation("remove", [], model.RemoveAsset(hash, "png", False)),
    ])
  let now = request(http.Get, path) |> router.handle(services)
  assert now.status == 404
  let partial = request(http.Get, path <> "?epoch=") |> router.handle(services)
  assert partial.status == 400

  let start = state.cursor(initial)
  let pull =
    request(http.Post, base <> "/sync/pull")
    |> sim.json_body(
      json.object([
        #("epoch", json.string(start.epoch)),
        #("after", json.int(start.seq)),
        #("commit_id", json.string(start.commit_id)),
      ]),
    )
    |> router.handle(services)
  assert pull.status == 200
  let changes = decode.at(["changes"], decode.list(decode.dynamic))
  let assert Ok([[added], [removed]]) =
    json.parse(
      sim.read_body(pull),
      decode.at(["commits"], decode.list(changes)),
    )
  let assert Ok("asset_removed") =
    decode.run(removed, decode.at(["kind"], decode.string))
  assert decode.run(added, decode.at(["width"], decode.int)) == Ok(37)
  assert decode.run(added, decode.at(["height"], decode.int)) == Ok(21)
  let assert Ok(url) = decode.run(added, decode.at(["url"], decode.string))
  let at = state.cursor(published)
  let prefix =
    path
    <> "?epoch="
    <> at.epoch
    <> "&seq="
    <> int.to_string(at.seq)
    <> "&commit_id="
  assert url == prefix <> at.commit_id
  let forged = request(http.Get, prefix <> "wrong") |> router.handle(services)
  assert forged.status == 409

  let snapshot =
    request(http.Post, base <> "/sync/snapshot")
    |> sim.json_body(json.object([#("snapshot", head.cursor_json(at))]))
    |> router.handle(services)
  assert snapshot.status == 200
  let assert Ok([snapshot_url]) =
    json.parse(
      sim.read_body(snapshot),
      decode.at(
        [
          "entries",
        ],
        decode.list(decode.at(["url"], decode.string)),
      ),
    )
  assert snapshot_url == url

  let original = request(http.Get, url) |> router.handle(services)
  assert original.status == 200
  assert sim.read_body_bits(original) == bytes

  let partial =
    request(http.Get, url)
    |> sim.header("range", "bytes=0-5")
    |> router.handle(services)
  assert partial.status == 206
  let assert transport.Pieces(size: 6, read:) = partial.body
  let assert Ok(first_piece) = bit_array.slice(bytes, 0, 3)
  assert read(0, 3) == Ok(first_piece)
  let assert Ok(_) = tokens.revoke(ctx, token.token.id)
  assert read(3, 3) == Error(Nil)
}

fn stage_image(
  root: port.Storage,
  workspace_id: String,
  actor: model.Actor,
  members_rev: Int,
) {
  let assert Ok(scope) = stage.make(root, workspace_id, actor.user_id)
  let upload = "6285128ef4c54e8eb26751cb2a250401"
  let bytes = fx.decode(fx.png_37x21)
  let hash = stage.digest(bytes)
  let size = bit_array.byte_size(bytes)
  let allow = fn(_) { Ok(Nil) }
  let plan =
    stage.Plan(stage.Asset, hash, size, stage.Audience(members_rev, None))
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let assert Ok(_) =
    stage.put_part(
      scope,
      upload,
      0,
      fn(_) { Ok(transport.Chunk(bytes, transport.no_body())) },
      allow,
    )
  let assert Ok(_) = stage.seal(scope, upload, allow)
  #(upload, hash, bytes)
}

pub fn published_history_keeps_identity_across_rename_and_rotation_test_() {
  #(
    atom.create("timeout"),
    25,
    published_history_keeps_identity_across_rename_and_rotation,
  )
}

fn published_history_keeps_identity_across_rename_and_rotation() {
  let services = support.services()
  let root = services.storage
  let ctx = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok(ws) = workspace.create_sync(ctx, "History", "new_history")
  let assert Ok(actor) = context.sync_actor(ctx)
  let assert Ok(token) =
    tokens.create_once(
      ctx,
      "history-reader",
      [account.ScopeRead],
      None,
      "history-reader",
    )
  let assert Ok(initial) = state.current(root, ws.id, actor, account.Member)
  let parent = model.Target("", 0)
  let audience = model.Audience(state.members_rev(initial), 0)
  let original = "First draft\r\n"
  let revised = "Revised after moving\n"
  let replacement = "Separate draft at the old path\n"
  let created =
    commit(services, ws.id, actor, initial, "create", [
      model.Operation(
        "create_original",
        [],
        model.CreateDocument(
          "doc_original",
          parent,
          "Note.md",
          model.Inline(<<original:utf8>>),
          audience,
        ),
      ),
    ])
  let assert Ok(origin) = state.object(created, "doc_original")
  let target = model.Target(origin.id, origin.generation)
  let moved =
    commit(services, ws.id, actor, created, "move", [
      model.Operation(
        "rename_original",
        [],
        model.Move(target, origin.location_rev, parent, "Renamed.md", audience),
      ),
      model.Operation(
        "replace_at_old_path",
        [],
        model.CreateDocument(
          "doc_replacement",
          parent,
          "Note.md",
          model.Inline(<<replacement:utf8>>),
          audience,
        ),
      ),
    ])
  let replica = "private_device_identifier"
  let commands = [
    model.Operation(
      "revise_original",
      [],
      model.Write(
        target,
        origin.content_rev,
        model.Inline(<<revised:utf8>>),
        audience,
      ),
    ),
  ]
  let batch =
    model.Batch(
      model.Replica(replica, 1),
      engine.digest(commands),
      state.cursor(moved),
      0,
      commands,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(root, ws.id, actor, batch)
  let assert Ok(before_rotation) =
    state.current(root, ws.id, actor, account.Member)
  let assert Ok(latest) = state.object(before_rotation, target.id)
  let base = "/api/v1/workspaces/" <> ws.id
  let request = fn(method, path) {
    sim.request(method, path)
    |> sim.header("authorization", "Bearer " <> token.secret)
  }
  let history = fn(generation) {
    request(http.Post, base <> "/sync/snapshot")
    |> sim.json_body(
      json.object([
        #("limit", json.int(1)),
        #(
          "history",
          json.object([
            #("object_id", json.string(target.id)),
            #("generation", json.int(generation)),
          ]),
        ),
      ]),
    )
    |> router.handle(services)
  }
  let first = history(target.generation)
  assert first.status == 200
  let first = sim.read_body(first)
  let assert Ok("document_history") =
    json.parse(first, decode.at(["kind"], decode.string))
  let assert Ok(id) = json.parse(first, decode.at(["object_id"], decode.string))
  assert id == target.id
  let assert Ok(pin) =
    json.parse(first, decode.at(["snapshot"], head.cursor_decoder()))
  assert pin == state.cursor(before_rotation)
  let assert Ok(next_before) =
    json.parse(first, decode.at(["next_before"], decode.int))
  assert next_before == latest.content_rev
  let versions = decode.at(["versions"], decode.list(decode.dynamic))
  let assert Ok([version]) = json.parse(first, versions)
  assert decode.run(version, decode.at(["content_rev"], decode.int))
    == Ok(latest.content_rev)
  assert decode.run(version, decode.at(["author_id"], decode.string))
    == Ok(actor.user_id)
  let assert Ok(label) =
    decode.run(version, decode.at(["device_label"], decode.string))
  assert label != "" && string.length(label) < string.length(replica)
  assert !string.contains(first, replica)

  let assert Ok(after_rotation) =
    engine.rotate(root, ws.id, state.cursor(before_rotation))
  assert state.cursor(after_rotation).epoch
    != state.cursor(before_rotation).epoch
  let assert Ok(renamed) = state.at_path(after_rotation, "Renamed.md")
  let assert Ok(old_path) = state.at_path(after_rotation, "Note.md")
  assert renamed.id == target.id && old_path.id == "doc_replacement"
  assert state.body(after_rotation, old_path.id) == Ok(<<replacement:utf8>>)
  let next =
    request(http.Post, base <> "/sync/snapshot")
    |> sim.json_body(
      json.object([
        #("limit", json.int(1)),
        #("snapshot", head.cursor_json(pin)),
        #(
          "history",
          json.object([
            #("object_id", json.string(target.id)),
            #("generation", json.int(target.generation)),
            #("before", json.int(next_before)),
          ]),
        ),
      ]),
    )
    |> router.handle(services)
  assert next.status == 200
  let next = sim.read_body(next)
  let assert Ok("document_history") =
    json.parse(next, decode.at(["kind"], decode.string))
  assert json.parse(next, decode.at(["snapshot"], head.cursor_decoder()))
    == Ok(pin)
  assert json.parse(
      next,
      decode.at(["next_before"], decode.optional(decode.int)),
    )
    == Ok(None)
  let assert Ok([version]) = json.parse(next, versions)
  assert decode.run(version, decode.at(["content_rev"], decode.int))
    == Ok(origin.content_rev)
  assert decode.run(version, decode.at(["updated_at"], decode.int))
    == Ok(origin.updated_at)
  let assert Ok(url) =
    decode.run(version, decode.at(["body", "url"], decode.string))

  let old_body = request(http.Get, url) |> router.handle(services)
  assert old_body.status == 200
  assert sim.read_body_bits(old_body) == <<original:utf8>>
  let assert transport.Pieces(read:, ..) = old_body.body
  let trashed =
    commit(services, ws.id, actor, after_rotation, "delete", [
      model.Operation(
        "trash_original",
        [],
        model.Delete(
          target,
          latest.location_rev,
          latest.content_rev,
          latest.tree_rev,
          False,
        ),
      ),
    ])
  let assert Ok(deleted) = state.object(trashed, target.id)
  let restored =
    commit(services, ws.id, actor, trashed, "restore", [
      model.Operation(
        "restore_original",
        [],
        model.Restore(
          target,
          parent,
          renamed.name,
          model.Audience(state.members_rev(trashed), deleted.share_rev),
        ),
      ),
    ])
  let assert Ok(restored_note) = state.object(restored, target.id)
  assert restored_note.generation == target.generation + 1
  assert history(target.generation).status == 404
  let restored_history = history(restored_note.generation)
  assert restored_history.status == 200
  let assert Ok([version]) =
    json.parse(sim.read_body(restored_history), versions)
  assert decode.run(version, decode.at(["content_rev"], decode.int))
    == Ok(latest.content_rev)

  let assert Ok(_) = tokens.revoke(ctx, token.token.id)
  let denied = history(restored_note.generation)
  assert denied.status == 401
  assert read(0, 3) == Error(Nil)
}

fn commit(
  services: context.Services,
  workspace_id: String,
  actor: model.Actor,
  view: state.View,
  key: String,
  commands: List(model.Operation),
) -> state.View {
  let batch =
    model.Batch(
      model.Idempotent(key),
      engine.digest(commands),
      state.cursor(view),
      0,
      commands,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(services.storage, workspace_id, actor, batch)
  let assert Ok(view) =
    state.current(services.storage, workspace_id, actor, account.Member)
  view
}
