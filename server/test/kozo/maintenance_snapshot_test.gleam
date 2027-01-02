import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/auth/context
import kozo/auth/users
import kozo/config
import kozo/maintenance/cli
import kozo/maintenance/legacy
import kozo/media/stage
import kozo/media_fixtures
import kozo/storage/local_fs
import kozo/storage/port
import kozo/store/model as account
import kozo/support
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model
import kozo/sync/state
import kozo/workspace/workspace

pub fn snapshot_restores_pinned_and_legacy_workspaces_test() {
  let #(parent, cfg, ctx, view) = signed_in_source()
  let archive = parent <> "/archive"
  let root = ctx.services.storage
  let active = state.workspace(view)
  let assert Some(user) = ctx.user
  let assert Ok(actor) = context.sync_actor(ctx)
  let body = <<"# Preserved Markdown\r\n">>
  let commands = [
    model.Operation(
      "publish-body",
      [],
      model.CreateDocument(
        "note",
        model.Target("", 0),
        "note.md",
        model.Inline(body),
        model.Audience(state.members_rev(view), 0),
      ),
    ),
  ]
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(
      root,
      active.id,
      actor,
      model.Batch(
        model.Idempotent("publish-body"),
        engine.digest(commands),
        state.cursor(view),
        0,
        commands,
      ),
    )

  let assert Ok(pinned) = state.require_view(root, active.id)

  let old =
    account.Workspace(
      "ws_LEGACY",
      "Frozen originals",
      user.id,
      1,
      [account.Membership(user.id, account.Owner, 1)],
      [],
    )
  let assert Ok(_) =
    users.update(ctx.store, user.id, fn(current) {
      Ok(
        account.User(..current, workspace_ids: [old.id, ..current.workspace_ids]),
      )
    })
  let legacy_registration =
    old |> account.workspace_to_json |> json.to_string |> bit_array.from_string
  let assert Ok(Nil) =
    root.write_atomic(account.workspace_path(old.id), legacy_registration)
  let old_space = legacy.source(root, old.id)
  let original = <<"# Old bytes\r\n">>
  let assert Ok(Nil) = old_space.mkdir_p("")
  let assert Ok(Nil) = old_space.write_atomic("old.md", original)
  let assert Ok(Nil) =
    root.write_atomic("unreferenced.md", <<"outside the graph">>)

  let assert Ok(report) = cli.run(cfg, ["snapshot", archive])
  let assert Ok(workspaces) =
    json.parse(json.to_string(report), {
      use entries <- decode.field("workspaces", decode.list(workspace_entry()))
      decode.success(entries)
    })
  assert list.contains(workspaces, #(
    active.id,
    "synchronized",
    Some(state.cursor(pinned)),
  ))
  assert list.contains(workspaces, #(old.id, "legacy", None))
  let assert Ok(verified) = cli.run(cfg, ["verify-backup", archive])
  let assert Ok(payload) = local_fs.open(archive <> "/data")
  assert payload.stat("unreferenced.md") == Error(port.NotFound)
  assert legacy.source(payload, old.id).read_all("old.md") == Ok(original)

  let recovery = parent <> "/recovered"
  let assert Ok(restored) =
    cli.run(cfg, ["restore", archive, recovery, "--offline"])
  assert json.to_string(restored) == json.to_string(verified)
  let assert Ok(reopened) = local_fs.open(recovery)
  let assert Ok(recovered) = state.require_view(reopened, active.id)
  assert state.cursor(recovered).epoch != state.cursor(pinned).epoch
  assert state.body(recovered, "note") == Ok(body)
  assert legacy.source(reopened, old.id).read_all("old.md") == Ok(original)
}

