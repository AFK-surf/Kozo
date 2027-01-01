import envoy
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import kozo/auth/problem
import kozo/auth/signing
import kozo/config
import kozo/doc/path
import kozo/doc/published
import kozo/doc/service
import kozo/index/index
import kozo/index/reconcile
import kozo/index/redis
import kozo/maintenance/backup
import kozo/maintenance/cli
import kozo/maintenance/legacy
import kozo/maintenance/migrate
import kozo/maintenance/restore
import kozo/maintenance/upgrade
import kozo/media/asset
import kozo/media/stage
import kozo/media_fixtures
import kozo/mem_storage
import kozo/redis_mock
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/model as account
import kozo/store/workspace_record
import kozo/support
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/inventory
import kozo/sync/model
import kozo/sync/state

const workspace = "ws_migration"

const user = "usr_migration"

const token = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

fn fixture() -> #(Storage, BitArray, asset.Asset) {
  let #(_, root) = mem_storage.new()
  fixture_on(root)
}

fn fixture_on(root: Storage) -> #(Storage, BitArray, asset.Asset) {
  let space = legacy.source(root, workspace)
  let assert Ok(_) = space.mkdir_p("notes")
  let assert Ok(_) = space.mkdir_p("empty")
  let assert Ok(_) = space.write_atomic("empty/.keep", <<>>)
  let bytes = media_fixtures.decode(media_fixtures.png_37x21)
  let media =
    asset.Asset(
      service.rev_of(bytes),
      "png",
      "image/png",
      bit_array.byte_size(bytes),
      Some(37),
      Some(21),
    )
  let at = asset.path_of(media.hash, media.ext)
  let assert Ok(_) = space.mkdir_p(path.split(at).0)
  let assert Ok(_) = space.write_atomic(at, bytes)
  let alias = media_fixtures.decode(media_fixtures.jpeg_301x127)
  let alias_path = asset.path_of(service.rev_of(alias), "jpeg")
  let assert Ok(_) = space.mkdir_p(path.split(alias_path).0)
  let assert Ok(_) = space.write_atomic(alias_path, alias)
  let raw = <<
    "# Source\r\n\r\n<aside>unmodified</aside>\r\n":utf8,
    asset.markdown(media, "Photo"):utf8,
    "\r\n":utf8,
  >>
  let assert Ok(_) = space.write_atomic("notes/note.md", raw)
  let assert Ok(_) = space.write_atomic("old.md", <<"A different file">>)
  let assert Ok(_) = space.mkdir_p(".trash")
  let assert Ok(_) =
    space.write_atomic(".trash/one.md", <<"Deleted evidence\r\n">>)
  let assert Ok(_) =
    space.write_atomic(".trash/one.path", <<"notes/deleted.md">>)
  let assert Ok(_) = space.write_atomic(".trash/two.md", <<"Origin unknown">>)
  let ws =
    account.Workspace(
      workspace,
      "Migration",
      user,
      1,
      [account.Membership(user, account.Owner, 1)],
      [],
    )
  write_legacy(
    root,
    account.workspace_path(workspace),
    account.workspace_to_json(ws),
  )
  let link = account.Share(token, workspace, "old.md", user, 1)
  write_legacy(root, account.share_path(token), account.share_to_json(link))
  write_legacy(
    root,
    account.workspace_shares_path(workspace),
    account.shares_to_json([account.Share(..link, path: "notes/note.md")]),
  )
  #(root, raw, media)
}

fn write_legacy(root: Storage, at: String, value: json.Json) -> Nil {
  let assert Ok(_) = root.mkdir_p(path.split(at).0)
  let assert Ok(_) =
    root.write_atomic(at, bit_array.from_string(json.to_string(value)))
  Nil
}

