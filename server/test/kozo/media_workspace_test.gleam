import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/auth/context
import kozo/auth/problem
import kozo/auth/tokens
import kozo/doc/published as published_docs
import kozo/http/mist_adapter
import kozo/http/router
import kozo/http/transport
import kozo/media/asset
import kozo/media/importer
import kozo/media/stage
import kozo/media_fixtures as fx
import kozo/mem_storage
import kozo/sim
import kozo/storage/local_fs
import kozo/storage/port
import kozo/store/model as account
import kozo/support
import kozo/sync/engine
import kozo/sync/inventory
import kozo/sync/model
import kozo/sync/reachability
import kozo/sync/state
import kozo/transfer_test
import kozo/workspace/workspace
import mist

@external(erlang, "kozo_test_ffi", "tmp_dir")
fn tmp_dir() -> String

pub fn attachment_and_body_appear_on_the_same_durable_head_test() {
  let directory = tmp_dir()
  let assert Ok(root) = local_fs.open(directory)
  let workspace_id = "ws_media"
  let author = "usr_author"
  let workspace =
    account.Workspace(
      workspace_id,
      "Media",
      author,
      1,
      [account.Membership(author, account.Owner, 1)],
      [],
    )
  let actor = model.Actor(author, account.all_scopes, fn() { Ok(Nil) })
  let assert Ok(initial) = engine.initialize(root, workspace)
  let members_rev = state.members_rev(initial)
  let authorize = fn(audience: stage.Audience) {
    case state.current(root, workspace_id, actor, account.Member) {
      Ok(view) ->
        state.check_audience(view, audience.members_rev, audience.target)
      Error(error) -> Error(error)
    }
  }
  let png = fx.decode(fx.png_37x21)
  let hash = stage.digest(png)
  let size = bit_array.byte_size(png)
  let upload = "0123456789abcdef0123456789abcdef"
  let assert Ok(scope) = stage.make(root, workspace_id, author)
  let assert Ok(_) =
    stage.start(
      scope,
      upload,
      stage.Plan(stage.Asset, hash, size, stage.Audience(members_rev, None)),
      size,
      authorize,
    )
  let reader = fn(_) { Ok(transport.Chunk(png, transport.no_body())) }
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader, authorize)
  let assert Ok(_) = stage.seal(scope, upload, authorize)
  let assert Error(problem.Missing(_)) = state.asset(initial, hash, "png")
  let document_id = "doc_media"
  let path = asset.path_of(hash, "png")
  let body = <<"# Tested\r\n\r\n![Image](":utf8, path:utf8, ")\r\n":utf8>>
  let visible = model.Audience(members_rev, 0)
  let commands = [
    model.Operation(
      "op_asset",
      [],
      model.PublishAsset(upload, hash, "png", None, visible),
    ),
    model.Operation(
      "op_doc",
      [model.Earlier("op_asset")],
      model.CreateDocument(
        document_id,
        model.Target("", 0),
        "Media.md",
        model.Inline(body),
        visible,
      ),
    ),
  ]
  let batch =
    model.Batch(
      model.Replica("device", 1),
      engine.digest(commands),
      state.cursor(initial),
      0,
      commands,
    )
  // A failed read of the sealed original must leave this batch retryable.
  let payload =
    account.workspace_files(workspace_id)
    <> "/"
    <> stage.payload_path(hash, "png")
  let unavailable =
    port.Storage(..root, stat: fn(path) {
      case path == payload {
        True -> Error(port.IoError("temporary outage"))
        False -> root.stat(path)
      }
    })
  assert engine.push(unavailable, workspace_id, actor, batch)
    == Error(problem.Unavailable("temporary outage"))
  let query = model.Query(batch.key, batch.digest, batch.base, batch.consumed)
  assert engine.status(root, workspace_id, actor, query) == Ok(model.Unknown)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as receipt) =
    engine.push(root, workspace_id, actor, batch)
  let assert Ok(reopened) = local_fs.open(directory)
  assert engine.push(reopened, workspace_id, actor, batch) == Ok(receipt)
  let assert Ok(published) =
    state.current(reopened, workspace_id, actor, account.Member)
  assert state.cursor(published) == receipt.cursor
  assert state.body(published, document_id) == Ok(body)
  let assert Ok(found) = state.asset(published, hash, "png")
  assert #(found.width, found.height) == #(Some(37), Some(21))
  let storage = port.scoped(reopened, "workspaces/" <> workspace_id)
  assert storage.read_all(found.payload_path) == Ok(png)
}

