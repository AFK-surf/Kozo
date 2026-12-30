//// Commands and externally visible records for the workspace commit engine.

import gleam/option.{type Option}
import kozo/auth/problem.{type Problem}
import kozo/store/model.{type Scope}

pub type Actor {
  Actor(
    user_id: String,
    scopes: List(Scope),
    revalidate: fn() -> Result(Nil, Problem),
  )
}

pub type Cursor {
  Cursor(epoch: String, seq: Int, commit_id: String)
}

pub type Kind {
  Document
  Folder
}

/// An empty parent denotes the workspace root. Deleted records retain
/// identity, position and content so that restore never guesses by path.
pub type Object {
  Object(
    id: String,
    kind: Kind,
    parent: String,
    name: String,
    generation: Int,
    location_rev: Int,
    content_rev: Int,
    share_rev: Int,
    share_expanded_rev: Int,
    tree_rev: Int,
    body_hash: String,
    size: Int,
    updated_at: Int,
    deleted_at: Option(Int),
  )
}

pub type Target {
  Target(id: String, generation: Int)
}

pub type Audience {
  Audience(members_rev: Int, share_rev: Int)
}

pub type Body {
  Inline(BitArray)
  Staged(upload_id: String, sha256: String, size: Int)
}

pub type Asset {
  Asset(
    sha256: String,
    ext: String,
    mime: String,
    size: Int,
    payload_path: String,
    width: Option(Int),
    height: Option(Int),
  )
}

pub type Share {
  Share(token: String, target: Target, created_by: String, created_at: Int)
}

pub type BatchKey {
  Replica(replica_id: String, number: Int)
  Idempotent(key: String)
}

pub type Dependency {
  Earlier(op_id: String)
  Revoked(key: BatchKey, digest: String, target: Target)
}

pub type Command {
  CreateDocument(
    id: String,
    parent: Target,
    name: String,
    body: Body,
    audience: Audience,
  )
  CreateFolder(id: String, parent: Target, name: String, audience: Audience)
  Write(target: Target, content_rev: Int, body: Body, audience: Audience)
  WriteRenaming(
    target: Target,
    content_rev: Int,
    body: Body,
    audience: Audience,
    location_rev: Int,
    name: String,
  )
  ImportManifest(
    upload_id: String,
    key: String,
    sha256: String,
    parent: Target,
    audience: Audience,
  )
  Move(
    target: Target,
    location_rev: Int,
    parent: Target,
    name: String,
    audience: Audience,
  )
  Delete(
    target: Target,
    location_rev: Int,
    content_rev: Int,
    tree_rev: Int,
    recursive: Bool,
  )
  Restore(target: Target, parent: Target, name: String, audience: Audience)
  Purge(target: Target, tree_rev: Int)
  PublishAsset(
    upload_id: String,
    sha256: String,
    ext: String,
    target: Option(Target),
    audience: Audience,
  )
  RemoveAsset(sha256: String, ext: String, force: Bool)
  OpenShare(target: Target, nonce: String, content_rev: Int, audience: Audience)
  RevokeShare(token: String, target: Target, share_rev: Int)
  RenameWorkspace(name: String, if_revision: Int)
  RemoveWorkspace(if_revision: Int)
}

pub type Operation {
  Operation(op_id: String, dependencies: List(Dependency), command: Command)
}

pub type Batch {
  Batch(
    key: BatchKey,
    digest: String,
    base: Cursor,
    consumed: Int,
    commands: List(Operation),
  )
}

pub type Query {
  Query(key: BatchKey, digest: String, base: Cursor, consumed: Int)
}

pub type Outcome {
  Outcome(
    op_id: String,
    object_id: Option(String),
    path: Option(String),
    generation: Option(Int),
    content_rev: Option(Int),
    token: Option(String),
  )
}

pub type Decision {
  Accepted(outcomes: List(Outcome))
  Rejected(code: String)
  Cancelled
}

pub type Receipt {
  Receipt(
    cursor: Cursor,
    base: Cursor,
    key: BatchKey,
    digest: String,
    decision: Decision,
  )
}

pub type ReceiptStatus {
  Found(Receipt)
  Archived
  Unknown
}

pub type Page(a) {
  Page(items: List(a), next: Option(String))
}

pub type Change {
  ObjectChanged(Object)
  ObjectPurged(String)
  MembersChanged(Int)
  AssetChanged(Asset)
  AssetRetained(Asset)
  AssetRemoved(sha256: String, ext: String)
  WorkspaceChanged
  WorkspaceRemoved
}

pub type CommitPage {
  CommitPage(cursor: Cursor, parent_commit_id: String, changes: Page(Change))
}

pub type MigrationItem {
  ImportFolder(id: String, parent: String, name: String)
  ImportDocument(
    id: String,
    parent: String,
    name: String,
    bytes: BitArray,
    mtime: Int,
  )
  ImportTrash(
    id: String,
    origin: Option(#(String, String)),
    bytes: BitArray,
    deleted_at: Int,
  )
  ImportAsset(Asset)
  ImportShare(Share)
}