fn finish(
  root: Storage,
  remaining: Int,
) -> Result(state.View, problem.Problem) {
  case remaining {
    0 -> panic as "upgrade made no progress"
    _ -> {
      use step <- result.try(upgrade.advance(control.new(root), workspace))
      case step {
        upgrade.Pending -> finish(root, remaining - 1)
        upgrade.Ready(view) -> Ok(view)
      }
    }
  }
}

fn start(root: Storage) -> Result(upgrade.Progress, problem.Problem) {
  let c = control.new(root)
  upgrade.advance(c, workspace)
}

pub fn migration_refuses_same_size_damage_and_activates_only_on_verified_retry_test() {
  let #(root, raw, media) = fixture()
  let space = legacy.source(root, workspace)
  let assert Ok(plan) = migrate.plan(root, workspace)
  let assert [legacy.Link(target_rev: Ok(rev), ..)] = plan.shares
  rev |> should.equal(service.rev_of(raw))
  let staged = stage.payload_path(media.hash, media.ext)
  let assert Ok(_) = space.mkdir_p(path.split(staged).0)
  let assert Ok(original) = space.read_all(asset.path_of(media.hash, media.ext))
  let assert Ok(tail) = bit_array.slice(original, 1, media.size - 1)
  let assert Ok(_) = space.write_atomic(staged, <<0, tail:bits>>)

  finish(root, 20) |> should.be_error
  state.probe(root, workspace) |> should.equal(Ok(None))
  space.read_all("notes/note.md") |> should.equal(Ok(raw))
  space.read_all(asset.path_of(media.hash, media.ext))
  |> should.equal(Ok(original))
  let assert Ok(_) = space.delete(staged)

  let at = account.workspace_path(workspace)
  let failed =
    port.Storage(..root, publish: fn(target, cond, bytes) {
      let registration = bit_array.to_string(bytes) |> result.unwrap("")
      case target == at && string.contains(registration, "sync_v1") {
        True -> Error(port.IoError("simulated interrupted activation"))
        False -> root.publish(target, cond, bytes)
      }
    })
  finish(failed, 20) |> should.be_error
  state.probe(root, workspace) |> should.equal(Ok(None))
  let c = control.new(root)
  let assert Ok(Some(workspace_record.Verified(_, pinned))) =
    workspace_record.read(c, workspace)
  workspace_record.pinned(c, workspace) |> should.equal(Ok(Some(pinned)))

  // The verified candidate is already locked and must not read the old tree
  // even if the final registration publication is acknowledged uncertainly.
  let lost_ack =
    port.Storage(
      ..root,
      read_range: fn(target, offset, length) {
        case target == account.workspace_files(workspace) <> "/notes/note.md" {
          True -> panic as "verified candidate reopened the legacy source"
          False -> root.read_range(target, offset, length)
        }
      },
      publish: fn(target, cond, bytes) {
        case target == at, root.publish(target, cond, bytes) {
          True, Ok(_) ->
            Error(port.OutcomeUnknown("activation succeeded; reply was lost"))
          _, answer -> answer
        }
      },
    )
  let assert Ok(view) = finish(lost_ack, 20)
  let assert Ok(replayed) = finish(root, 20)
  state.cursor(view) |> should.equal(state.cursor(replayed))
  let assert Ok(Some(total)) = inventory.read(view)
  #(total.documents, total.folders, total.assets) |> should.equal(#(4, 2, 2))
  let bytes = list.fold(plan.documents, 0, fn(sum, doc) { sum + doc.size })
  let bytes =
    list.fold(plan.trash, bytes, fn(sum, trash) { sum + trash.file.size })
  let bytes = list.fold(plan.media, bytes, fn(sum, asset) { sum + asset.size })
  total.bytes |> should.equal(bytes)
  let assert Ok(published_media) = state.asset(view, media.hash, media.ext)
  #(published_media.width, published_media.height)
  |> should.equal(#(Some(37), Some(21)))
  let assert Ok(shared) = state.public_object(view, token)
  state.body(view, shared.id) |> should.equal(Ok(raw))
  state.path_of(view, shared.id) |> should.equal(Ok("notes/note.md"))
  state.at_path(view, "empty") |> should.be_ok
  migrate.compare_legacy(root, workspace) |> should.equal(Ok(plan))
  space.read_all("old.md") |> should.equal(Ok(<<"A different file">>))
}

fn actor() -> model.Actor {
  model.Actor(user, account.all_scopes, fn() { Ok(Nil) })
}

fn move_and_reuse(
  root: Storage,
  view: state.View,
) -> #(model.Batch, model.Receipt) {
  let assert Ok(folder) = state.at_path(view, "notes")
  let commands = [
    model.Operation(
      "op_move",
      [],
      model.Move(
        model.Target(folder.id, folder.generation),
        folder.location_rev,
        model.Target("", 0),
        "archive",
        model.Audience(state.members_rev(view), folder.share_rev),
      ),
    ),
    model.Operation(
      "op_folder",
      [],
      model.CreateFolder(
        "folder_reused",
        model.Target("", 0),
        "notes",
        model.Audience(state.members_rev(view), 0),
      ),
    ),
    model.Operation(
      "op_reuse",
      [],
      model.CreateDocument(
        "doc_reused",
        model.Target("folder_reused", 1),
        "note.md",
        model.Inline(<<"Same sequence, fresh document">>),
        model.Audience(state.members_rev(view), 0),
      ),
    ),
  ]
  let batch =
    model.Batch(
      model.Idempotent("move_folder"),
      digest.digest(commands),
      state.cursor(view),
      0,
      commands,
    )
  let assert Ok(receipt) = engine.push(root, workspace, actor(), batch)
  let assert model.Accepted(_) = receipt.decision
  #(batch, receipt)
}