pub fn a_named_extension_publishes_the_detected_original_test() {
  let #(_, root) = mem_storage.new()
  let workspace_id = "ws_media"
  let author = "usr_author"
  let workspace =
    account.Workspace(
      workspace_id,
      "Media",
      author,
      1,
      [account.Membership(author, account.Owner, 1)],
      [],
    )
  let actor = model.Actor(author, account.all_scopes, fn() { Ok(Nil) })
  let assert Ok(initial) = engine.initialize(root, workspace)
  let members_rev = state.members_rev(initial)
  let allow = fn(_) { Ok(Nil) }
  let bytes = fx.decode(fx.webp_lossy_33x17)
  let hash = stage.digest(bytes)
  let size = bit_array.byte_size(bytes)
  let upload = "0123456789abcdef0123456789abcdef"
  let assert Ok(scope) = stage.make(root, workspace_id, author)
  let plan =
    stage.Plan(stage.Asset, hash, size, stage.Audience(members_rev, None))
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let reader = fn(_) { Ok(transport.Chunk(bytes, transport.no_body())) }
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader, allow)
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let visible = model.Audience(members_rev, 0)
  // One original under the name it came with, and under its detected one.
  let publish = fn(id, ext) {
    model.Operation(
      id,
      [],
      model.PublishAsset(upload, hash, ext, None, visible),
    )
  }
  let body = <<
    "![A]":utf8,
    "(":utf8,
    asset.path_of(hash, "jpg"):utf8,
    ")":utf8,
  >>
  let commands = [
    publish("op_named", "jpg"),
    publish("op_detected", "webp"),
    model.Operation(
      "op_doc",
      [model.Earlier("op_named")],
      model.CreateDocument(
        "doc_media",
        model.Target("", 0),
        "Media.md",
        model.Inline(body),
        visible,
      ),
    ),
  ]
  let batch =
    model.Batch(
      model.Replica("device", 1),
      engine.digest(commands),
      state.cursor(initial),
      0,
      commands,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(root, workspace_id, actor, batch)
  let assert Ok(published) =
    state.current(root, workspace_id, actor, account.Member)
  let assert Ok(named) = state.asset(published, hash, "jpg")
  assert named.payload_path == stage.payload_path(hash, "webp")
  assert #(named.mime, named.width) == #("image/webp", Some(33))
  let assert Ok(detected) = state.asset(published, hash, "webp")
  assert detected.payload_path == named.payload_path
  let storage = port.scoped(root, "workspaces/" <> workspace_id)
  assert storage.read_all(named.payload_path) == Ok(bytes)
  assert reachability.verify(published) == Ok(Nil)
  // An extension that names no media stays refused.
  assert stage.resolve_asset(scope, upload, hash, "html")
    == Error(stage.Conflict)
}

pub fn retained_original_rejects_a_new_document_reference_test() {
  let #(root, actor, removed, _, markdown) = retained_original()
  let visible = model.Audience(state.members_rev(removed), 0)
  let workspace_id = state.workspace(removed).id
  let extra =
    model.CreateDocument(
      "doc_new",
      model.Target("", 0),
      "New.md",
      model.Inline(markdown),
      visible,
    )
  let added =
    engine.push(
      root,
      workspace_id,
      actor,
      batch("new", removed, [model.Operation("new_ref", [], extra)]),
    )
  let assert Error(problem.PreconditionRequired("missing_objects")) = added
}

