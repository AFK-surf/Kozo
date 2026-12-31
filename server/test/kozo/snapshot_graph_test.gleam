import gleam/bit_array
import gleam/option.{Some}
import gleam/result
import gleam/string
import kozo/auth/context
import kozo/auth/problem
import kozo/doc/path
import kozo/maintenance/tree as archive
import kozo/media_fixtures
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/model as account
import kozo/support
import kozo/sync/data
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model
import kozo/sync/reachability
import kozo/sync/state
import kozo/workspace/workspace

pub fn snapshot_reopens_pinned_head_after_another_handle_publishes_test() {
  let directory = support.tmp_dir()
  let assert Ok(source) = local_fs.open(directory)
  let assert Ok(writer) = local_fs.open(directory)
  let services = support.services_on(source, "http://127.0.0.1:9")
  let owner = support.ctx(services, support.sign_in(services, 7, "lin"))
  let assert Ok(workspace) = workspace.create_sync(owner, "Paper", "snapshot")
  let assert Ok(actor) = context.sync_actor(owner)
  let png = media_fixtures.decode(media_fixtures.png_37x21)
  let hash = support.publish_asset(owner, workspace.id, "png", png)
  let assert Ok(with_media) = state.require_view(source, workspace.id)
  let assert Ok(asset) = state.asset(with_media, hash, "png")

  let markdown = string.repeat("Old paragraph.\r\n", 4096)
  let audience = model.Audience(state.members_rev(with_media), 0)
  let created =
    push(
      writer,
      with_media,
      actor,
      "create",
      model.CreateDocument(
        "doc",
        model.Target("", 0),
        "Paper.md",
        model.Inline(<<markdown:utf8>>),
        audience,
      ),
    )
  let assert Ok(with_doc) = state.require_view(source, workspace.id)
  let removed =
    push(
      writer,
      with_doc,
      actor,
      "remove",
      model.RemoveAsset(hash, "png", False),
    )
  let assert Ok(pinned) = state.require_view(source, workspace.id)
  let assert Error(problem.Missing(_)) = state.asset(pinned, hash, "png")
  let assert Ok(doc) = state.object(pinned, "doc")
  let newer =
    push(
      writer,
      pinned,
      actor,
      "edit",
      model.Write(
        model.Target(doc.id, doc.generation),
        doc.content_rev,
        model.Inline(<<"New paragraph.">>),
        audience,
      ),
    )
  let assert Ok(live) = state.require_view(source, workspace.id)
  assert state.cursor(live) == newer.cursor
  assert state.body(live, doc.id) == Ok(<<"New paragraph.">>)

  let assert Ok(target) = local_fs.open(support.tmp_dir())
  assert reachability.snapshot(pinned, target, emit(source, target)) == Ok(Nil)
  let assert Ok(restored) =
    state.open_registered(target, workspace.id, pinned.location)
  assert restored.observed.pointer == pinned.observed.pointer
  assert state.body(restored, doc.id) == Ok(<<markdown:utf8>>)
  assert reachability.verify(restored) == Ok(Nil)
  let assert Ok(historical) = state.at_sequence(restored, created.cursor.seq)
  assert state.cursor(historical) == created.cursor
  assert state.asset(historical, hash, "png") == Ok(asset)
  assert engine.receipt_at(restored, historical, actor) == Ok(Some(created))
  assert engine.receipt_at(restored, restored, actor) == Ok(Some(removed))
  let at = path.join(account.workspace_files(workspace.id), asset.payload_path)
  assert target.read_all(at) == Ok(png)
  let future_commit = data.key("commits", live.observed.pointer.reference)
  assert restored.storage.read_all(future_commit) == Error(port.NotFound)

  let size = bit_array.byte_size(png)
  let assert Ok(tail) = bit_array.slice(png, 1, size - 1)
  let assert Ok(_) = source.write_atomic(at, <<0, tail:bits>>)
  let assert Ok(bad_target) = local_fs.open(support.tmp_dir())
  assert reachability.snapshot(pinned, bad_target, emit(source, bad_target))
    == Error("sync storage: shared asset digest mismatch")
  assert_missing_head(pinned, bad_target)
}

pub fn snapshot_rejects_missing_commit_before_writing_head_test() {
  let assert Ok(source) = local_fs.open(support.tmp_dir())
  let owner = "usr_TEST"
  let ws =
    account.Workspace(
      "ws_TEST",
      "Paper",
      owner,
      1,
      [account.Membership(owner, account.Owner, 1)],
      [],
    )
  let assert Ok(view) = engine.initialize(source, ws)
  let at = data.key("commits", view.observed.pointer.reference)
  let assert Ok(_) = view.storage.delete(at)
  let assert Ok(target) = local_fs.open(support.tmp_dir())
  assert reachability.snapshot(view, target, fn(_, _, _) {
      panic as "a missing commit cannot be emitted"
    })
    == Error("sync storage: missing dependency")
  assert_missing_head(view, target)
}

fn push(
  storage: Storage,
  view: state.View,
  actor: model.Actor,
  id: String,
  command: model.Command,
) -> model.Receipt {
  let commands = [model.Operation(id, [], command)]
  let batch =
    model.Batch(
      model.Idempotent(id),
      engine.digest(commands),
      state.cursor(view),
      0,
      commands,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as receipt) =
    engine.push(storage, view.commit.workspace.id, actor, batch)
  receipt
}

fn emit(
  source: Storage,
  target: Storage,
) -> fn(String, Int, String) -> Result(Nil, String) {
  fn(at, size, hash) {
    assert target.stat(at) == Error(port.NotFound)
    use _ <- result.try(
      target.mkdir_p(path.split(at).0) |> result.map_error(archive.error(at, _)),
    )
    archive.copy_file(source, at, target, at, size, hash)
  }
}

fn assert_missing_head(view: state.View, target: Storage) -> Nil {
  let workspace = account.workspace_files(view.commit.workspace.id)
  let publication = head.content(port.scoped(target, workspace), view.location)
  assert publication.read_head("head") == Error(port.NotFound)
}