pub fn restored_epoch_keeps_history_share_and_original_receipt_test() {
  let #(root, raw, _) = fixture()
  let assert Ok(first) = finish(root, 20)
  let #(batch, receipt) = move_and_reuse(root, first)
  let #(_, archive) = mem_storage.new()
  let #(_, target) = mem_storage.new()
  let assert Ok(_) = backup.create(root, archive)
  backup.restore(archive, target, fn(storage, restore_id) {
    let assert Ok(_) = restore.finish(storage, restore_id)
    Error("injected failure after epoch publication")
  })
  |> should.be_error
  backup.ensure_ready(target) |> should.be_error
  let assert Ok(Some(pending)) = state.probe(target, workspace)
  let assert Ok(_) = backup.restore(archive, target, restore.finish)
  backup.ensure_ready(target) |> should.be_ok
  let assert Ok(Some(restored)) = state.probe(target, workspace)
  let restored_cursor = state.cursor(restored)
  restored_cursor |> should.equal(state.cursor(pending))
  assert restored_cursor.epoch != receipt.cursor.epoch
  assert restored_cursor.seq > receipt.cursor.seq
  let assert Ok(removed) =
    engine.collect(target, workspace, receipt.cursor.epoch)
  assert removed > 0
  let query = model.Query(batch.key, batch.digest, batch.base, batch.consumed)
  engine.status(target, workspace, actor(), query)
  |> should.equal(Ok(model.Found(receipt)))
  let assert Ok(shared) = state.public_object(restored, token)
  state.path_of(restored, shared.id) |> should.equal(Ok("archive/note.md"))
  state.body(restored, shared.id) |> should.equal(Ok(raw))
  let assert Ok(prior) =
    state.historical(target, workspace, actor(), state.cursor(first))
  state.path_of(prior, shared.id) |> should.equal(Ok("notes/note.md"))
  state.body(prior, shared.id) |> should.equal(Ok(raw))
}

