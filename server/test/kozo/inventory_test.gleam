import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleeunit/should
import kozo/mem_storage
import kozo/storage/port.{type Storage}
import kozo/sync/inventory
import kozo/sync/model
import kozo/sync/records
import kozo/sync/state
import kozo/sync/tree

fn write(
  storage: Storage,
  root: String,
  changes: List(#(String, Option(String))),
) -> String {
  let assert Ok(edits) =
    inventory.with_edits(storage, root, dict.from_list(changes))
  let assert Ok(next) =
    tree.update(
      storage,
      root,
      dict.to_list(edits) |> list.map(fn(row) { tree.Edit(row.0, row.1) }),
    )
  next
}

fn assert_total(storage: Storage, root: String, total: inventory.Inventory) {
  tree.get(storage, root, "inventory")
  |> should.equal(Ok(Some(json.to_string(inventory.to_json(total)))))
}

fn document(
  id: String,
  hash: String,
  size: Int,
  deleted_at: Option(Int),
) -> String {
  let kind = case hash {
    "" -> model.Folder
    _ -> model.Document
  }
  model.Object(id, kind, "", id, 1, 1, 1, 0, 0, 1, hash, size, 1, deleted_at)
  |> records.object
  |> json.to_string
}

pub fn inventory_counts_trash_and_retained_assets_in_the_same_root_test() {
  let #(_, storage) = mem_storage.new()
  let doc = state.object_key("doc")
  let duplicate = state.object_key("same_bytes")
  let folder = state.object_key("folder")
  let asset = state.asset_key("img", "png")
  let retained = state.retained_asset_key("img", "png")
  let metadata =
    model.Asset("img", "png", "image/png", 17, "immutable", None, None)
    |> records.asset
    |> json.to_string
  let original =
    write(storage, tree.empty, [
      #(doc, Some(document("doc", "hash", 4, None))),
      #(duplicate, Some(document("same_bytes", "hash", 4, None))),
      #(folder, Some(document("folder", "", 0, None))),
      #(asset, Some(metadata)),
    ])
  assert_total(storage, original, inventory.Inventory(2, 1, 1, 25))

  let moved =
    write(storage, original, [
      #(doc, Some(document("doc", "hash", 4, Some(2)))),
      #(asset, None),
      #(retained, Some(metadata)),
    ])
  assert_total(storage, moved, inventory.Inventory(2, 1, 1, 25))

  let duplicated = write(storage, moved, [#(asset, Some(metadata))])
  assert_total(storage, duplicated, inventory.Inventory(2, 1, 1, 25))
  let purged =
    write(storage, duplicated, [
      #(doc, None),
      #(duplicate, Some(document("same_bytes", "next", 6, None))),
      #(asset, None),
      #(retained, None),
    ])
  assert_total(storage, purged, inventory.Inventory(1, 1, 0, 6))
  assert_total(storage, original, inventory.Inventory(2, 1, 1, 25))
}

pub fn legacy_root_without_inventory_never_invents_a_baseline_test() {
  let #(_, storage) = mem_storage.new()
  let file = state.object_key("old")
  let assert Ok(legacy) =
    tree.update(storage, tree.empty, [
      tree.Edit(file, Some(document("old", "hash", 7, None))),
    ])
  let next =
    write(storage, legacy, [
      #(file, Some(document("old", "changed", 18, None))),
    ])
  tree.get(storage, next, "inventory") |> should.equal(Ok(None))
}