pub fn snapshot_rejects_damaged_media_before_publishing_test() {
  let #(parent, cfg, ctx, view) = signed_in_source()
  let root = ctx.services.storage
  let active = state.workspace(view).id
  let png = media_fixtures.decode(media_fixtures.png_37x21)
  let hash = support.publish_asset(ctx, active, "png", png)
  let media =
    account.workspace_files(active) <> "/" <> stage.payload_path(hash, "png")
  let damaged = bit_array.append(png, <<"changed">>)
  let assert Ok(Nil) = root.write_atomic(media, damaged)
  let assert Error(damage) = cli.run(cfg, ["snapshot", parent <> "/damaged"])
  assert string.contains(damage, "unexpected file size")
  let assert Ok(parent_store) = local_fs.open(parent)
  assert parent_store.stat("damaged") == Error(port.NotFound)
  assert root.read_all(media) == Ok(damaged)
}

pub fn snapshot_accepts_a_fresh_instance_and_preserves_destinations_test() {
  let parent = support.tmp_dir() |> private_directory
  let source = parent <> "/source"
  let archive = parent <> "/archive"
  let alias = parent <> "/source-alias"
  let cfg = local_config(source)
  let assert Ok(root) = local_fs.open(source)
  support.symlink(source, alias)

  let assert Error(overlap) = cli.run(cfg, ["snapshot", alias <> "/overlap"])
  assert string.contains(overlap, "overlap")
  assert root.stat("overlap") == Error(port.NotFound)

  let assert Ok(parent_store) = local_fs.open(parent)
  let assert Error(uninitialized) = cli.run(cfg, ["snapshot", archive])
  assert string.contains(uninitialized, "signing_key")
  assert parent_store.stat("archive") == Error(port.NotFound)

  let _services = support.services_on(root, "http://127.0.0.1:9")
  let assert Ok(_) = cli.run(cfg, ["snapshot", archive])
  let assert Ok(first) = cli.run(cfg, ["verify-backup", archive])
  let assert Error(_) = cli.run(cfg, ["snapshot", archive])
  let assert Ok(same) = cli.run(cfg, ["verify-backup", archive])
  assert json.to_string(same) == json.to_string(first)

  let dangling = parent <> "/dangling"
  support.symlink(parent <> "/missing", dangling)
  let assert Error(_) = cli.run(cfg, ["snapshot", dangling])
  assert parent_store.stat("missing") == Error(port.NotFound)
}

fn workspace_entry() -> decode.Decoder(
  #(String, String, option.Option(model.Cursor)),
) {
  use id <- decode.field("id", decode.string)
  use status <- decode.field("status", decode.string)
  use cursor <- decode.optional_field(
    "cursor",
    None,
    decode.optional(head.cursor_decoder()),
  )
  decode.success(#(id, status, cursor))
}

fn signed_in_source() -> #(
  String,
  config.Config,
  context.AuthContext,
  state.View,
) {
  let parent = support.tmp_dir() |> private_directory
  let source = parent <> "/source"
  let cfg = local_config(source)
  let assert Ok(root) = local_fs.open(source)
  let services = support.services_on(root, "http://127.0.0.1:9")
  let ctx = support.ctx(services, support.sign_in(services, 1, "lin"))
  let assert Ok([#(active, account.Owner)]) = workspace.list_mine(ctx)
  let assert Ok(view) = state.require_view(root, active.id)
  #(parent, cfg, ctx, view)
}

fn local_config(source: String) -> config.Config {
  config.Config(..config.load(), storage: "local://" <> source)
}

@external(erlang, "kozo_storage_test_ffi", "private_directory")
fn private_directory(path: String) -> String

pub fn offline_backup_excludes_a_running_snapshot_test() {
  let #(parent, cfg, _, _) = signed_in_source()
  let destination = parent <> "/offline"
  let backup = fn() { cli.run(cfg, ["backup", destination, "--offline"]) }
  let result = local_fs.with_maintenance(parent <> "/source", False, backup)
  let assert Error("another Kozo maintenance command is running") = result
  let assert Ok(directory) = local_fs.open(parent)
  assert directory.stat("offline") == Error(port.NotFound)
  let assert Ok(_) = backup()
  let assert Ok(_) = cli.run(cfg, ["verify-backup", destination])
}