pub fn epoch_copy_failure_keeps_the_published_root_test() {
  let #(root, raw, _) = fixture()
  let assert Ok(first) = finish(root, 20)
  let before = state.cursor(first)
  let prefix =
    account.workspace_files(workspace)
    <> "/.kozo/sync/"
    <> first.location.namespace
    <> "/payload/"
  let denied =
    port.Storage(..root, write_atomic: fn(at, bytes) {
      case
        string.starts_with(at, prefix)
        && !string.starts_with(at, prefix <> before.epoch <> "/")
      {
        True -> Error(port.IoError("injected next-epoch copy failure"))
        False -> root.write_atomic(at, bytes)
      }
    })
  engine.rotate(denied, workspace, before) |> should.be_error
  let assert Ok(Some(active)) = state.probe(root, workspace)
  state.cursor(active) |> should.equal(before)
  let assert Ok(shared) = state.public_object(active, token)
  state.body(active, shared.id) |> should.equal(Ok(raw))
  let assert Ok(next) = engine.rotate(root, workspace, before)
  assert state.cursor(next).epoch != before.epoch
}

pub fn missing_registered_payload_keeps_restore_fenced_test() {
  let #(root, _, _) = fixture()
  let assert Ok(_) = finish(root, 20)
  let scoped = account.workspace_files(workspace)
  let damaged =
    port.Storage(..root, list: fn(at) {
      case at {
        "workspaces" -> {
          let assert Ok(entries) = root.list(at)
          Ok(
            list.filter(entries, fn(entry) {
              path.child(at, entry.path) != scoped
            }),
          )
        }
        _ -> root.list(at)
      }
    })
  let #(_, archive) = mem_storage.new()
  let #(_, target) = mem_storage.new()
  let no_workspace =
    port.Storage(..damaged, read_all: fn(at) {
      case string.starts_with(at, scoped <> "/") {
        True -> Error(port.NotFound)
        False -> root.read_all(at)
      }
    })
  restore.verify(no_workspace) |> should.be_error
  let assert Ok(_) = backup.create(damaged, archive)
  backup.restore(archive, target, restore.finish) |> should.be_error
  state.probe(target, workspace) |> should.be_error
  backup.ensure_ready(target) |> should.be_error
}

pub fn retired_payload_cannot_alias_active_epoch_test() {
  let dir = support.tmp_dir()
  let assert Ok(root) = local_fs.open(dir)
  let #(root, raw, _) = fixture_on(root)
  let assert Ok(first) = finish(root, 20)
  let old = state.cursor(first)
  let assert Ok(next) = engine.rotate(root, workspace, old)
  let prefix =
    account.workspace_files(workspace)
    <> "/.kozo/sync/"
    <> next.location.namespace
    <> "/"
  let retired_pages = prefix <> head.payload_path(old.epoch) <> "/pages"
  let assert Ok([bucket, ..]) = root.list(retired_pages)
  let assert Ok([page, ..]) = root.list(bucket.path)
  let assert Ok(bytes) = root.read_all(page.path)
  let interrupted =
    port.Storage(..root, delete: fn(at) {
      case at == page.path {
        True -> Error(port.IoError("injected collection interruption"))
        False -> root.delete(at)
      }
    })
  engine.collect(interrupted, workspace, old.epoch) |> should.be_error
  root.read_all(page.path) |> should.equal(Ok(bytes))
  let assert Ok(removed) = engine.collect(root, workspace, old.epoch)
  assert removed > 0
  engine.collect(root, workspace, old.epoch) |> should.equal(Ok(0))
  let prefix = dir <> "/" <> prefix
  let live = state.cursor(next)
  support.symlink(
    prefix <> head.payload_path(live.epoch),
    prefix <> head.payload_path(old.epoch),
  )
  engine.collect(root, workspace, old.epoch) |> should.be_error
  let assert Ok(found) = state.open_registered(root, workspace, next.location)
  let assert Ok(shared) = state.public_object(found, token)
  state.body(found, shared.id) |> should.equal(Ok(raw))
  let assert Ok(prior) = state.historical(root, workspace, actor(), old)
  state.body(prior, shared.id) |> should.equal(Ok(raw))
}

