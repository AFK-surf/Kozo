//// What happens in a workspace, as told to its SSE subscribers.  A document is
//// named by its path.

import gleam/json.{type Json}

pub type Event {
  /// A document was created, written, edited or restored.
  DocChanged(path: String, rev: String, actor: String, ts: Int)
  /// A document moved: whoever has `from` open now has `to`.
  DocMoved(from: String, to: String, rev: String, actor: String, ts: Int)
  /// A document went to `.trash/`.
  DocDeleted(path: String, actor: String, ts: Int)
  /// A folder moved with everything in it: whoever has a path below `from`
  /// open now has the same path below `to`.
  FolderMoved(from: String, to: String, actor: String, ts: Int)
  /// A folder was deleted (its documents went to `.trash/`).
  FolderDeleted(path: String, actor: String, ts: Int)
  /// The document tree or the workspace itself changed (`reason` says what:
  /// `doc.created`, `doc.moved`, `import`, `resync`, ...): list again.
  WorkspaceChanged(reason: String, actor: String, ts: Int)
}

/// The SSE `event:` name.
pub fn name(event: Event) -> String {
  case event {
    DocChanged(..) -> "doc.changed"
    DocMoved(..) -> "doc.moved"
    DocDeleted(..) -> "doc.deleted"
    FolderMoved(..) -> "folder.moved"
    FolderDeleted(..) -> "folder.deleted"
    WorkspaceChanged(..) -> "workspace.changed"
  }
}

/// The SSE `data:` payload.
pub fn to_json(event: Event) -> Json {
  let common = fn(actor, ts) {
    [#("actor", json.string(actor)), #("ts", json.int(ts))]
  }
  json.object(case event {
    DocChanged(path:, rev:, actor:, ts:) -> [
      #("path", json.string(path)),
      #("rev", json.string(rev)),
      ..common(actor, ts)
    ]
    DocMoved(from:, to:, rev:, actor:, ts:) -> [
      #("from", json.string(from)),
      #("to", json.string(to)),
      #("rev", json.string(rev)),
      ..common(actor, ts)
    ]
    DocDeleted(path:, actor:, ts:) -> [
      #("path", json.string(path)),
      ..common(actor, ts)
    ]
    FolderMoved(from:, to:, actor:, ts:) -> [
      #("from", json.string(from)),
      #("to", json.string(to)),
      ..common(actor, ts)
    ]
    FolderDeleted(path:, actor:, ts:) -> [
      #("path", json.string(path)),
      ..common(actor, ts)
    ]
    WorkspaceChanged(reason:, actor:, ts:) -> [
      #("reason", json.string(reason)),
      ..common(actor, ts)
    ]
  })
}