fn retained_original() {
  let #(_, root) = mem_storage.new()
  let workspace_id = "ws_refs"
  let author = "usr_author"
  let workspace =
    account.Workspace(
      workspace_id,
      "References",
      author,
      1,
      [account.Membership(author, account.Owner, 1)],
      [],
    )
  let actor = model.Actor(author, account.all_scopes, fn() { Ok(Nil) })
  let assert Ok(initial) = engine.initialize(root, workspace)
  let visible = model.Audience(state.members_rev(initial), 0)
  let bytes = fx.decode(fx.png_37x21)
  let hash = stage.digest(bytes)
  let size = bit_array.byte_size(bytes)
  let upload = "fedcba9876543210fedcba9876543210"
  let allow = fn(_) { Ok(Nil) }
  let assert Ok(scope) = stage.make(root, workspace_id, author)
  let plan =
    stage.Plan(
      stage.Asset,
      hash,
      size,
      stage.Audience(visible.members_rev, None),
    )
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
  let markdown = <<
    "![Asset](":utf8,
    asset.path_of(hash, "png"):utf8,
    ")\n":utf8,
  >>
  let document_id = "doc_refs"
  let commands = [
    model.Operation(
      "asset",
      [],
      model.PublishAsset(upload, hash, "png", None, visible),
    ),
    model.Operation(
      "note",
      [],
      model.CreateDocument(
        document_id,
        model.Target("", 0),
        "Ref.md",
        model.Inline(markdown),
        visible,
      ),
    ),
  ]
  let rejected =
    list.append(commands, [
      model.Operation("delete", [], model.RemoveAsset(hash, "png", False)),
    ])
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(root, workspace_id, actor, batch("reject", initial, rejected))
  let assert Ok(current) =
    state.current(root, workspace_id, actor, account.Member)
  let assert Error(problem.Missing(_)) = state.asset(current, hash, "png")
  let assert Error(problem.Missing(_)) = state.object(current, document_id)

  let accepted =
    list.map(commands, fn(operation) {
      model.Operation(..operation, op_id: "accepted_" <> operation.op_id)
    })
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(root, workspace_id, actor, batch("accept", current, accepted))
  let assert Ok(saved) =
    state.current(root, workspace_id, actor, account.Member)
  let force = [
    model.Operation("force", [], model.RemoveAsset(hash, "png", True)),
  ]
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(root, workspace_id, actor, batch("force", saved, force))
  let assert Ok(removed) =
    state.current(root, workspace_id, actor, account.Member)
  let assert Ok(model.Page(items: [original], ..)) =
    state.assets(saved, None, 20)
  assert state.assets(removed, None, 20) == Ok(model.Page([], None))
  let assert Error(problem.Missing(_)) = state.asset_by_hash(removed, hash)
  let assert Error(problem.Missing(_)) = state.asset(removed, hash, "jpeg")
  let assert Ok(retained) = state.asset(removed, hash, "png")
  assert retained == original
  assert state.retained_assets(removed, None, 20)
    == Ok(model.Page([retained], None))
  let scoped = port.scoped(root, "workspaces/" <> workspace_id)
  let reply =
    asset.serve_published(
      scoped,
      retained.payload_path,
      hash,
      "png",
      None,
      None,
    )
  let assert asset.Stored(read:, size:) = reply.body
  assert read(0, size) == Ok(bytes)

  #(root, actor, removed, original, markdown)
}

pub fn last_reference_releases_a_retained_asset_test() {
  let #(root, actor, removed, original, markdown) = retained_original()
  let hash = original.sha256
  let document_id = "doc_refs"
  let workspace_id = state.workspace(removed).id
  let visible = model.Audience(state.members_rev(removed), 0)
  let rewrite = fn(view, key, body) {
    let assert Ok(item) = state.object(view, document_id)
    let write =
      model.Write(
        model.Target(document_id, item.generation),
        item.content_rev,
        model.Inline(body),
        visible,
      )
    let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
      engine.push(
        root,
        workspace_id,
        actor,
        batch(key, view, [model.Operation(key, [], write)]),
      )
    let assert Ok(next) =
      state.current(root, workspace_id, actor, account.Member)
    next
  }
  let kept = rewrite(removed, "keep", <<"edited ":utf8, markdown:bits>>)
  assert state.asset(kept, hash, "png") == Ok(original)
  let released = rewrite(kept, "release", <<"plain">>)
  assert state.retained_assets(released, None, 20) == Ok(model.Page([], None))
  let assert Error(problem.Missing(_)) = state.asset(released, hash, "png")
  let assert Ok(page) = state.changes(released, None, 20)
  assert list.contains(page.changes.items, model.AssetRemoved(hash, "png"))
  assert inventory.read(released) == Ok(Some(inventory.Inventory(1, 0, 0, 5)))
}