pub fn redis_flush_and_missing_notifications_do_not_change_sync_truth_test() {
  case envoy.get("KOZO_TEST_REDIS_URL") {
    Ok(_) -> redis_recovery()
    Error(_) -> {
      assert envoy.get("KOZO_TEST_REDIS_REQUIRED") != Ok("1")
    }
  }
}

fn redis_recovery() -> Nil {
  let mock = redis_mock.start("redisearch", None)
  redis_mock.flush(mock)
  let assert Ok(settings) =
    redis.parse_url(
      "redis://127.0.0.1:" <> int.to_string(redis_mock.port(mock)),
    )
  let assert Ok(client) = redis.start(settings)
  let idx = index.Index(client:, reconcile_ms: 0)
  let #(root, raw, _) = fixture()
  let assert Ok(first) = finish(root, 20)
  let assert Ok(_) = reconcile.run_sync(idx, first)
  indexed_paths(root, idx, first) |> should.equal(["notes/note.md", "old.md"])

  // No event subscriber or Redis mutation hook runs when the engine commits.
  let #(batch, receipt) = move_and_reuse(root, first)
  let assert Ok(Some(next)) = state.probe(root, workspace)
  let assert Ok(_) = reconcile.run_sync(idx, next)
  let expected = ["archive/note.md", "notes/note.md", "old.md"]
  indexed_paths(root, idx, next) |> should.equal(expected)
  let assert Ok(hits) =
    reconcile.read_sync(idx, next, fn() {
      index.search(idx, workspace, "fresh", None, 10)
    })
  list.map(hits, fn(hit) { hit.path }) |> should.equal(["notes/note.md"])

  // A delayed refresh with an older pinned root cannot rewind Redis rows.
  reconcile.run_sync(idx, first) |> should.be_error
  indexed_paths(root, idx, next) |> should.equal(expected)

  // A rebuild at the same cursor still invalidates a reader which spans it.
  reconcile.read_sync(idx, next, fn() {
    let assert Ok(_) = reconcile.run_sync(idx, next)
    Ok(Nil)
  })
  |> should.equal(Error(index.Building))

  redis_mock.flush(mock)
  let assert Ok(Some(fresh)) = state.probe(root, workspace)
  let assert Ok(still_shared) = state.public_object(fresh, token)
  state.body(fresh, still_shared.id) |> should.equal(Ok(raw))
  engine.status(
    root,
    workspace,
    actor(),
    model.Query(batch.key, batch.digest, batch.base, batch.consumed),
  )
  |> should.equal(Ok(model.Found(receipt)))
  let assert Ok(_) = reconcile.run_sync(idx, fresh)
  indexed_paths(root, idx, fresh) |> should.equal(expected)
  redis.stop(client)
  redis_mock.stop(mock)
}

fn indexed_paths(
  root: port.Storage,
  idx: index.Index,
  view: state.View,
) -> List(String) {
  let assert Ok(_) = reconcile.read_sync(idx, view, fn() { Ok(Nil) })
  let assert Ok(keys) = signing.load_or_create(control.new(root))
  let assert Ok(page) =
    published.list_page(view, keys, "usr_test", "", True, 100, None)
  list.map(page.docs, fn(entry) { entry.path })
}

pub fn backup_and_restore_refuse_overlapping_s3_prefixes_before_connecting_test() {
  let config = config.Config(..config.load(), storage: "s3://isolated/data/")
  cli.run(config, ["backup", "s3://isolated/data/archive", "--offline"])
  |> should.equal(Error("source and destination S3 prefixes overlap"))
  cli.run(config, [
    "restore",
    "s3://isolated/",
    "s3://isolated/restored",
    "--offline",
  ])
  |> should.equal(Error("source and destination S3 prefixes overlap"))
}

