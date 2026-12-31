import gleam/bit_array
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/password
import kozo/auth/session
import kozo/auth/tokens
import kozo/auth/users
import kozo/maintenance/backup
import kozo/maintenance/capture
import kozo/maintenance/legacy
import kozo/maintenance/restore
import kozo/maintenance/tree
import kozo/maintenance/upgrade
import kozo/mem_storage
import kozo/storage/port
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/store/workspace_record
import kozo/support
import kozo/sync/reachability
import kozo/sync/state

fn fixture() {
  let #(tree, root) = mem_storage.new()
  let services = support.services_on(root, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 45, "Lin")
  let ctx = support.ctx(services, pair)
  let assert Some(user) = ctx.user
  #(tree, root, services, ctx, user)
}

pub fn captures_one_head_and_preserves_pending_and_published_receipts_test() {
  let #(tree, root, _, ctx, user) = fixture()
  let assert [workspace] = user.workspace_ids
  let assert Ok(issued) =
    tokens.create_once(ctx, "Writer", model.all_scopes, None, "issued")
  let reserved =
    model.Workspace(
      "ws_RESERVED",
      "Reserved",
      user.id,
      1,
      [model.Membership(user.id, model.Owner, 1)],
      [],
    )
  let pending = model.operation_path(user.id, "workspace_create", "pending")
  mem_storage.plant(
    tree,
    pending,
    json.to_string(model.workspace_to_json(reserved)),
  )
  let assert Ok(Some(expected)) = state.probe(root, workspace)
  let #(markers, _) = mem_storage.new()
  let source =
    port.Storage(..root, read_head: fn(at) {
      case string.ends_with(at, "/head") {
        True -> {
          let assert Error(port.NotFound) =
            mem_storage.storage(markers).stat("read")
          mem_storage.plant(markers, "read", "yes")
          root.read_head(at)
        }
        False -> root.read_head(at)
      }
    })
  let #(_, target) = mem_storage.new()
  let assert Ok(capture.Pinned([view], [])) = capture.pin(source, target)
  assert state.cursor(view) == state.cursor(expected)
  assert target.read_all(pending) == root.read_all(pending)
  let receipt = model.operation_path(user.id, "token_create", "issued")
  assert target.read_all(receipt) == root.read_all(receipt)
  let token = model.token_path(issued.token.hash)
  assert target.read_all(token) == root.read_all(token)
}

pub fn retries_a_session_group_when_a_new_key_appears_test() {
  let #(tree, root, services, _, user) = fixture()
  let ttl = session.Lifetimes(900_000, 86_400_000)
  let source =
    port.Storage(..root, list: fn(at) {
      let result = root.list(at)
      case at, root.stat("new-session") {
        ".kozo/sessions", Error(port.NotFound) -> {
          let assert Ok(pair) =
            session.start(services.control, services.keys, user.id, ttl)
          mem_storage.plant(tree, "new-session", id.sha256_hex(pair.refresh))
          result
        }
        _, _ -> result
      }
    })
  let #(_, target) = mem_storage.new()
  let assert Ok(_) = capture.pin(source, target)
  let assert Ok(bytes) = root.read_all("new-session")
  let assert Ok(hash) = bit_array.to_string(bytes)
  let at = model.session_path(hash)
  let assert Ok(Some(found)) =
    control.read(control.new(target), at, model.session_decoder())
  assert found.user_id == user.id
}

pub fn refuses_a_changed_password_even_at_the_same_length_test() {
  let #(tree, root, _, _, _) = fixture()
  mem_storage.plant(tree, password.path, "old\n")
  let source =
    port.Storage(..root, read_all: fn(at) {
      let result = root.read_all(at)
      case at {
        ".kozo/password" -> mem_storage.plant(tree, at, "new\n")
        _ -> Nil
      }
      result
    })
  let #(_, target) = mem_storage.new()
  let assert Error("instance password changed during snapshot; retry") =
    capture.pin(source, target)
}

pub fn keeps_frozen_legacy_bytes_and_refuses_a_workspace_in_migration_test() {
  let #(tree, root, services, _, user) = fixture()
  let ws =
    model.Workspace(
      "ws_LEGACY",
      "Legacy",
      user.id,
      1,
      [model.Membership(user.id, model.Owner, 1)],
      [],
    )
  let assert Ok(_) =
    users.update(services.control, user.id, fn(user) {
      Ok(model.User(..user, workspace_ids: [ws.id, ..user.workspace_ids]))
    })
  let registration = model.workspace_path(ws.id)
  mem_storage.plant(
    tree,
    registration,
    json.to_string(model.workspace_to_json(ws)),
  )
  let raw = model.workspace_files(ws.id) <> "/.trash/original.bin"
  mem_storage.plant(tree, raw, "Opaque original\r\n")
  let #(_, target) = mem_storage.new()
  let assert Ok(capture.Pinned([_], ["ws_LEGACY"])) = capture.pin(root, target)
  assert target.read_all(raw) == Ok(<<"Opaque original\r\n">>)
  let assert Ok(upgrade.Pending) = upgrade.advance(services.control, ws.id)
  let #(_, target) = mem_storage.new()
  let assert Error("workspace ws_LEGACY is migrating; retry after activation") =
    capture.pin(root, target)
}