fn stage_original(
  scope: stage.Scope,
  upload_id: String,
  kind: stage.Kind,
  bytes: BitArray,
  members_rev: Int,
  authorize: stage.Authorize,
) -> Nil {
  let size = bit_array.byte_size(bytes)
  let plan =
    stage.Plan(
      kind,
      stage.digest(bytes),
      size,
      stage.Audience(members_rev, None),
    )
  let assert Ok(_) = stage.start(scope, upload_id, plan, size, authorize)
  let assert Ok(_) =
    stage.put_part(
      scope,
      upload_id,
      0,
      fn(_) { Ok(transport.Chunk(bytes, transport.no_body())) },
      authorize,
    )
  let assert Ok(_) = stage.seal(scope, upload_id, authorize)
  Nil
}

fn batch(
  key: String,
  view: state.View,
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

pub fn a_paged_zip_import_publishes_only_with_its_batch_receipt_test() {
  let #(_, root) = mem_storage.new()
  let workspace_id = "ws_archive"
  let author = "usr_author"
  let actor = model.Actor(author, account.all_scopes, fn() { Ok(Nil) })
  let workspace =
    account.Workspace(
      workspace_id,
      "Archive",
      author,
      1,
      [account.Membership(author, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(root, workspace)
  let visible = model.Audience(state.members_rev(initial), 0)
  let allow = fn(_) { Ok(Nil) }
  let upload = "aaa9876543210fedcba9876543210bbb"
  let assert Ok(scope) = stage.make(root, workspace_id, author)
  let raw = <<"# 原稿\r\n\r\nkeep & preserve\r\n":utf8>>
  let png = fx.decode(fx.png_37x21)
  let hash = stage.digest(png)
  let link_tail =
    "\r\n\r\n`![示例](./image.png)` ![Remote](https://example.com/image.png) ![Missing](missing.png)\r\n"
  let linked = <<"![图](./image.png \"原图\")":utf8, link_tail:utf8>>
  let deleted_asset = fx.decode(fx.jpeg_301x127)
  let deleted_hash = stage.digest(deleted_asset)
  let deleted_path = asset.path_of(deleted_hash, "jpg")
  let deleted_raw = <<
    "# Deleted\r\n\r\n![Only in trash](":utf8,
    deleted_path:utf8,
    ")\r\n":utf8,
  >>
  let notes =
    int.range(from: 0, to: 66, with: [], run: fn(notes, i) {
      [#("paper-" <> int.to_string(i) <> ".md", raw), ..notes]
    })
    |> list.reverse
  let assert Ok(bytes) =
    transfer_test.fixture_zip(
      list.append(notes, [
        #("linked.md", linked),
        #("image.png", png),
        #("empty/", <<>>),
        #(".trash/lost.md", deleted_raw),
        #(deleted_path, deleted_asset),
      ]),
    )
  let size = bit_array.byte_size(bytes)
  stage_original(scope, upload, stage.Zip, bytes, visible.members_rev, allow)
  let assert Ok(manifest) =
    importer.prepare_recovery(
      scope,
      upload,
      "workspace.zip",
      8192,
      65_536,
      allow,
    )
  let ref = importer.reference(manifest)
  let import_command =
    model.ImportManifest(
      upload,
      ref.key,
      ref.sha256,
      model.Target("", 0),
      visible,
    )
  let rejected =
    batch("zip_rejected", initial, [
      model.Operation("try_zip", [], import_command),
      model.Operation(
        "missing_delete",
        [],
        model.Delete(model.Target("missing", 1), 0, 0, 0, False),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(root, workspace_id, actor, rejected)
  let assert Ok(current) =
    state.current(root, workspace_id, actor, account.Member)
  let assert Error(problem.Missing(_)) = state.at_path(current, "paper-0.md")
  let assert Error(problem.Missing(_)) = state.asset(current, hash, "png")
  let assert Ok(source) = stage.original(scope, upload, stage.Zip)
  assert source.read(0, size) == Ok(bytes)

  let accepted =
    batch("zip_accepted", current, [
      model.Operation("import_zip", [], import_command),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as receipt) =
    engine.push(root, workspace_id, actor, accepted)
  assert engine.push(root, workspace_id, actor, accepted) == Ok(receipt)
  let assert Ok(published) =
    state.current(root, workspace_id, actor, account.Member)
  assert state.cursor(published) == receipt.cursor
  let duplicate =
    batch("zip_duplicate", published, [
      model.Operation("duplicate_import", [], import_command),
    ])
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(root, workspace_id, actor, duplicate)
  let assert Ok(note) = state.at_path(published, "paper-65.md")
  assert state.body(published, note.id) == Ok(raw)
  let assert Ok(linked) = state.at_path(published, "linked.md")
  assert state.body(published, linked.id)
    == Ok(<<
      "![图](":utf8,
      asset.path_of(hash, "png"):utf8,
      " \"原图\")":utf8,
      link_tail:utf8,
    >>)
  let assert Ok(model.Object(kind: model.Folder, ..)) =
    state.at_path(published, "empty")
  let assert Ok(model.Page(items: [deleted], ..)) =
    state.trash(published, None, 10)
  assert deleted.name == ""
  assert state.body(published, deleted.id) == Ok(deleted_raw)
  let remove = [
    model.Operation(
      "remove_only_referenced_in_trash",
      [],
      model.RemoveAsset(deleted_hash, "jpg", False),
    ),
  ]
  let assert Ok(model.Receipt(
    decision: model.Rejected("asset is still referenced"),
    ..,
  )) =
    engine.push(
      root,
      workspace_id,
      actor,
      batch("keep_recovery_asset", published, remove),
    )
  let assert Ok(found) = state.asset(published, hash, "png")
  assert #(found.width, found.height) == #(Some(37), Some(21))
  let scoped = port.scoped(root, "workspaces/" <> workspace_id)
  assert scoped.read_all(found.payload_path) == Ok(png)
  let assert Ok(recovery_asset) = state.asset(published, deleted_hash, "jpg")
  assert #(recovery_asset.width, recovery_asset.height)
    == #(Some(301), Some(127))
  assert scoped.read_all(recovery_asset.payload_path) == Ok(deleted_asset)

  let output = stage.export_storage(scope)
  let authorize_export = fn() { Ok(Nil) }
  let assert Ok(selected) =
    published_docs.export_zip(
      published,
      scoped,
      output,
      "selection.zip",
      Some(linked.id),
      authorize_export,
    )
  let assert Ok(selected_bytes) = selected.read(0, selected.size)
  let assert Ok(selected_files) =
    transfer_test.unpack(selected_bytes, transfer_test.fixture_limits)
  let assert Ok(linked_bytes) = state.body(published, linked.id)
  assert list.key_find(selected_files, "linked.md") == Ok(linked_bytes)
  assert list.key_find(selected_files, asset.path_of(hash, "png")) == Ok(png)
  assert list.key_find(selected_files, "paper-65.md") == Error(Nil)
  assert list.key_find(selected_files, deleted_path) == Error(Nil)

  let assert Ok(all) =
    published_docs.export_zip(
      published,
      scoped,
      output,
      "workspace.zip",
      None,
      authorize_export,
    )
  let assert Ok(all_bytes) = all.read(0, all.size)
  let assert Ok(all_files) =
    transfer_test.unpack(all_bytes, transfer_test.fixture_limits)
  assert list.key_find(all_files, "paper-65.md") == Ok(raw)
  assert list.key_find(all_files, ".trash/" <> deleted.id <> ".md")
    == Ok(deleted_raw)
  assert list.key_find(all_files, deleted_path) == Ok(deleted_asset)

  let recovery_id = "ws_archivecopy"
  let assert Ok(recovery) =
    engine.initialize(root, account.Workspace(..workspace, id: recovery_id))
  let recovery_audience = model.Audience(state.members_rev(recovery), 0)
  let assert Ok(recovery_scope) = stage.make(root, recovery_id, author)
  let recovery_upload = "fddd2345678901234567890123456789"
  stage_original(
    recovery_scope,
    recovery_upload,
    stage.Zip,
    all_bytes,
    recovery_audience.members_rev,
    allow,
  )
  let assert Ok(prepared) =
    importer.prepare_recovery(
      recovery_scope,
      recovery_upload,
      "workspace.zip",
      8192,
      65_536,
      allow,
    )
  assert importer.warnings(prepared) == []
  let reference = importer.reference(prepared)
  let recovered_command =
    model.ImportManifest(
      recovery_upload,
      reference.key,
      reference.sha256,
      model.Target("", 0),
      recovery_audience,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      root,
      recovery_id,
      actor,
      batch("restore_zip", recovery, [
        model.Operation("restore_archive", [], recovered_command),
      ]),
    )
  let assert Ok(copy) = state.current(root, recovery_id, actor, account.Member)
  let assert Ok(copied) = state.at_path(copy, "paper-65.md")
  assert state.body(copy, copied.id) == Ok(raw)
  let assert Ok(copied) = state.at_path(copy, "linked.md")
  assert state.body(copy, copied.id) == state.body(published, linked.id)
  let assert Ok(model.Page(items: [copied_deleted], ..)) =
    state.trash(copy, None, 10)
  assert state.body(copy, copied_deleted.id) == Ok(deleted_raw)
  let assert Ok(copied_png) = state.asset(copy, hash, "png")
  let assert Ok(copied_jpg) = state.asset(copy, deleted_hash, "jpg")
  let copy_storage = port.scoped(root, "workspaces/" <> recovery_id)
  assert copy_storage.read_all(copied_png.payload_path) == Ok(png)
  assert copy_storage.read_all(copied_jpg.payload_path) == Ok(deleted_asset)
}

pub fn staged_markdown_publishes_the_original_bytes_and_name_test() {
  let #(_, root) = mem_storage.new()
  let workspace_id = "ws_markdown"
  let author = "usr_author"
  let actor = model.Actor(author, account.all_scopes, fn() { Ok(Nil) })
  let workspace =
    account.Workspace(
      workspace_id,
      "Markdown",
      author,
      1,
      [account.Membership(author, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(root, workspace)
  let assert Ok(scope) = stage.make(root, workspace_id, author)
  let visible = model.Audience(state.members_rev(initial), 0)
  let allow = fn(_) { Ok(Nil) }

  let bad = "00000000000000000000000000000001"
  stage_original(
    scope,
    bad,
    stage.Markdown,
    <<255>>,
    visible.members_rev,
    allow,
  )
  let assert Error(importer.InvalidText("Invalid.md")) =
    importer.prepare(scope, bad, "Invalid.md", 4096, 4096, allow)
  let assert Ok(original) = stage.original(scope, bad, stage.Markdown)
  assert original.read(0, 1) == Ok(<<255>>)
  let assert Error(problem.Missing(_)) = state.at_path(initial, "Invalid.md")

  let upload = "00000000000000000000000000000002"
  let bytes = <<0xEF, 0xBB, 0xBF, "# 标题\r\n\r\n正文\r\n":utf8>>
  stage_original(
    scope,
    upload,
    stage.Markdown,
    bytes,
    visible.members_rev,
    allow,
  )
  let assert Ok(manifest) =
    importer.prepare(scope, upload, "我的笔记.md", 4096, 4096, allow)
  let ref = importer.reference(manifest)
  let command =
    model.ImportManifest(
      upload,
      ref.key,
      ref.sha256,
      model.Target("", 0),
      visible,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      root,
      workspace_id,
      actor,
      batch("markdown", initial, [
        model.Operation("import_markdown", [], command),
      ]),
    )
  let assert Ok(view) = state.current(root, workspace_id, actor, account.Member)
  let assert Ok(doc) = state.at_path(view, "我的笔记.md")
  assert state.body(view, doc.id) == Ok(bytes)
}

pub fn a_revoked_personal_token_cuts_off_the_open_media_route_test() {
  let #(_, root) = mem_storage.new()
  let services = support.services_on(root, "http://127.0.0.1:9")
  let owner = support.ctx(services, support.sign_in(services, 19, "library"))
  let assert Ok(actor) = context.sync_actor(owner)
  let assert Ok(ws) = workspace.create_sync(owner, "Media", "media_setup")
  let assert Ok(view) = state.current(root, ws.id, actor, account.Member)
  let audience = model.Audience(state.members_rev(view), 0)
  let allow = fn(captured: stage.Audience) {
    state.check_audience(view, captured.members_rev, captured.target)
  }
  let assert Ok(scope) = stage.make(root, ws.id, actor.user_id)
  let png = fx.decode(fx.png_37x21)
  let hash = stage.digest(png)
  let size = bit_array.byte_size(png)
  let upload = "12345678901234567890123456789012"
  let plan =
    stage.Plan(
      stage.Asset,
      hash,
      size,
      stage.Audience(audience.members_rev, None),
    )
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let assert Ok(_) =
    stage.put_part(
      scope,
      upload,
      0,
      fn(_) { Ok(transport.Chunk(png, transport.no_body())) },
      allow,
    )
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let commands = [
    model.Operation(
      "photo",
      [],
      model.PublishAsset(upload, hash, "png", None, audience),
    ),
  ]
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(root, ws.id, actor, batch("authorize_media", view, commands))

  let assert Ok(issued) =
    tokens.create_once(
      owner,
      "Download",
      [account.ScopeRead],
      None,
      "issue-download",
    )
  let request =
    sim.request(
      http.Get,
      "/api/v1/workspaces/" <> ws.id <> "/assets/" <> hash <> ".png",
    )
    |> sim.header("authorization", "Bearer " <> issued.secret)
  let reply = router.handle(request, services)
  assert reply.status == 200
  assert list.key_find(reply.headers, "cache-control") == Ok("no-store")
  let assert transport.Pieces(size: remaining, read:) = reply.body
  assert remaining == size
  assert read(0, 4) == Ok(<<0x89, 0x50, 0x4E, 0x47>>)
  let assert Ok(Nil) = tokens.revoke(owner, issued.token.id)
  assert read(4, 4) == Error(Nil)
  assert router.handle(request, services).status == 401
}

@external(erlang, "kozo_media_test_ffi", "http")
fn http_call(
  method: http.Method,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> #(Int, List(#(String, String)), BitArray)

pub fn a_short_chunked_response_does_not_corrupt_the_next_request_test() {
  let inbox = process.new_subject()
  let owner_alive_at_read = process.new_subject()
  let assert Ok(_) =
    mist.new(
      mist_adapter.handler(fn(req) {
        case request.path_segments(req) {
          ["range"] -> {
            let owner = process.self()
            response.new(206)
            |> response.set_header("content-range", "bytes 24-33/100")
            |> response.set_body(
              transport.Pieces(10, fn(_, _) {
                process.send(owner_alive_at_read, process.is_alive(owner))
                Ok(<<"0123456789">>)
              }),
            )
          }
          _ ->
            response.new(200)
            |> response.set_body(
              transport.Bytes(bytes_tree.from_string("next response")),
            )
        }
      }),
    )
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(inbox, 2000)
  let base = "http://127.0.0.1:" <> int.to_string(port)
  let assert #(206, headers, <<"0123456789">>) =
    http_call(http.Get, base <> "/range", [#("range", "bytes=24-33")], <<>>)
  let assert #(200, _, <<"next response">>) =
    http_call(http.Get, base <> "/next", [], <<>>)
  assert process.receive(owner_alive_at_read, 2000) == Ok(False)
  assert list.key_find(headers, "connection") == Ok("close")
}

pub fn media_upload_and_download_use_the_workspace_routes_over_http_test() {
  let #(tree, root) = mem_storage.new()
  let services = support.services_on(root, "http://127.0.0.1:9")
  let limit = 12_000_000
  let services = context.Services(..services, max_asset_bytes: limit)
  let owner = support.ctx(services, support.sign_in(services, 20, "library"))
  let assert Ok(actor) = context.sync_actor(owner)
  let assert Ok(ws) = workspace.create_sync(owner, "Media", "stream_setup")
  let assert Ok(view) = state.current(root, ws.id, actor, account.Member)
  let members_rev = state.members_rev(view)
  let audience = model.Audience(members_rev, 0)
  let assert Ok(issued) =
    tokens.create_once(
      owner,
      "Stream",
      [account.ScopeRead, account.ScopeWrite],
      None,
      "issue-stream",
    )
  let headers = [#("authorization", "Bearer " <> issued.secret)]
  let inbox = process.new_subject()
  let assert Ok(_) =
    mist.new(mist_adapter.handler(router.handle(_, services)))
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(inbox, 2000)
  let base =
    "http://127.0.0.1:" <> int.to_string(port) <> "/api/v1/workspaces/" <> ws.id
  let call = fn(method, path, extra, bytes) {
    http_call(method, base <> path, list.append(headers, extra), bytes)
  }
  let start = fn(upload, hash, size) {
    let plan =
      json.object([
        #("upload_id", json.string(upload)),
        #("kind", json.string("asset")),
        #("sha256", json.string(hash)),
        #("size", json.int(size)),
        #("members_rev", json.int(members_rev)),
      ])
    call(http.Post, "/stages", [#("content-type", "application/json")], <<
      json.to_string(plan):utf8,
    >>)
  }
  let movie = <<
    24:size(32), "ftypisom":utf8, 512:size(32), "isomiso2":utf8,
    0:size(83_886_080),
  >>
  let hash = stage.digest(movie)
  let size = bit_array.byte_size(movie)
  let upload = "12345678901234567890123456789011"
  let original = "/assets/" <> hash
  let parts = "/stages/" <> upload <> "/parts/"
  let assert #(405, _, _) = call(http.Put, "/assets", [], <<>>)
  let assert #(413, _, _) = start(upload, hash, limit + 1)
  let assert #(400, _, _) = start(upload, hash, 0)
  let assert #(200, _, _) = start(upload, hash, size)
  int.range(
    from: 0,
    to: { size + stage.part_bytes - 1 } / stage.part_bytes,
    with: Nil,
    run: fn(_, index) {
      let offset = index * stage.part_bytes
      let length = int.min(stage.part_bytes, size - offset)
      let assert Ok(part) = bit_array.slice(movie, offset, length)
      let assert #(200, _, _) =
        call(http.Put, parts <> int.to_string(offset), [], part)
      Nil
    },
  )
  let assert #(200, _, body) =
    call(http.Post, "/stages/" <> upload <> "/seal", [], <<>>)
  let assert Ok(text) = bit_array.to_string(body)
  assert string.contains(text, "\"ext\":\"mp4\"")
  assert mem_storage.largest_chunk(tree) <= stage.part_bytes
  assert mem_storage.temps(tree) == 0
  let assert #(404, _, _) = call(http.Get, original, [], <<>>)
  let commands = [
    model.Operation(
      "publish_movie",
      [],
      model.PublishAsset(upload, hash, "mp4", None, audience),
    ),
  ]
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(root, ws.id, actor, batch("stream_movie", view, commands))
  let assert #(200, response_headers, downloaded) =
    call(http.Get, original, [], <<>>)
  assert downloaded == movie
  assert list.key_find(response_headers, "content-type") == Ok("video/mp4")
  assert list.key_find(response_headers, "accept-ranges") == Ok("bytes")

  let assert #(206, response_headers, downloaded) =
    call(http.Get, original <> ".mp4", [#("range", "bytes=24-33")], <<>>)
  assert bit_array.slice(movie, 24, 10) == Ok(downloaded)
  assert list.key_find(response_headers, "content-range")
    == Ok("bytes 24-33/" <> int.to_string(size))
  let assert #(206, response_headers, downloaded) =
    call(http.Get, original, [#("range", "bytes=0-")], <<>>)
  assert bit_array.byte_size(downloaded) == asset.max_range_bytes
  assert list.key_find(response_headers, "content-range")
    == Ok(
      "bytes 0-"
      <> int.to_string(asset.max_range_bytes - 1)
      <> "/"
      <> int.to_string(size),
    )
  let assert #(304, _, _) =
    call(http.Get, original, [#("if-none-match", "\"" <> hash <> "\"")], <<>>)
  assert mem_storage.temps(tree) == 0
}

pub fn purging_the_last_trashed_reference_releases_the_original_test() {
  let #(root, actor, view, original, _) = retained_original()
  let ws = state.workspace(view).id
  let apply = fn(view, key, command) {
    let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
      engine.push(
        root,
        ws,
        actor,
        batch(key, view, [model.Operation(key, [], command)]),
      )
    let assert Ok(next) = state.current(root, ws, actor, account.Member)
    next
  }
  let assert Ok(item) = state.object(view, "doc_refs")
  let trashed =
    apply(
      view,
      "trash",
      model.Delete(
        model.Target(item.id, item.generation),
        item.location_rev,
        item.content_rev,
        item.tree_rev,
        False,
      ),
    )
  assert state.asset(trashed, original.sha256, "png") == Ok(original)
  let assert Ok(item) = state.object(trashed, item.id)
  let purged =
    apply(
      trashed,
      "purge",
      model.Purge(model.Target(item.id, item.generation), item.tree_rev),
    )
  assert state.retained_assets(purged, None, 20) == Ok(model.Page([], None))
}