pub fn deeper_external_tree_migrates_without_omitting_documents_test() {
  let #(root, raw, _) = fixture()
  let storage = legacy.source(root, workspace)
  let deep = string.repeat("external/", 33) |> string.drop_end(1)
  let note = path.join(deep, "deeply-nested.md")
  let assert Ok(_) = storage.mkdir_p(deep)
  let assert Ok(_) = storage.write_atomic(note, raw)
  let assert Ok(view) = finish(root, 20)
  let assert Ok(doc) = state.at_path(view, note)
  state.body(view, doc.id) |> should.equal(Ok(raw))
  storage.read_all(note) |> should.equal(Ok(raw))
}

pub fn disappearing_listed_directory_never_publishes_an_empty_replacement_test() {
  let #(root, raw, _) = fixture()
  let at = account.workspace_files(workspace) <> "/notes"
  let unavailable =
    port.Storage(..root, list: fn(target) {
      case target == at {
        True -> Error(port.NotFound)
        False -> root.list(target)
      }
    })
  finish(unavailable, 20) |> should.be_error
  state.probe(root, workspace) |> should.equal(Ok(None))
  let assert Ok(view) = finish(root, 20)
  let assert Ok(doc) = state.public_object(view, token)
  state.body(view, doc.id) |> should.equal(Ok(raw))
}

