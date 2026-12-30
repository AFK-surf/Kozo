//// Derived offline preparation totals in the published records tree.

import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage}
import kozo/sync/data
import kozo/sync/model
import kozo/sync/records
import kozo/sync/state.{type View}
import kozo/sync/tree

pub type Inventory {
  Inventory(documents: Int, folders: Int, assets: Int, bytes: Int)
}

const key = "inventory"

const zero = Inventory(0, 0, 0, 0)

type Changed {
  ObjectKey(String)
  AssetKey(String)
}

pub fn to_json(total: Inventory) -> json.Json {
  json.object([
    #("documents", json.int(total.documents)),
    #("folders", json.int(total.folders)),
    #("assets", json.int(total.assets)),
    #("bytes", json.int(total.bytes)),
  ])
}

fn decoder() -> decode.Decoder(Inventory) {
  use documents <- decode.field("documents", decode.int)
  use folders <- decode.field("folders", decode.int)
  use assets <- decode.field("assets", decode.int)
  use bytes <- decode.field("bytes", decode.int)
  decode.success(Inventory(documents, folders, assets, bytes))
}

fn checked(total: Inventory) -> Result(Inventory, Problem) {
  case
    total.documents >= 0
    && total.folders >= 0
    && total.assets >= 0
    && total.bytes >= 0
  {
    True -> Ok(total)
    False -> Error(data.corrupt("negative offline inventory"))
  }
}

fn totals(value: String) -> Result(Inventory, Problem) {
  use total <- result.try(state.value(value, decoder()))
  checked(total)
}

pub fn read(view: View) -> Result(Option(Inventory), Problem) {
  case view.commit.records {
    "" -> Ok(Some(zero))
    _ -> {
      use stored <- result.try(state.raw(view, key))
      case stored {
        None -> Ok(None)
        Some(value) -> totals(value) |> result.map(Some)
      }
    }
  }
}

/// Keep the counter in the same tree edit as its data. A nonempty root
/// predating this counter lacks a baseline, so its totals stay unknown.
pub fn with_edits(
  storage: Storage,
  records_root: String,
  edits: Dict(String, Option(String)),
) -> Result(Dict(String, Option(String)), Problem) {
  let changed =
    dict.keys(edits)
    |> list.filter_map(fn(at) {
      case at {
        "object/" <> _ -> Ok(ObjectKey(at))
        "asset/" <> suffix | "asset-retained/" <> suffix -> Ok(AssetKey(suffix))
        _ -> Error(Nil)
      }
    })
    |> list.unique
  case records_root, changed {
    "", [] ->
      case dict.is_empty(edits) {
        True -> Ok(edits)
        False -> apply(zero, dict.new(), edits, [])
      }
    "", _ -> apply(zero, dict.new(), edits, changed)
    _, [] -> Ok(edits)
    _, _ -> {
      let keys = [key, ..list.flat_map(changed, previous_keys)]
      use previous <- result.try(tree.get_many(storage, records_root, keys))
      case dict.get(previous, key) {
        Error(_) -> Ok(edits)
        Ok(encoded) -> {
          use base <- result.try(totals(encoded))
          apply(base, previous, edits, changed)
        }
      }
    }
  }
}

fn previous_keys(changed: Changed) -> List(String) {
  case changed {
    ObjectKey(at) -> [at]
    AssetKey(suffix) -> ["asset/" <> suffix, "asset-retained/" <> suffix]
  }
}

fn apply(
  initial: Inventory,
  previous: Dict(String, String),
  edits: Dict(String, Option(String)),
  changed: List(Changed),
) -> Result(Dict(String, Option(String)), Problem) {
  let old = fn(at) { dict.get(previous, at) |> option.from_result }
  let next = fn(at) {
    case dict.get(edits, at) {
      Ok(value) -> value
      Error(_) -> old(at)
    }
  }
  use total <- result.try(
    list.try_fold(changed, initial, fn(total, item) {
      use before <- result.try(contribution(item, old))
      use after <- result.map(contribution(item, next))
      Inventory(
        total.documents - before.documents + after.documents,
        total.folders - before.folders + after.folders,
        total.assets - before.assets + after.assets,
        total.bytes - before.bytes + after.bytes,
      )
    }),
  )
  use total <- result.map(checked(total))
  dict.insert(edits, key, Some(json.to_string(to_json(total))))
}

fn contribution(
  changed: Changed,
  read: fn(String) -> Option(String),
) -> Result(Inventory, Problem) {
  case changed {
    ObjectKey(at) ->
      case read(at) {
        None -> Ok(zero)
        Some(value) -> {
          use object <- result.try(state.value(value, records.object_decoder()))
          case object.kind {
            model.Folder -> Ok(Inventory(0, 1, 0, 0))
            model.Document -> checked(Inventory(1, 0, 0, object.size))
          }
        }
      }
    AssetKey(suffix) -> {
      let current = read("asset/" <> suffix)
      let retained = read("asset-retained/" <> suffix)
      case current, retained {
        None, None -> Ok(zero)
        Some(value), None | None, Some(value) -> asset_total(value)
        Some(active), Some(kept) -> {
          use active <- result.try(asset_total(active))
          use kept <- result.try(asset_total(kept))
          case active.bytes == kept.bytes {
            True -> Ok(active)
            False -> Error(data.corrupt("inconsistent original asset length"))
          }
        }
      }
    }
  }
}

fn asset_total(encoded: String) -> Result(Inventory, Problem) {
  use asset <- result.try(state.value(encoded, records.asset_decoder()))
  checked(Inventory(0, 0, 1, asset.size))
}
