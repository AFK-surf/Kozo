//// Stable persisted encodings for synchronization records.

import gleam/dynamic/decode.{type Decoder}
import gleam/json.{type Json}
import gleam/option.{type Option, None}
import kozo/store/model as account
import kozo/sync/head
import kozo/sync/model

pub fn object(value: model.Object) -> Json {
  json.object([
    #("id", json.string(value.id)),
    #("kind", kind(value.kind)),
    #("parent", json.string(value.parent)),
    #("name", json.string(value.name)),
    #("generation", json.int(value.generation)),
    #("location_rev", json.int(value.location_rev)),
    #("content_rev", json.int(value.content_rev)),
    #("share_rev", json.int(value.share_rev)),
    #("share_expanded_rev", json.int(value.share_expanded_rev)),
    #("tree_rev", json.int(value.tree_rev)),
    #("body_hash", json.string(value.body_hash)),
    #("size", json.int(value.size)),
    #("updated_at", json.int(value.updated_at)),
    #("deleted_at", json.nullable(value.deleted_at, json.int)),
  ])
}

pub fn object_decoder() -> Decoder(model.Object) {
  use id <- decode.field("id", decode.string)
  use kind <- decode.field("kind", kind_decoder())
  use parent <- decode.field("parent", decode.string)
  use name <- decode.field("name", decode.string)
  use generation <- decode.field("generation", decode.int)
  use location_rev <- decode.field("location_rev", decode.int)
  use content_rev <- decode.field("content_rev", decode.int)
  use share_rev <- decode.field("share_rev", decode.int)
  use share_expanded_rev <- decode.optional_field(
    "share_expanded_rev",
    share_rev,
    decode.int,
  )
  use tree_rev <- decode.field("tree_rev", decode.int)
  use body_hash <- decode.field("body_hash", decode.string)
  use size <- decode.field("size", decode.int)
  use updated_at <- decode.field("updated_at", decode.int)
  use deleted_at <- decode.field("deleted_at", decode.optional(decode.int))
  decode.success(model.Object(
    id:,
    kind:,
    parent:,
    name:,
    generation:,
    location_rev:,
    content_rev:,
    share_rev:,
    share_expanded_rev:,
    tree_rev:,
    body_hash:,
    size:,
    updated_at:,
    deleted_at:,
  ))
}

pub fn target(value: model.Target) -> Json {
  json.object([
    #("id", json.string(value.id)),
    #("generation", json.int(value.generation)),
  ])
}

pub fn target_decoder() -> Decoder(model.Target) {
  use id <- decode.field("id", decode.string)
  use generation <- decode.field("generation", decode.int)
  decode.success(model.Target(id:, generation:))
}

pub fn audience(value: model.Audience) -> Json {
  json.object([
    #("members_rev", json.int(value.members_rev)),
    #("share_rev", json.int(value.share_rev)),
  ])
}

pub fn audience_decoder() -> Decoder(model.Audience) {
  use members_rev <- decode.field("members_rev", decode.int)
  use share_rev <- decode.field("share_rev", decode.int)
  decode.success(model.Audience(members_rev:, share_rev:))
}

pub fn asset(value: model.Asset) -> Json {
  json.object([
    #("sha256", json.string(value.sha256)),
    #("ext", json.string(value.ext)),
    #("mime", json.string(value.mime)),
    #("size", json.int(value.size)),
    #("payload_path", json.string(value.payload_path)),
    #("width", json.nullable(value.width, json.int)),
    #("height", json.nullable(value.height, json.int)),
  ])
}

pub fn asset_decoder() -> Decoder(model.Asset) {
  use sha256 <- decode.field("sha256", decode.string)
  use ext <- decode.field("ext", decode.string)
  use mime <- decode.field("mime", decode.string)
  use size <- decode.field("size", decode.int)
  use payload_path <- decode.field("payload_path", decode.string)
  use width <- decode.optional_field("width", None, decode.optional(decode.int))
  use height <- decode.optional_field(
    "height",
    None,
    decode.optional(decode.int),
  )
  decode.success(model.Asset(
    sha256:,
    ext:,
    mime:,
    size:,
    payload_path:,
    width:,
    height:,
  ))
}

pub fn share(value: model.Share) -> Json {
  json.object([
    #("token", json.string(value.token)),
    #("target", target(value.target)),
    #("created_by", json.string(value.created_by)),
    #("created_at", json.int(value.created_at)),
  ])
}