pub fn authorized_first_access_schedules_upgrade_and_keeps_private_issues_test() {
  let #(root, raw, _) = fixture()
  let space = legacy.source(root, workspace)
  let assert Ok(_) = space.write_atomic("opaque.md", <<255, 0, 193>>)
  let missing = string.repeat("b", 64)
  let broken = <<
    "# Broken image

![](":utf8,
    asset.path_of(missing, "png"):utf8,
    ")
":utf8,
  >>
  let assert Ok(_) = space.write_atomic("broken.md", broken)
  let c = control.new(root)
  let assert Ok(Some(registered)) = workspace_record.read(c, workspace)
  upgrade.ensure(c, workspace, registered)
  |> should.equal(Error(problem.WorkspaceUpgrading))
  let view = await_active(root, 100)
  let assert Ok(public) = state.public_object(view, token)
  state.body(view, public.id) |> should.equal(Ok(raw))
  let assert Ok(doc) = state.at_path(view, "broken.md")
  state.body(view, doc.id) |> should.equal(Ok(broken))
  state.document_missing_asset(view, doc.id, missing, "png")
  |> should.equal(Ok(True))
  state.at_path(view, "opaque.md") |> should.be_error
  space.read_all("opaque.md") |> should.equal(Ok(<<255, 0, 193>>))
  let assert Ok(Some(issues)) = upgrade.report(view)
  let report = json.to_string(issues)
  string.contains(report, "opaque.md") |> should.be_true
  string.contains(report, "broken.md") |> should.be_true
  string.contains(report, token) |> should.be_false
}

fn await_active(root: Storage, attempts: Int) -> state.View {
  case state.probe(root, workspace), attempts {
    Ok(Some(view)), _ -> view
    Ok(None), n if n > 0 -> {
      process.sleep(10)
      await_active(root, n - 1)
    }
    answer, _ -> panic as string.inspect(answer)
  }
}

pub fn changed_legacy_bytes_replace_candidate_and_restart_from_the_source_test() {
  let #(root, _, _) = fixture()
  start(root) |> should.equal(Ok(upgrade.Pending))
  start(root) |> should.equal(Ok(upgrade.Pending))
  start(root) |> should.equal(Ok(upgrade.Pending))
  let c = control.new(root)
  let assert Ok(Some(workspace_record.Migrating(first))) =
    workspace_record.read(c, workspace)
  let space = legacy.source(root, workspace)
  let assert Ok(_) =
    space.write_atomic("old.md", <<"new authoritative source">>)
  start(root) |> should.equal(Ok(upgrade.Pending))
  let assert Ok(Some(workspace_record.Migrating(next))) =
    workspace_record.read(c, workspace)
  assert first.namespace != next.namespace
  let assert Ok(view) = finish(root, 20)
  let assert Ok(doc) = state.at_path(view, "old.md")
  state.body(view, doc.id) |> should.equal(Ok(<<"new authoritative source">>))
}

pub fn two_complete_batches_and_a_tail_resume_with_an_independent_storage_handle_test() {
  let #(tree, root) = mem_storage.new()
  let #(root, _, _) = fixture_on(root)
  let space = legacy.source(root, workspace)
  let documents = support.seq(1, 300)
  list.each(documents, fn(n) {
    let at = "note-" <> int.to_string(n) <> ".md"
    let assert Ok(_) = space.write_atomic(at, original_document(n))
    Nil
  })
  let assert Ok(upgrade.Pending) = start(root)
  let assert Ok(upgrade.Pending) = start(root)
  let assert Ok(upgrade.Pending) = start(root)
  let assert Ok(upgrade.Pending) = start(root)
  let c = control.new(root)
  let assert Ok(Some(workspace_record.Migrating(origin) as registration)) =
    workspace_record.read(c, workspace)
  let assert Ok(plan) = legacy.read_known(root, origin.workspace)
  let reopened = mem_storage.storage(tree)
  let assert Ok(prepared) =
    engine.prepare_migration(reopened, origin, plan.digest)
  engine.migration_offset(prepared) |> should.equal(256)

  let assert Error(problem.WorkspaceUpgrading) =
    upgrade.ensure(control.new(reopened), workspace, registration)
  let view = await_active(reopened, 200)
  let assert Ok(Some(total)) = inventory.read(view)
  total.documents |> should.equal(304)
  list.each(documents, fn(n) {
    let at = "note-" <> int.to_string(n) <> ".md"
    let assert Ok(item) = state.at_path(view, at)
    state.body(view, item.id) |> should.equal(Ok(original_document(n)))
  })
}

fn original_document(n: Int) -> BitArray {
  <<"# Exact ":utf8, int.to_string(n):utf8, 13, 10>>
}

pub fn interrupted_candidate_survives_backup_and_restore_test() {
  let #(root, raw, _) = fixture()
  let assert Ok(upgrade.Pending) = start(root)
  let assert Ok(upgrade.Pending) = start(root)
  let assert Ok(upgrade.Pending) = start(root)
  let assert Ok(Some(workspace_record.Migrating(before))) =
    workspace_record.read(control.new(root), workspace)
  let #(_, archive) = mem_storage.new()
  let #(_, restored) = mem_storage.new()
  let assert Ok(_) = backup.create(root, archive)
  let assert Ok(_) = backup.restore(archive, restored, restore.finish)
  let assert Ok(Some(workspace_record.Migrating(after))) =
    workspace_record.read(control.new(restored), workspace)
  before |> should.equal(after)
  let assert Ok(view) = finish(restored, 20)
  let assert Ok(shared) = state.public_object(view, token)
  state.body(view, shared.id) |> should.equal(Ok(raw))
}

pub fn two_replicas_converge_on_the_same_candidate_test() {
  let #(root, raw, _) = fixture()
  let first = process.new_subject()
  let second = process.new_subject()
  let run = fn(reply) {
    process.spawn_unlinked(fn() {
      process.send(reply, finish(root, 20) |> result.map(state.cursor))
    })
  }
  let _ = run(first)
  let _ = run(second)
  let assert Ok(Ok(one)) = process.receive(first, 3000)
  let assert Ok(Ok(two)) = process.receive(second, 3000)
  one |> should.equal(two)
  let assert Ok(Some(view)) = state.probe(root, workspace)
  let assert Ok(shared) = state.public_object(view, token)
  state.body(view, shared.id) |> should.equal(Ok(raw))
}
