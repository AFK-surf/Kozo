//// Published roots and receipts on real durable local storage.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/auth/problem
import kozo/auth/signing
import kozo/http/transport
import kozo/media/asset as media
import kozo/media/stage
import kozo/media_fixtures
import kozo/mem_storage
import kozo/storage/local_fs
import kozo/storage/port
import kozo/store/control
import kozo/store/model as account
import kozo/store/workspace_record
import kozo/support
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model
import kozo/sync/operations
import kozo/sync/state
import kozo/sync/wire
import simplifile

const workspace_id = "ws_TEST"

fn test_keys(storage: port.Storage) -> signing.Keyring {
  let assert Ok(keys) = signing.load_or_create(control.new(storage))
  keys
}

fn owner() -> model.Actor {
  model.Actor("usr_TEST", account.all_scopes, fn() { Ok(Nil) })
}

fn batch(
  key: model.BatchKey,
  base: state.View,
  commands: List(model.Operation),
) -> model.Batch {
  model.Batch(key, engine.digest(commands), state.cursor(base), 0, commands)
}

fn op(id: String, command: model.Command) -> model.Operation {
  model.Operation(id, [], command)
}

pub fn digest_matches_shared_unicode_fixture_test() {
  let assert Ok(bytes) = simplifile.read_bits("../spec/sync-v1/operations.json")
  let assert Ok(expected) = simplifile.read("../spec/sync-v1/operations.sha256")
  let assert Ok(dynamic) = json.parse_bits(bytes, decode.dynamic)
  let assert Ok(commands) = operations.from(dynamic)
  let assert [sha256, ..] = string.split(expected, " ")
  assert engine.digest(commands) == sha256
  let assert Ok(text) = bit_array.to_string(bytes)
  assert digest.encode(commands) == bit_array.from_string(string.trim(text))
}