pub fn share_decoder() -> Decoder(model.Share) {
  use token <- decode.field("token", decode.string)
  use target <- decode.field("target", target_decoder())
  use created_by <- decode.field("created_by", decode.string)
  use created_at <- decode.field("created_at", decode.int)
  decode.success(model.Share(token:, target:, created_by:, created_at:))
}

pub fn outcome(value: model.Outcome) -> Json {
  json.object([
    #("op_id", json.string(value.op_id)),
    #("object_id", json.nullable(value.object_id, json.string)),
    #("path", json.nullable(value.path, json.string)),
    #("generation", json.nullable(value.generation, json.int)),
    #("content_rev", json.nullable(value.content_rev, json.int)),
    #("token", json.nullable(value.token, json.string)),
  ])
}

pub fn outcome_decoder() -> Decoder(model.Outcome) {
  use op_id <- decode.field("op_id", decode.string)
  use object_id <- decode.field("object_id", decode.optional(decode.string))
  use path <- decode.field("path", decode.optional(decode.string))
  use generation <- decode.field("generation", decode.optional(decode.int))
  use content_rev <- decode.field("content_rev", decode.optional(decode.int))
  use token <- decode.field("token", decode.optional(decode.string))
  decode.success(model.Outcome(
    op_id:,
    object_id:,
    path:,
    generation:,
    content_rev:,
    token:,
  ))
}

pub fn kind(value: model.Kind) -> Json {
  json.string(case value {
    model.Document -> "doc"
    model.Folder -> "folder"
  })
}

fn kind_decoder() -> Decoder(model.Kind) {
  use value <- decode.then(decode.string)
  case value {
    "doc" -> decode.success(model.Document)
    "folder" -> decode.success(model.Folder)
    _ -> decode.failure(model.Document, "sync object kind")
  }
}