pub fn restores_originals_from_a_workspace_migrated_by_the_old_cli_test() {
  let #(_, root, _, _, user) = fixture()
  let assert [workspace] = user.workspace_ids
  let assert Ok(view) = state.require_view(root, workspace)
  let digest = id.sha256_hex("old CLI approval")
  // The old CLI published a digest in the registration, with neither
  // a permanent origin pin nor a candidate manifest directory.
  let registration =
    json.object([
      #("v", json.int(1)),
      #("id", json.string(workspace)),
      #("registration", json.string("sync_v1")),
      #("namespace", json.string(view.location.namespace)),
      #("format", json.string("head")),
      #("migration", json.string(digest)),
    ])
  let assert Ok(Nil) =
    root.write_atomic(
      model.workspace_path(workspace),
      bit_array.from_string(json.to_string(registration)),
    )
  let original = <<"# Original Markdown\r\n\r\nVerbatim  \r\n">>
  let raw_source = legacy.source(root, workspace)
  let assert Ok(Nil) = raw_source.write_atomic("Original.md", original)
  let assert Error(port.NotFound) = view.publication.stat("migration")
  let assert Error(port.NotFound) =
    root.stat(workspace_record.pinned_path(workspace))

  let #(_, archive) = mem_storage.new()
  let assert Ok(_) =
    backup.seal_snapshot(archive, fn(target) {
      use pinned <- result.try(capture.pin(root, target))
      let assert capture.Pinned([view], []) = pinned
      reachability.snapshot(view, target, fn(at, size, sha256) {
        tree.copy_file(root, at, target, at, size, sha256)
      })
    })
  let #(_, restored) = mem_storage.new()
  let assert Ok(_) = backup.restore(archive, restored, restore.finish)
  assert legacy.source(restored, workspace).read_all("Original.md")
    == Ok(original)
  let assert Ok(reopened) = state.require_view(restored, workspace)
  assert reopened.location.migration == Some(digest)
  assert state.cursor(reopened).epoch != state.cursor(view).epoch
}

pub fn rejects_an_automatically_migrated_workspace_missing_its_manifest_test() {
  let #(tree, root, services, _, user) = fixture()
  let ws =
    model.Workspace(
      "ws_ARCHIVED",
      "Archived",
      user.id,
      1,
      [model.Membership(user.id, model.Owner, 1)],
      [],
    )
  let assert Ok(_) =
    users.update(services.control, user.id, fn(user) {
      Ok(model.User(..user, workspace_ids: [ws.id, ..user.workspace_ids]))
    })
  mem_storage.plant(
    tree,
    model.workspace_path(ws.id),
    json.to_string(model.workspace_to_json(ws)),
  )
  let raw = legacy.source(root, ws.id)
  let assert Ok(Nil) = raw.mkdir_p("")
  let assert Ok(Nil) = raw.write_atomic("invalid.md", <<255>>)
  let assert Ok(upgrade.Pending) = upgrade.advance(services.control, ws.id)
  let assert Ok(upgrade.Pending) = upgrade.advance(services.control, ws.id)
  let assert Ok(upgrade.Ready(view)) = upgrade.advance(services.control, ws.id)

  let #(_, target) = mem_storage.new()
  let assert Ok(capture.Pinned([_, _], [])) = capture.pin(root, target)
  assert legacy.source(target, ws.id).read_all("invalid.md") == Ok(<<255>>)
  let manifest = "migration/source.json"
  let assert Ok(Nil) = view.publication.delete(manifest)
  let #(_, target) = mem_storage.new()
  let assert Error(message) = capture.pin(root, target)
  assert string.contains(message, manifest)
}

pub fn refuses_a_published_member_missing_from_the_user_index_test() {
  let #(_, root, services, _, user) = fixture()
  let assert [workspace] = user.workspace_ids
  let assert Ok(_) =
    users.update(services.control, user.id, fn(user) {
      Ok(model.User(..user, workspace_ids: []))
    })
  let #(_, target) = mem_storage.new()
  let assert Error(message) = capture.pin(root, target)
  assert message
    == "workspace " <> workspace <> " is missing from a member's user index"
}