pub fn two_handles_move_reuse_path_and_recover_lost_reply_test() {
  let directory = support.tmp_dir()
  let assert Ok(first) = local_fs.open(directory)
  let assert Ok(second) = local_fs.open(directory)
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Research",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(first, ws)
  let root = model.Target("", 0)
  let audience = model.Audience(state.members_rev(initial), 0)
  let original = <<"周五出发\r\n":utf8>>
  let create =
    batch(model.Idempotent("seed"), initial, [
      op(
        "seed_folder",
        model.CreateFolder("archive", root, "Archive", audience),
      ),
      op(
        "seed_doc",
        model.CreateDocument(
          "d7",
          root,
          "A.md",
          model.Inline(original),
          audience,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(first, workspace_id, actor, create)
  let assert Ok(Some(before_share)) = state.probe(second, workspace_id)
  let assert Ok(doc) = state.object(before_share, "d7")
  let target = model.Target(doc.id, doc.generation)
  let share =
    batch(model.Idempotent("share"), before_share, [
      op(
        "share_op",
        model.OpenShare(
          target,
          "intent_48f22776ac5832093544f67e",
          doc.content_rev,
          audience,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted([result]), ..)) =
    engine.push(second, workspace_id, actor, share)
  let assert Some(token) = result.token
  let assert Ok(Some(offline)) = state.probe(first, workspace_id)
  let assert Ok(doc) = state.object(offline, "d7")
  let shared = model.Audience(state.members_rev(offline), doc.share_rev)
  let png = media_fixtures.decode(media_fixtures.png_37x21)
  let hash = stage.digest(png)
  let upload = "aabbccddeeff00112233445566778899"
  let assert Ok(scope) = stage.make(first, workspace_id, actor.user_id)
  let plan =
    stage.Plan(
      stage.Asset,
      hash,
      bit_array.byte_size(png),
      stage.Audience(shared.members_rev, Some(#(target.id, shared.share_rev))),
    )
  let authorize = fn(audience: stage.Audience) {
    let assert Ok(view) =
      state.current(first, workspace_id, actor, account.Member)
    state.check_audience(view, audience.members_rev, audience.target)
  }
  let assert Ok(_) = stage.start(scope, upload, plan, plan.size, authorize)
  let assert Ok(_) =
    stage.put_part(
      scope,
      upload,
      0,
      fn(_) { Ok(transport.Chunk(png, transport.no_body())) },
      authorize,
    )
  let assert Ok(_) = stage.seal(scope, upload, authorize)

  let reorganize =
    batch(model.Idempotent("reorganize"), offline, [
      op(
        "move_original",
        model.Move(
          target,
          doc.location_rev,
          model.Target("archive", 1),
          "A.md",
          shared,
        ),
      ),
      op(
        "reuse_original_path",
        model.CreateDocument(
          "d9",
          root,
          "A.md",
          model.Inline(original),
          audience,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(second, workspace_id, actor, reorganize)

  let markdown = "周六出发\n\n![照片](" <> media.path_of(hash, "png") <> ")\n"
  let edit =
    batch(model.Replica("phone", 1), offline, [
      op(
        "publish_png",
        model.PublishAsset(upload, hash, "png", Some(target), shared),
      ),
      model.Operation(
        "write_phone",
        [model.Earlier("publish_png")],
        model.Write(
          target,
          doc.content_rev,
          model.Inline(<<markdown:utf8>>),
          shared,
        ),
      ),
    ])
  // Drop the conditional-write response after the real filesystem accepted it.
  let lose_reply =
    port.Storage(..first, publish: fn(path, condition, bytes) {
      case
        first.publish(path, condition, bytes),
        condition,
        string.ends_with(path, "/head")
      {
        Ok(_), port.Matching(_), True ->
          Error(port.OutcomeUnknown("injected lost response"))
        result, _, _ -> result
      }
    })
  let assert Ok(receipt) = engine.push(lose_reply, workspace_id, actor, edit)
  let assert model.Accepted(_) = receipt.decision
  let assert Ok(reopened) = local_fs.open(directory)
  let assert Ok(model.Found(saved)) =
    engine.status(
      reopened,
      workspace_id,
      actor,
      model.Query(edit.key, edit.digest, edit.base, 0),
    )
  assert saved == receipt
  assert engine.push(reopened, workspace_id, actor, edit) == Ok(receipt)
  let assert Ok(Some(latest)) = state.probe(reopened, workspace_id)
  let assert Ok(archived) = state.at_path(latest, "Archive/A.md")
  let assert Ok(replacement) = state.at_path(latest, "A.md")
  let assert Ok(public) = state.public_object(latest, token)
  assert archived.id == "d7" && replacement.id == "d9" && public.id == "d7"
  assert state.body(latest, archived.id) == Ok(<<markdown:utf8>>)
  assert state.body(latest, replacement.id) == Ok(original)
  let assert Ok(asset) = state.asset(latest, hash, "png")
  let space = port.scoped(reopened, account.workspace_files(workspace_id))
  assert space.read_all(asset.payload_path) == Ok(png)
}

pub fn replica_watermark_replay_and_fork_test() {
  let path = support.tmp_dir()
  let assert Ok(storage) = local_fs.open(path)
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let audience = model.Audience(state.members_rev(initial), 0)
  let root = model.Target("", 0)
  let first =
    batch(model.Replica("replica", 1), initial, [
      op("one", model.CreateFolder("first", root, "First", audience)),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, first)
  let assert Ok(Some(after_one)) = state.probe(storage, workspace_id)
  let second =
    batch(model.Replica("replica", 2), after_one, [
      op("two", model.CreateFolder("second", root, "Second", audience)),
    ])
  let second = model.Batch(..second, consumed: 1)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, second)
  let assert Ok(Some(after_two)) = state.probe(storage, workspace_id)
  let third =
    batch(model.Replica("replica", 3), after_two, [
      op("three", model.CreateFolder("third", root, "Third", audience)),
    ])
  let third = model.Batch(..third, consumed: 2)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as accepted) =
    engine.push(storage, workspace_id, actor, third)
  let assert Ok(reopened) = local_fs.open(path)
  let assert Ok(Some(before_rotation)) = state.probe(reopened, workspace_id)
  let assert Ok(rotated) =
    engine.rotate(reopened, workspace_id, state.cursor(before_rotation))
  assert state.cursor(rotated).epoch != state.cursor(before_rotation).epoch
  assert engine.push(reopened, workspace_id, actor, third) == Ok(accepted)
  assert engine.status(
      reopened,
      workspace_id,
      actor,
      model.Query(first.key, first.digest, first.base, 0),
    )
    == Ok(model.Archived)
  let assert Error(_) = engine.push(reopened, workspace_id, actor, first)
  let assert Error(_) =
    engine.status(
      reopened,
      workspace_id,
      actor,
      model.Query(third.key, third.digest, state.cursor(after_one), 0),
    )
  let skipped =
    batch(model.Replica("replica", 5), rotated, [
      op("five", model.CreateFolder("fifth", root, "Fifth", audience)),
    ])
  let assert Error(_) = engine.push(reopened, workspace_id, actor, skipped)
  let assert Ok(Some(latest)) = state.probe(reopened, workspace_id)
  assert state.cursor(latest) == state.cursor(rotated)
  let assert Ok(third_folder) = state.at_path(latest, "Third")
  assert third_folder.id == "third"
}

pub fn folder_delete_and_restore_keep_origins_and_generations_test() {
  let assert Ok(store) = local_fs.open(support.tmp_dir())
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(store, ws)
  let visible = model.Audience(state.members_rev(initial), 0)
  let root = model.Target("", 0)
  let create =
    batch(model.Idempotent("seed-tree"), initial, [
      op("folder", model.CreateFolder("folder", root, "Archive", visible)),
      op(
        "doc",
        model.CreateDocument(
          "doc",
          model.Target("folder", 1),
          "A.md",
          model.Inline(<<"untouched\r\n">>),
          visible,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(store, workspace_id, actor, create)
  let assert Ok(Some(live)) = state.probe(store, workspace_id)
  let assert Ok(folder) = state.object(live, "folder")
  let target = model.Target(folder.id, folder.generation)
  let deletion =
    batch(model.Idempotent("delete-tree"), live, [
      op(
        "remove-tree",
        model.Delete(
          target,
          folder.location_rev,
          folder.content_rev,
          folder.tree_rev,
          True,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(store, workspace_id, actor, deletion)
  let assert Ok(Some(trash)) = state.probe(store, workspace_id)
  assert state.path_of(trash, "doc") == Ok("Archive/A.md")
  let assert Ok(deleted) = state.object(trash, "folder")
  let restore =
    batch(model.Idempotent("restore-tree"), trash, [
      op(
        "recover-tree",
        model.Restore(
          target,
          root,
          "Recovered",
          model.Audience(state.members_rev(trash), deleted.share_rev),
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(store, workspace_id, actor, restore)
  let assert Ok(Some(recovered)) = state.probe(store, workspace_id)
  let assert Ok(item) = state.at_path(recovered, "Recovered/A.md")
  assert item.id == "doc" && item.generation == 2
  assert state.body(recovered, item.id) == Ok(<<"untouched\r\n">>)
  let assert Error(_) = state.at_path(recovered, "Archive/A.md")
  let assert Ok(page) = state.trash(recovered, None, 10)
  assert page.items == []
}

pub fn digest_uses_client_escapes_for_ascii_controls_test() {
  let source = <<34, 92, 10, 13, 9, 0, 8, 12, 27, "中":utf8>>
  let operations = [
    op(
      "op",
      model.Write(
        model.Target("d", 1),
        9,
        model.Inline(source),
        model.Audience(2, 0),
      ),
    ),
  ]
  let encoded =
    "[[\"op\",[],[\"doc.write\",[\"d\",1],9,[\"inline\",\"\\\"\\\\\\n\\r\\t\\u0000\\u0008\\u000c\\u001b中\"],[2,0]]]]"
  assert digest.encode(operations) == <<encoded:utf8>>
}

pub fn competing_publish_rechecks_role_on_the_winning_root_test() {
  let #(tree, first) = mem_storage.new()
  let second = mem_storage.storage(tree)
  let actor = owner()
  let editor = model.Actor("usr_EDITOR", [account.ScopeWrite], fn() { Ok(Nil) })
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [
        account.Membership(actor.user_id, account.Owner, 1),
        account.Membership(editor.user_id, account.Member, 1),
      ],
      [],
    )
  let assert Ok(initial) = engine.initialize(first, ws)
  let root = model.Target("", 0)
  let audience = model.Audience(state.members_rev(initial), 0)
  let before = state.cursor(initial)
  let write =
    batch(model.Replica("editor", 1), initial, [
      op(
        "late_write",
        model.CreateDocument(
          "private",
          root,
          "Private.md",
          model.Inline(<<"retained on the device">>),
          audience,
        ),
      ),
    ])
  let remove =
    model.Query(
      model.Idempotent("remove-editor"),
      stage.digest(<<"remove editor">>),
      before,
      0,
    )
  let competing =
    port.Storage(..first, publish: fn(path, condition, bytes) {
      case condition, string.ends_with(path, "/head") {
        port.Matching(_), True -> {
          let assert Ok(#(model.Receipt(decision: model.Accepted(_), ..), _)) =
            engine.alter_workspace(
              second,
              workspace_id,
              actor,
              remove,
              fn(view) {
                let ws = state.workspace(view)
                Ok(#(
                  account.Workspace(..ws, members: [
                    account.Membership(actor.user_id, account.Owner, 1),
                  ]),
                  Nil,
                ))
              },
            )
          first.publish(path, condition, bytes)
        }
        _, _ -> first.publish(path, condition, bytes)
      }
    })
  let assert Error(_) = engine.push(competing, workspace_id, editor, write)
  let assert Ok(Some(latest)) = state.probe(second, workspace_id)
  assert state.cursor(latest).seq == before.seq + 1
  assert state.members_rev(latest) == state.cursor(latest).seq
  let assert Error(_) = state.at_path(latest, "Private.md")
  Nil
}

pub fn lost_publication_and_unavailable_read_keep_outcome_unknown_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let change =
    batch(model.Idempotent("lost"), initial, [
      op(
        "tree",
        model.CreateFolder(
          "folder",
          model.Target("", 0),
          "Archive",
          model.Audience(state.members_rev(initial), 0),
        ),
      ),
    ])
  let offline = "fixture-offline"
  let fault =
    port.Storage(
      ..storage,
      read_head: fn(path) {
        case string.ends_with(path, "/head"), storage.stat(offline) {
          True, Ok(_) -> Error(port.ConnectionFailed("readback unavailable"))
          _, _ -> storage.read_head(path)
        }
      },
      publish: fn(path, condition, bytes) {
        let reply = storage.publish(path, condition, bytes)
        case reply, string.ends_with(path, "/head") {
          Ok(_), True -> {
            let assert Ok(_) = storage.write_atomic(offline, <<>>)
            Error(port.OutcomeUnknown("commit reply dropped"))
          }
          _, _ -> reply
        }
      },
    )
  let assert Error(problem.OutcomeUnknown(_)) =
    engine.push(fault, workspace_id, actor, change)
  let query =
    model.Query(change.key, change.digest, change.base, change.consumed)
  let assert Ok(model.Found(original)) =
    engine.status(storage, workspace_id, actor, query)
  assert engine.push(storage, workspace_id, actor, change) == Ok(original)
  assert state.cursor(initial).seq + 1 == original.cursor.seq
}

pub fn push_replay_requires_original_command_scope_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let rename =
    batch(model.Idempotent("rename"), initial, [
      op("rename", model.RenameWorkspace("Ideas", state.revision(initial))),
    ])
  let admin = model.Actor(..actor, scopes: [account.ScopeAdmin])
  let writer = model.Actor(..actor, scopes: [account.ScopeWrite])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as original) =
    engine.push(storage, workspace_id, admin, rename)
  let assert Error(problem.Forbidden(_)) =
    engine.push(storage, workspace_id, writer, rename)
  assert engine.push(storage, workspace_id, admin, rename) == Ok(original)
}

pub fn cancellation_and_in_flight_push_have_one_published_outcome_test() {
  let #(tree, first) = mem_storage.new()
  let second = mem_storage.storage(tree)
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(first, ws)
  let root = model.Target("", 0)
  let audience = model.Audience(state.members_rev(initial), 0)
  let create =
    batch(model.Replica("phone", 1), initial, [
      op("first-folder", model.CreateFolder("closed", root, "Closed", audience)),
    ])
  let query =
    model.Query(create.key, create.digest, create.base, create.consumed)
  let cancel_during_push =
    port.Storage(..first, publish: fn(path, condition, bytes) {
      case condition, string.ends_with(path, "/head") {
        port.Matching(_), True -> {
          let assert Ok(model.Receipt(decision: model.Cancelled, ..)) =
            engine.cancel(second, workspace_id, actor, query)
          first.publish(path, condition, bytes)
        }
        _, _ -> first.publish(path, condition, bytes)
      }
    })
  let assert Ok(model.Receipt(decision: model.Cancelled, ..) as cancelled) =
    engine.push(cancel_during_push, workspace_id, actor, create)
  assert engine.status(second, workspace_id, actor, query)
    == Ok(model.Found(cancelled))
  let assert Ok(Some(after_cancel)) = state.probe(first, workspace_id)
  assert state.cursor(after_cancel) == cancelled.cursor
  let assert Error(problem.Missing(_)) = state.at_path(after_cancel, "Closed")
  let next =
    model.Batch(
      ..batch(model.Replica("phone", 2), after_cancel, [
        op("second-folder", model.CreateFolder("open", root, "Open", audience)),
      ]),
      consumed: 1,
    )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..) as committed) =
    engine.push(first, workspace_id, actor, next)
  let late = model.Query(next.key, next.digest, next.base, next.consumed)
  assert engine.cancel(second, workspace_id, actor, late) == Ok(committed)
  let assert Ok(Some(after_commit)) = state.probe(second, workspace_id)
  assert state.cursor(after_commit) == committed.cursor
  let assert Ok(model.Object(id: "open", ..)) =
    state.at_path(after_commit, "Open")
  assert engine.status(second, workspace_id, actor, query) == Ok(model.Archived)
}

fn args(value: json.Json) {
  let assert Ok(fields) =
    json.parse(
      json.to_string(value),
      decode.dict(decode.string, decode.dynamic),
    )
  fields
}

fn pull_args(base: model.Cursor) {
  args(
    json.object([
      #("epoch", json.string(base.epoch)),
      #("after", json.int(base.seq)),
      #("commit_id", json.string(base.commit_id)),
    ]),
  )
}

fn snapshot_texts(response: json.Json) -> List(Option(String)) {
  let body = {
    use text <- decode.optional_field(
      "text",
      None,
      decode.optional(decode.string),
    )
    decode.success(text)
  }
  let entry = decode.field("body", body, decode.success)
  let page = decode.field("entries", decode.list(entry), decode.success)
  let assert Ok(texts) = json.parse(json.to_string(response), page)
  texts
}

fn received_reads(
  subject: process.Subject(String),
  acc: List(String),
) -> List(String) {
  case process.receive(subject, 0) {
    Ok(at) -> received_reads(subject, [at, ..acc])
    Error(_) -> acc
  }
}

pub fn snapshot_inline_page_batches_reads_and_respects_byte_budget_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let root = model.Target("", 0)
  let parent = model.Target("folder", 1)
  let audience = model.Audience(state.members_rev(initial), 0)
  let texts =
    list.repeat(Nil, 100)
    |> list.index_map(fn(_, index) { "第" <> int.to_string(index) <> "篇
" })
  let create =
    texts
    |> list.index_map(fn(text, index) {
      let id = "note-" <> int.to_string(index)
      op(
        id,
        model.CreateDocument(
          id,
          parent,
          id <> ".md",
          model.Inline(<<text:utf8>>),
          audience,
        ),
      )
    })
  let archive =
    op("z-folder", model.CreateFolder("folder", root, "Notes", audience))
  let seed = batch(model.Idempotent("notes"), initial, [archive, ..create])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, seed)

  let reads = process.new_subject()
  let keys = test_keys(storage)
  let counted =
    port.Storage(..storage, read_all: fn(at) {
      process.send(reads, at)
      storage.read_all(at)
    })
  let counted =
    port.Storage(..counted, read_head: fn(at) {
      assert at != signing.key_path
      counted.read_head(at)
    })
  let request = args(json.object([#("limit", json.int(500))]))
  let assert Ok(first) =
    wire.snapshot(counted, keys, workspace_id, actor, request, 1_048_576)
  let entries =
    json.parse(
      json.to_string(first),
      decode.field("entries", decode.list(decode.dynamic), decode.success),
    )
  let assert Ok(entries) = entries
  assert list.length(entries) == 100
  let doc_total =
    decode.field(
      "inventory",
      decode.field("documents", decode.int, decode.success),
      decode.success,
    )
  assert json.parse(json.to_string(first), doc_total) == Ok(100)
  let assert Ok(token) =
    json.parse(
      json.to_string(first),
      decode.field("next_page_token", decode.string, decode.success),
    )
  let assert Ok(pin) =
    json.parse(
      json.to_string(first),
      decode.field("snapshot", head.cursor_decoder(), decode.success),
    )
  let more =
    args(
      json.object([
        #("page_token", json.string(token)),
        #("snapshot", head.cursor_json(pin)),
      ]),
    )
  let assert Ok(_) =
    wire.snapshot(counted, keys, workspace_id, actor, more, 1_048_576)
  let reads = received_reads(reads, [])
  let pages = list.count(reads, string.contains(_, "/pages/"))
  let chunks = list.count(reads, string.contains(_, "/body/"))
  io.println(
    "snapshot two pages, 101 objects: "
    <> int.to_string(pages)
    <> " metadata page reads, "
    <> int.to_string(chunks)
    <> " body chunk reads",
  )
  assert pages < 24
  assert chunks == 0

  let assert Ok(Some(staged)) = state.probe(storage, workspace_id)
  let short = string.repeat("文", 1300)
  let long = string.repeat("文", 2000)
  let docs =
    batch(model.Idempotent("sizes"), staged, [
      op(
        "short",
        model.CreateDocument(
          "000-short",
          root,
          "Short.md",
          model.Inline(<<short:utf8>>),
          audience,
        ),
      ),
      op(
        "long",
        model.CreateDocument(
          "001-long",
          root,
          "Long.md",
          model.Inline(<<long:utf8>>),
          audience,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, docs)
  let two = args(json.object([#("limit", json.int(2))]))
  let assert Ok(large_page) =
    wire.snapshot(storage, test_keys(storage), workspace_id, actor, two, 16_384)
  assert snapshot_texts(large_page) == [Some(short), None]
  let assert Ok(small_page) =
    wire.snapshot(storage, test_keys(storage), workspace_id, actor, two, 4096)
  assert snapshot_texts(small_page) == [None, None]
  let assert Ok(pull) =
    wire.pull(
      storage,
      test_keys(storage),
      workspace_id,
      actor,
      pull_args(state.cursor(staged)),
      16_384,
    )
  let assert Ok(changes) =
    json.parse(
      json.to_string(pull),
      decode.field("commits", decode.list(decode.dynamic), decode.success),
    )
  assert list.length(changes) == 1
  let pull_total =
    decode.field("commits", decode.list(doc_total), decode.success)
  assert json.parse(json.to_string(pull), pull_total) == Ok([102])
  assert string.contains(json.to_string(pull), short)
  assert !string.contains(json.to_string(pull), long)
  let assert Ok(Some(latest)) = state.probe(storage, workspace_id)
  assert state.body(latest, "001-long") == Ok(<<long:utf8>>)
  let assert Ok(item) = state.object(latest, "000-short")
  let assert Ok(piece) = bit_array.slice(<<short:utf8>>, 1, 3)
  assert state.body_range(latest, item.id, item.body_hash, 1, 3) == Ok(piece)
}

pub fn stale_asset_remove_cannot_delete_republished_hash_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let audience = model.Audience(state.members_rev(initial), 0)
  let png = media_fixtures.decode(media_fixtures.png_37x21)
  let hash = stage.digest(png)
  let upload = "aabbccddeeff00112233445566778899"
  let assert Ok(scope) = stage.make(storage, workspace_id, actor.user_id)
  let authorize = fn(audience: stage.Audience) {
    let assert Ok(view) =
      state.current(storage, workspace_id, actor, account.Member)
    state.check_audience(view, audience.members_rev, audience.target)
  }
  let assert Ok(_) =
    stage.start(
      scope,
      upload,
      stage.Plan(
        stage.Asset,
        hash,
        bit_array.byte_size(png),
        stage.Audience(audience.members_rev, None),
      ),
      bit_array.byte_size(png),
      authorize,
    )
  let assert Ok(_) =
    stage.put_part(
      scope,
      upload,
      0,
      fn(_) { Ok(transport.Chunk(png, transport.no_body())) },
      authorize,
    )
  let assert Ok(_) = stage.seal(scope, upload, authorize)
  let publish = model.PublishAsset(upload, hash, "png", None, audience)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("add"), initial, [op("add", publish)]),
    )
  let assert Ok(Some(first)) = state.probe(storage, workspace_id)
  let remove = model.RemoveAsset(hash, "png", False)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("remove"), first, [op("remove", remove)]),
    )
  let assert Ok(Some(removed)) = state.probe(storage, workspace_id)
  let assert Error(problem.Missing(_)) = state.asset(removed, hash, "png")
  let assert Ok(old) =
    state.historical(storage, workspace_id, actor, state.cursor(first))
  let assert Ok(original) = state.asset(old, hash, "png")
  assert original.width == Some(37)
  assert original.height == Some(21)
  let raw = port.scoped(storage, account.workspace_files(workspace_id))
  assert raw.read_all(original.payload_path) == Ok(png)
  let assert Ok(changes) =
    wire.pull(
      storage,
      test_keys(storage),
      workspace_id,
      actor,
      pull_args(state.cursor(initial)),
      32_768,
    )
  let pin = state.cursor(first)
  assert string.contains(
    json.to_string(changes),
    "/assets/"
      <> hash
      <> ".png?epoch="
      <> pin.epoch
      <> "&seq="
      <> int.to_string(pin.seq)
      <> "&commit_id="
      <> pin.commit_id,
  )
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("add-again"), removed, [op("add-again", publish)]),
    )
  let stale =
    batch(model.Idempotent("stale-remove"), first, [op("stale-remove", remove)])
  let assert Ok(model.Receipt(
    decision: model.Rejected("asset was published after the request cursor"),
    ..,
  )) = engine.push(storage, workspace_id, actor, stale)
  let assert Ok(Some(latest)) = state.probe(storage, workspace_id)
  assert state.asset(latest, hash, "png") == Ok(original)
}

pub fn oversized_wire_receipt_is_rejected_before_publication_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let commands =
    list.repeat(Nil, 32)
    |> list.index_map(fn(_, index) {
      let id = "folder-" <> int.to_string(index)
      op(
        id,
        model.CreateFolder(
          id,
          model.Target("", 0),
          id,
          model.Audience(state.members_rev(initial), 0),
        ),
      )
    })
  let encoded = digest.encode(commands) |> bit_array.to_string
  let assert Ok(encoded) = encoded
  let input =
    "{\"replica_id\":\"phone\",\"batch_id\":1,\"cursor\":"
    <> json.to_string(head.cursor_json(state.cursor(initial)))
    <> ",\"digest\":\""
    <> engine.digest(commands)
    <> "\",\"operations\":"
    <> encoded
    <> "}"
  let assert Ok(request) =
    json.parse(input, decode.dict(decode.string, decode.dynamic))
  let budget = string.code_unit_size(input)
  assert budget > 1024
  let assert Error(problem.Invalid(
    "sync response exceeds the deployment page budget",
  )) = wire.push(storage, workspace_id, actor, request, budget, fn(_) { Nil })
  let assert Ok(Some(unchanged)) = state.probe(storage, workspace_id)
  assert state.cursor(unchanged) == state.cursor(initial)
  let assert Ok(status) =
    wire.status(storage, workspace_id, actor, request, budget)
  assert json.to_string(status) == "{\"status\":\"not_found\"}"
  let assert Ok(accepted) =
    wire.push(storage, workspace_id, actor, request, 65_536, fn(_) { Nil })
  let size = string.code_unit_size(json.to_string(accepted))
  assert size > budget
  let assert Ok(status) =
    wire.status(storage, workspace_id, actor, request, size)
  assert json.to_string(status) == json.to_string(accepted)
}

fn history_args(id: String, before: Option(Int), pin: Option(model.Cursor)) {
  args(
    json.object([
      #(
        "history",
        json.object([
          #("object_id", json.string(id)),
          #("generation", json.int(1)),
          #("before", json.nullable(before, json.int)),
        ]),
      ),
      #("snapshot", json.nullable(pin, head.cursor_json)),
      #("limit", json.int(1)),
    ]),
  )
}

pub fn history_uses_stable_id_and_revision_across_move_reuse_rotation_and_revocation_test() {
  let #(_, storage) = mem_storage.new()
  let admin = owner()
  let writer =
    model.Actor("usr_WRITER", [account.ScopeRead, account.ScopeWrite], fn() {
      Ok(Nil)
    })
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      admin.user_id,
      1,
      [
        account.Membership(admin.user_id, account.Owner, 1),
        account.Membership(writer.user_id, account.Member, 1),
      ],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let a = model.Audience(state.members_rev(initial), 0)
  let root = model.Target("", 0)
  let target = model.Target("original", 1)
  let device = "private_replica_device_id"
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      writer,
      batch(model.Replica(device, 1), initial, [
        op(
          "create-original",
          model.CreateDocument(
            target.id,
            root,
            "A.md",
            model.Inline(<<"原稿\r\n":utf8>>),
            a,
          ),
        ),
      ]),
    )
  let assert Ok(Some(first)) = state.probe(storage, workspace_id)
  let assert Ok(original) = state.object(first, target.id)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      admin,
      batch(model.Idempotent("reuse"), first, [
        op(
          "rename-original",
          model.Move(target, original.location_rev, root, "B.md", a),
        ),
        op(
          "reuse-original-path",
          model.CreateDocument(
            "replacement",
            root,
            "A.md",
            model.Inline(<<"replacement">>),
            a,
          ),
        ),
      ]),
    )
  let assert Ok(Some(moved)) = state.probe(storage, workspace_id)
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      writer,
      batch(model.Replica(device, 2), moved, [
        op(
          "edit-original",
          model.Write(
            target,
            original.content_rev,
            model.Inline(<<"新稿\n":utf8>>),
            a,
          ),
        ),
      ]),
    )
  let assert Ok(Some(written)) = state.probe(storage, workspace_id)
  let assert Ok(rotated) =
    engine.rotate(storage, workspace_id, state.cursor(written))
  let assert Ok(latest) =
    wire.snapshot(
      storage,
      test_keys(storage),
      workspace_id,
      writer,
      history_args(target.id, None, None),
      65_536,
    )
  let latest = json.to_string(latest)
  let history_pin =
    decode.field("snapshot", head.cursor_decoder(), decode.success)
  let version_cursors =
    decode.field(
      "versions",
      decode.list(decode.field("cursor", head.cursor_decoder(), decode.success)),
      decode.success,
    )
  assert state.cursor(written).epoch != state.cursor(rotated).epoch
  assert json.parse(latest, history_pin) == Ok(state.cursor(rotated))
  assert json.parse(latest, version_cursors) == Ok([state.cursor(written)])
  let assert Ok(kind) =
    json.parse(latest, decode.field("kind", decode.string, decode.success))
  assert kind == "document_history"
  assert string.contains(latest, "新稿")
  assert !string.contains(latest, "replacement")
  assert !string.contains(latest, device)
  assert string.contains(latest, writer.user_id)
  let assert Ok(before) =
    json.parse(latest, decode.field("next_before", decode.int, decode.success))
  assert before == state.cursor(written).seq
  let more = history_args(target.id, Some(before), Some(state.cursor(rotated)))
  let assert Ok(previous) =
    wire.snapshot(
      storage,
      test_keys(storage),
      workspace_id,
      writer,
      more,
      65_536,
    )
  let previous = json.to_string(previous)
  assert json.parse(previous, history_pin) == Ok(state.cursor(rotated))
  let assert Ok([published_cursor]) = json.parse(previous, version_cursors)
  assert published_cursor == state.cursor(first)
  let assert Ok(published_view) =
    state.historical(storage, workspace_id, writer, published_cursor)
  assert state.body_range(
      published_view,
      original.id,
      original.body_hash,
      0,
      original.size,
    )
    == Ok(<<"原稿\r\n":utf8>>)
  io.println(
    "history pagination preserved the new snapshot epoch and both original version cursors",
  )
  assert string.contains(previous, "原稿")
  assert !string.contains(previous, "新稿")
  assert string.contains(previous, "\"next_before\":null")
  let device_field =
    decode.field(
      "versions",
      decode.list(decode.field("device_label", decode.string, decode.success)),
      decode.success,
    )
  let assert Ok([label]) = json.parse(latest, device_field)
  assert string.length(label) == 10
  assert json.parse(previous, device_field) == Ok([label])
  let ending =
    model.Query(
      model.Idempotent("revoke"),
      stage.digest(<<"revoke writer">>),
      state.cursor(rotated),
      0,
    )
  let assert Ok(_) =
    engine.alter_workspace(storage, workspace_id, admin, ending, fn(view) {
      let current = state.workspace(view)
      Ok(#(
        account.Workspace(..current, members: [
          account.Membership(admin.user_id, account.Owner, 1),
        ]),
        Nil,
      ))
    })
  let assert Error(problem.Missing(_)) =
    wire.snapshot(
      storage,
      test_keys(storage),
      workspace_id,
      writer,
      more,
      65_536,
    )
}

fn change_test_members(
  storage: port.Storage,
  actor: model.Actor,
  view: state.View,
  change: String,
  members: List(account.Membership),
) -> state.View {
  let query =
    model.Query(
      model.Idempotent(change),
      stage.digest(<<change:utf8>>),
      state.cursor(view),
      0,
    )
  let assert Ok(#(model.Receipt(decision: model.Accepted(_), ..), _)) =
    engine.alter_workspace(storage, workspace_id, actor, query, fn(view) {
      let prior = state.workspace(view)
      Ok(#(account.Workspace(..prior, members:), Nil))
    })
  let assert Ok(Some(latest)) = state.probe(storage, workspace_id)
  latest
}

pub fn pages_of_a_pinned_view_continue_while_members_change_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let guest = model.Actor(..actor, user_id: "usr_GUEST")
  let owner_member = account.Membership(actor.user_id, account.Owner, 7)
  let guest_member = account.Membership(guest.user_id, account.Member, 7)
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [owner_member],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let audience = model.Audience(state.members_rev(initial), 0)
  let documents =
    list.map(["a", "b"], fn(id) {
      op(
        id,
        model.CreateDocument(
          id,
          model.Target("", 0),
          id <> ".md",
          model.Inline(<<id:utf8>>),
          audience,
        ),
      )
    })
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("seed"), initial, documents),
    )
  let assert Ok(Some(before)) = state.probe(storage, workspace_id)
  let next = decode.field("next_page_token", decode.string, decode.success)
  let ids =
    decode.field(
      "entries",
      decode.list(decode.field("object_id", decode.string, decode.success)),
      decode.success,
    )
  let changed =
    decode.field(
      "commits",
      decode.list(decode.field(
        "changes",
        decode.list(decode.field("object_id", decode.string, decode.success)),
        decode.success,
      )),
      decode.success,
    )
  let keys = test_keys(storage)
  let checked =
    port.Storage(..storage, read_head: fn(at) {
      assert at != signing.key_path
      storage.read_head(at)
    })
  let snapshot = fn(actor, token) {
    wire.snapshot(
      checked,
      keys,
      workspace_id,
      actor,
      args(
        json.object([
          #("limit", json.int(1)),
          #("snapshot", head.cursor_json(state.cursor(before))),
          #("page_token", json.nullable(token, json.string)),
        ]),
      ),
      65_536,
    )
  }
  let pull = fn(actor, token) {
    wire.pull(
      checked,
      keys,
      workspace_id,
      actor,
      args(
        json.object([
          #("epoch", json.string(state.cursor(initial).epoch)),
          #("after", json.int(state.cursor(initial).seq)),
          #("commit_id", json.string(state.cursor(initial).commit_id)),
          #("through", head.cursor_json(state.cursor(before))),
          #("limit", json.int(1)),
          #("page_token", json.nullable(token, json.string)),
        ]),
      ),
      65_536,
    )
  }
  let assert Ok(first) = snapshot(actor, None)
  let assert Ok(["a"]) = json.parse(json.to_string(first), ids)
  let assert Ok(token) = json.parse(json.to_string(first), next)
  let assert Ok(pulled) = pull(actor, None)
  assert json.parse(json.to_string(pulled), changed) == Ok([["a"]])
  let assert Ok(pull_token) = json.parse(json.to_string(pulled), next)
  let assert Error(problem.Missing(_)) = snapshot(guest, Some(token))

  let joined =
    change_test_members(storage, actor, before, "join", [
      owner_member,
      guest_member,
    ])
  let assert Ok(second) = snapshot(actor, Some(token))
  assert json.parse(json.to_string(second), ids) == Ok(["b"])
  let assert Ok(rest) = pull(actor, Some(pull_token))
  assert json.parse(json.to_string(rest), changed) == Ok([["b"]])

  // The token of one member is of no use to another, and a removed member has none.
  let assert Error(problem.Invalid(_)) = snapshot(guest, Some(token))
  let assert Error(problem.Invalid(_)) = pull(guest, Some(pull_token))
  let assert Ok(page) = snapshot(guest, None)
  let assert Ok(their_token) = json.parse(json.to_string(page), next)
  let assert Ok(page) = pull(guest, None)
  let assert Ok(their_pull_token) = json.parse(json.to_string(page), next)
  let _ = change_test_members(storage, actor, joined, "remove", [owner_member])
  let assert Error(problem.Missing(_)) = snapshot(guest, Some(their_token))
  let assert Error(problem.Missing(_)) = pull(guest, Some(their_pull_token))
  let assert Ok(_) = snapshot(actor, Some(token))
  let assert Ok(_) = pull(actor, Some(pull_token))
}

pub fn member_audience_proves_shrink_but_remembers_rejoin_and_role_expansion_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let owner_member = account.Membership(actor.user_id, account.Owner, 7)
  let guest = account.Membership("usr_GUEST", account.Member, 7)
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [owner_member, guest],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let original = state.members_rev(initial)
  let visible = model.Audience(original, 0)
  let root = model.Target("", 0)
  let seed =
    batch(model.Idempotent("seed"), initial, [
      op(
        "seed-a",
        model.CreateDocument(
          "a",
          root,
          "A.md",
          model.Inline(<<"A\n">>),
          visible,
        ),
      ),
      op(
        "seed-b",
        model.CreateDocument(
          "b",
          root,
          "B.md",
          model.Inline(<<"B\n">>),
          visible,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, seed)
  let assert Ok(Some(before)) = state.probe(storage, workspace_id)

  let shrink =
    change_test_members(storage, actor, before, "remove-guest", [owner_member])
  assert state.members_expanded_rev(shrink) == Ok(original)
  assert state.check_audience(shrink, original, Some(#("a", 0))) == Ok(Nil)

  // Use the exact original membership, including joined_at and role.
  let rejoined =
    change_test_members(storage, actor, shrink, "rejoin-guest", [
      owner_member,
      guest,
    ])
  let rejoin_revision = state.members_rev(rejoined)
  assert state.members_expanded_rev(rejoined) == Ok(rejoin_revision)
  assert state.check_audience(rejoined, original, Some(#("a", 0)))
    == Error(problem.Conflict("workspace audience changed"))
  let assert Ok(document) = state.object(rejoined, "a")
  let stale =
    batch(model.Idempotent("offline-write"), before, [
      op(
        "offline-write",
        model.Write(
          model.Target("a", 1),
          document.content_rev,
          model.Inline(<<"kept locally">>),
          visible,
        ),
      ),
    ])
  let assert Ok(model.Receipt(
    decision: model.Rejected("workspace audience changed"),
    ..,
  )) = engine.push(storage, workspace_id, actor, stale)

  let admin = account.Membership(..guest, role: account.Admin)
  let promoted =
    change_test_members(storage, actor, rejoined, "promote", [
      owner_member,
      admin,
    ])
  let restored =
    change_test_members(storage, actor, promoted, "restore-role", [
      owner_member,
      guest,
    ])
  let promoted_rev = state.members_rev(promoted)
  assert state.check_audience(restored, rejoin_revision, None)
    == Error(problem.Conflict("workspace audience changed"))
  assert state.check_audience(restored, promoted_rev, Some(#("b", 0)))
    == Ok(Nil)

  let active = model.Audience(state.members_rev(restored), 0)
  let sharing =
    batch(model.Idempotent("share-a"), restored, [
      op(
        "share-a",
        model.OpenShare(
          model.Target("a", 1),
          "intent_48f22776ac5832093544f67e",
          document.content_rev,
          active,
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, sharing)
  let assert Ok(Some(shared)) = state.probe(storage, workspace_id)
  assert state.members_expanded_rev(shared) == Ok(promoted_rev)
  assert state.check_audience(shared, promoted_rev, Some(#("b", 0))) == Ok(Nil)
  assert state.check_audience(shared, promoted_rev, Some(#("a", 0)))
    == Error(problem.Conflict("share audience changed"))
  let assert Ok(page) =
    wire.snapshot(
      storage,
      test_keys(storage),
      workspace_id,
      actor,
      args(json.object([])),
      65_536,
    )
  let exposed = decode.field("members_expanded_rev", decode.int, decode.success)
  assert json.parse(json.to_string(page), exposed) == Ok(promoted_rev)
}

pub fn document_audience_allows_only_proven_shrink_even_after_a_share_is_revoked_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let ws =
    account.Workspace(
      workspace_id,
      "Notebook",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(initial) = engine.initialize(storage, ws)
  let members = state.members_rev(initial)
  let seed =
    batch(model.Idempotent("seed"), initial, [
      op(
        "seed",
        model.CreateDocument(
          "doc",
          model.Target("", 0),
          "A.md",
          model.Inline(<<"old">>),
          model.Audience(members, 0),
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, seed)
  let assert Ok(Some(private)) = state.probe(storage, workspace_id)
  let assert Ok(item) = state.object(private, "doc")
  let target = model.Target(item.id, item.generation)
  let publish =
    batch(model.Idempotent("share"), private, [
      op(
        "share",
        model.OpenShare(
          target,
          "intent_48f22776ac5832093544f67e",
          item.content_rev,
          model.Audience(members, item.share_rev),
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted([outcome]), ..)) =
    engine.push(storage, workspace_id, actor, publish)
  let assert Some(token) = outcome.token
  let assert Ok(Some(public)) = state.probe(storage, workspace_id)
  let assert Ok(exposed) = state.object(public, item.id)
  assert exposed.share_expanded_rev == exposed.share_rev
  let close =
    batch(model.Idempotent("revoke"), public, [
      op("revoke", model.RevokeShare(token, target, exposed.share_rev)),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, close)
  let assert Ok(Some(revoked)) = state.probe(storage, workspace_id)
  let assert Ok(latest) = state.object(revoked, item.id)
  assert latest.share_rev > exposed.share_rev
  assert latest.share_expanded_rev == exposed.share_rev
  assert state.check_audience(
      revoked,
      members,
      Some(#(item.id, exposed.share_rev)),
    )
    == Ok(Nil)
  assert state.check_audience(
      revoked,
      members,
      Some(#(item.id, item.share_rev)),
    )
    == Error(problem.Conflict("share audience changed"))
  let allowed =
    batch(model.Idempotent("allowed"), public, [
      op(
        "allowed",
        model.Write(
          target,
          item.content_rev,
          model.Inline(<<"reviewed under public scope">>),
          model.Audience(members, exposed.share_rev),
        ),
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(storage, workspace_id, actor, allowed)
  let assert Ok(Some(current)) = state.probe(storage, workspace_id)
  let assert Ok(edited) = state.object(current, item.id)
  let stale =
    batch(model.Idempotent("stale"), private, [
      op(
        "stale",
        model.Write(
          target,
          edited.content_rev,
          model.Inline(<<"frozen before exposure">>),
          model.Audience(members, item.share_rev),
        ),
      ),
    ])
  let assert Ok(model.Receipt(
    decision: model.Rejected("share audience changed"),
    ..,
  )) = engine.push(storage, workspace_id, actor, stale)
  let assert Ok(page) =
    wire.snapshot(
      storage,
      test_keys(storage),
      workspace_id,
      actor,
      args(json.object([])),
      65_536,
    )
  let boundary =
    decode.field(
      "entries",
      decode.list(decode.field("share_expanded_rev", decode.int, decode.success)),
      decode.success,
    )
  assert json.parse(json.to_string(page), boundary) == Ok([exposed.share_rev])
}

fn fence_legacy(root: port.Storage) -> workspace_record.Origin {
  let actor = owner()
  let workspace =
    account.Workspace(
      workspace_id,
      "Legacy workspace",
      actor.user_id,
      1,
      [account.Membership(actor.user_id, account.Owner, 1)],
      [],
    )
  let assert Ok(Nil) = root.mkdir_p(".kozo/workspaces")
  let assert Ok(Nil) =
    root.write_atomic(
      account.workspace_path(workspace.id),
      workspace
        |> account.workspace_to_json
        |> json.to_string
        |> bit_array.from_string,
    )
  let assert Ok(workspace_record.Migrating(origin)) =
    workspace_record.fence(control.new(root), workspace)
  origin
}

pub fn append_candidate_resumes_and_refuses_to_mix_sources_test() {
  let directory = support.tmp_dir()
  let assert Ok(first) = local_fs.open(directory)
  let assert Ok(second) = local_fs.open(directory)
  let first = port.Storage(..first, publication: port.AppendOnly)
  let second = port.Storage(..second, publication: port.AppendOnly)
  let origin = fence_legacy(first)
  let lost_reply =
    port.Storage(..first, publish: fn(path, condition, bytes) {
      let outcome = first.publish(path, condition, bytes)
      case outcome, string.ends_with(path, "/migration/slots/2") {
        Ok(_), True -> Error(port.OutcomeUnknown("checkpoint reply dropped"))
        _, _ -> outcome
      }
    })
  let source = stage.digest(<<"original manifest">>)
  let altered = stage.digest(<<"modified manifest">>)
  let assert Ok(candidate) =
    engine.prepare_migration(lost_reply, origin, source)
  let assert Ok(competing) = engine.prepare_migration(second, origin, source)
  let assert Ok(candidate) =
    engine.import_items(candidate, [
      model.ImportFolder("legacy-folder", "", "Notes"),
    ])
  let assert Ok(_) = engine.checkpoint_migration(candidate)
  let assert Ok(competing) =
    engine.import_items(competing, [
      model.ImportFolder("different-folder", "", "Different"),
    ])
  assert engine.checkpoint_migration(competing)
    == Error(problem.Conflict("migration_checkpoint_advanced"))
  assert engine.prepare_migration(second, origin, altered)
    == Error(problem.Conflict("migration_source_changed"))
  assert state.probe(second, workspace_id) == Ok(None)
  let assert Ok(resumed) = engine.prepare_migration(second, origin, source)
  assert engine.migration_offset(resumed) == 1
  let original = <<
    "旧笔记
":utf8,
  >>
  let folder = model.ImportFolder("nested-folder", "legacy-folder", "Nested")
  let doc =
    model.ImportDocument(
      "legacy-doc",
      "nested-folder",
      "Example.md",
      original,
      9,
    )
  let duplicate =
    model.ImportDocument(
      "other-doc",
      "nested-folder",
      "Example.md",
      original,
      9,
    )
  let assert Error(problem.Conflict("name already used")) =
    engine.import_items(resumed, [folder, doc, duplicate])
  let assert Ok(resumed) = engine.import_items(resumed, [folder, doc])
  let assert Ok(candidate) = engine.finish_migration(resumed)
  let candidate = engine.prepared_view(candidate)
  assert state.body(candidate, "legacy-doc") == Ok(original)
  assert state.probe(first, workspace_id) == Ok(None)
  let location = candidate.location
  let assert Error(problem.Conflict(_)) =
    engine.activate_migration(second, origin, location)
  let assert Ok(_) =
    workspace_record.verify_candidate(control.new(first), origin, location)
  let assert Ok(active) = engine.activate_migration(second, origin, location)
  assert state.body(active, "legacy-doc") == Ok(original)
  assert state.path_of(active, "legacy-doc") == Ok("Notes/Nested/Example.md")
  let assert Ok(replayed) = engine.activate_migration(first, origin, location)
  assert state.cursor(replayed) == state.cursor(active)
}

pub fn migrated_broken_ref_stays_private_when_original_is_added_test() {
  let #(_, storage) = mem_storage.new()
  let origin = fence_legacy(storage)
  let actor = owner()
  let png = media_fixtures.decode(media_fixtures.png_37x21)
  let hash = stage.digest(png)
  let link = "![old reference](" <> media.path_of(hash, "png") <> ")"
  let original = <<link:utf8>>
  let assert Ok(candidate) =
    engine.prepare_migration(storage, origin, stage.digest(original))
  let assert Ok(candidate) =
    engine.import_items(candidate, [
      model.ImportDocument("legacy-doc", "", "Example.md", original, 8),
    ])
  let assert Ok(candidate) = engine.finish_migration(candidate)
  let location = engine.prepared_view(candidate).location
  let assert Ok(_) =
    workspace_record.verify_candidate(control.new(storage), origin, location)
  let assert Ok(initial) = engine.activate_migration(storage, origin, location)
  assert state.body(initial, "legacy-doc") == Ok(original)
  let assert Ok(doc) = state.object(initial, "legacy-doc")
  assert state.document_missing_asset(initial, doc.id, hash, "png") == Ok(True)
  let audience = model.Audience(state.members_rev(initial), doc.share_rev)
  let invalid =
    op(
      "create_missing",
      model.CreateDocument(
        "new-doc",
        model.Target("", 0),
        "New.md",
        model.Inline(original),
        audience,
      ),
    )
  let assert Error(problem.PreconditionRequired("missing_objects")) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("create_missing"), initial, [invalid]),
    )
  let upload = "aabbccddeeff00112233445566778899"
  let assert Ok(scope) = stage.make(storage, workspace_id, actor.user_id)
  let authorize = fn(audience: stage.Audience) {
    let assert Ok(view) =
      state.current(storage, workspace_id, actor, account.Member)
    state.check_audience(view, audience.members_rev, audience.target)
  }
  let assert Ok(_) =
    stage.start(
      scope,
      upload,
      stage.Plan(
        stage.Asset,
        hash,
        bit_array.byte_size(png),
        stage.Audience(audience.members_rev, None),
      ),
      bit_array.byte_size(png),
      authorize,
    )
  let assert Ok(_) =
    stage.put_part(
      scope,
      upload,
      0,
      fn(_) { Ok(transport.Chunk(png, transport.no_body())) },
      authorize,
    )
  let assert Ok(_) = stage.seal(scope, upload, authorize)
  let target = model.Target(doc.id, doc.generation)
  let changed = link <> "
Some more text"
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("broken_ref_edit"), initial, [
        op(
          "publish_original",
          model.PublishAsset(upload, hash, "png", None, audience),
        ),
        op(
          "edit_legacy",
          model.Write(
            target,
            doc.content_rev,
            model.Inline(<<changed:utf8>>),
            audience,
          ),
        ),
      ]),
    )
  let assert Ok(latest) = state.require_view(storage, workspace_id)
  let assert Ok(_) = state.asset(latest, hash, "png")
  assert state.body(latest, doc.id) == Ok(<<changed:utf8>>)
  assert state.document_missing_asset(latest, doc.id, hash, "png") == Ok(True)
  assert state.document_references_asset(latest, doc.id, hash, "png")
    == Ok(False)
}

pub fn rename_workspace_validates_and_normalizes_names_test() {
  let #(_, storage) = mem_storage.new()
  let actor = owner()
  let assert Ok(initial) =
    engine.initialize(
      storage,
      account.Workspace(
        id: workspace_id,
        name: "Old",
        created_by: actor.user_id,
        members: [account.Membership(actor.user_id, account.Owner, 1)],
        invites: [],
        created_at: 1,
      ),
    )
  let long =
    model.RenameWorkspace(string.repeat("a", 101), state.revision(initial))
  let assert Error(problem.Invalid(_)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("long"), initial, [op("long", long)]),
    )
  let name = model.RenameWorkspace("  New  ", state.revision(initial))
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      storage,
      workspace_id,
      actor,
      batch(model.Idempotent("name"), initial, [op("name", name)]),
    )
  let assert Ok(Some(view)) = state.probe(storage, workspace_id)
  assert state.workspace(view).name == "New"
}