pub fn key(value: model.BatchKey) -> Json {
  case value {
    model.Replica(replica_id, number) ->
      json.object([
        #("replica_id", json.string(replica_id)),
        #("batch_id", json.int(number)),
      ])
    model.Idempotent(key) -> json.object([#("key", json.string(key))])
  }
}

pub fn key_decoder() -> Decoder(model.BatchKey) {
  let replica = {
    use replica_id <- decode.field("replica_id", decode.string)
    use batch_id <- decode.field("batch_id", decode.int)
    decode.success(model.Replica(replica_id, batch_id))
  }
  let independent = {
    use key <- decode.field("key", decode.string)
    decode.success(model.Idempotent(key))
  }
  decode.one_of(replica, [independent])
}

pub fn decision(value: model.Decision) -> Json {
  case value {
    model.Accepted(results) ->
      json.object([
        #("status", json.string("committed")),
        #("results", json.array(results, outcome)),
      ])
    model.Rejected(code) ->
      json.object([
        #("status", json.string("rejected")),
        #("reason", json.string(code)),
      ])
    model.Cancelled -> json.object([#("status", json.string("cancelled"))])
  }
}

fn decision_decoder() -> Decoder(model.Decision) {
  use status <- decode.field("status", decode.string)
  case status {
    "committed" -> {
      use results <- decode.field("results", decode.list(outcome_decoder()))
      decode.success(model.Accepted(results))
    }
    "rejected" -> {
      use code <- decode.field("reason", decode.string)
      decode.success(model.Rejected(code))
    }
    "cancelled" -> decode.success(model.Cancelled)
    _ -> decode.failure(model.Cancelled, "receipt status")
  }
}

pub fn receipt(value: model.Receipt) -> Json {
  json.object([
    #("cursor", head.cursor_json(value.cursor)),
    #("base", head.cursor_json(value.base)),
    #("key", key(value.key)),
    #("digest", json.string(value.digest)),
    #("decision", decision(value.decision)),
  ])
}

pub fn receipt_decoder() -> Decoder(model.Receipt) {
  use cursor <- decode.field("cursor", head.cursor_decoder())
  use base <- decode.field("base", head.cursor_decoder())
  use key <- decode.field("key", key_decoder())
  use digest <- decode.field("digest", decode.string)
  use decision <- decode.field("decision", decision_decoder())
  decode.success(model.Receipt(cursor, base, key, digest, decision))
}

pub fn change(value: model.Change) -> Json {
  let #(kind, payload) = case value {
    model.ObjectChanged(object) -> #("object", self_object(object))
    model.ObjectPurged(id) -> #("purged", json.string(id))
    model.MembersChanged(rev) -> #("members", json.int(rev))
    model.AssetChanged(value) -> #("asset", asset(value))
    model.AssetRetained(value) -> #("asset_retained", asset(value))
    model.AssetRemoved(sha256, ext) -> #(
      "asset_removed",
      json.array([sha256, ext], json.string),
    )
    model.WorkspaceChanged -> #("workspace", json.null())
    model.WorkspaceRemoved -> #("workspace_removed", json.null())
  }
  json.object([#("kind", json.string(kind)), #("payload", payload)])
}

fn self_object(value: model.Object) -> Json {
  object(value)
}

pub fn change_decoder() -> Decoder(model.Change) {
  use kind <- decode.field("kind", decode.string)
  case kind {
    "object" ->
      decode.field(
        "payload",
        decode.map(object_decoder(), model.ObjectChanged),
        decode.success,
      )
    "purged" ->
      decode.field(
        "payload",
        decode.map(decode.string, model.ObjectPurged),
        decode.success,
      )
    "members" ->
      decode.field(
        "payload",
        decode.map(decode.int, model.MembersChanged),
        decode.success,
      )
    "asset" ->
      decode.field(
        "payload",
        decode.map(asset_decoder(), model.AssetChanged),
        decode.success,
      )
    "asset_retained" ->
      decode.field(
        "payload",
        decode.map(asset_decoder(), model.AssetRetained),
        decode.success,
      )
    "asset_removed" -> {
      let value = {
        use fields <- decode.then(decode.list(decode.string))
        case fields {
          [sha256, ext] -> decode.success(model.AssetRemoved(sha256, ext))
          _ -> decode.failure(model.AssetRemoved("", ""), "removed asset")
        }
      }
      decode.field("payload", value, decode.success)
    }
    "workspace" -> decode.success(model.WorkspaceChanged)
    "workspace_removed" -> decode.success(model.WorkspaceRemoved)
    _ -> decode.failure(model.WorkspaceChanged, "change kind")
  }
}

pub type Commit {
  Commit(
    cursor: model.Cursor,
    parent: String,
    parent_ref: String,
    records: String,
    changes: String,
    history: String,
    receipts: String,
    receipt_link: Option(String),
    workspace: account.Workspace,
    revision: Int,
    members_rev: Int,
    terminated: Bool,
    restore_id: Option(String),
  )
}

pub fn commit(value: Commit) -> Json {
  json.object([
    #("cursor", head.cursor_json(value.cursor)),
    #("parent", json.string(value.parent)),
    #("parent_ref", json.string(value.parent_ref)),
    #("records", json.string(value.records)),
    #("changes", json.string(value.changes)),
    #("history", json.string(value.history)),
    #("receipts", json.string(value.receipts)),
    #("receipt_link", json.nullable(value.receipt_link, json.string)),
    #("workspace", account.workspace_to_json(value.workspace)),
    #("revision", json.int(value.revision)),
    #("members_rev", json.int(value.members_rev)),
    #("terminated", json.bool(value.terminated)),
    #("restore_id", json.nullable(value.restore_id, json.string)),
  ])
}

pub fn commit_decoder() -> Decoder(Commit) {
  use cursor <- decode.field("cursor", head.cursor_decoder())
  use parent <- decode.field("parent", decode.string)
  use parent_ref <- decode.field("parent_ref", decode.string)
  use records <- decode.field("records", decode.string)
  use changes <- decode.field("changes", decode.string)
  use history <- decode.field("history", decode.string)
  use receipts <- decode.field("receipts", decode.string)
  use receipt_link <- decode.field(
    "receipt_link",
    decode.optional(decode.string),
  )
  use workspace <- decode.field("workspace", account.workspace_decoder())
  use revision <- decode.field("revision", decode.int)
  use members_rev <- decode.field("members_rev", decode.int)
  use terminated <- decode.field("terminated", decode.bool)
  use restore_id <- decode.field("restore_id", decode.optional(decode.string))
  decode.success(Commit(
    cursor:,
    parent:,
    parent_ref:,
    records:,
    changes:,
    history:,
    receipts:,
    receipt_link:,
    workspace:,
    revision:,
    members_rev:,
    terminated:,
    restore_id:,
  ))
}
