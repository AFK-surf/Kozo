//// Workspace edits are accumulated against one published view. Only the
//// engine may publish the resulting changes and receipt.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set as sets
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service
import kozo/media/asset
import kozo/media/importer
import kozo/media/stage
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/model as account
import kozo/store/share_locator
import kozo/sync/content
import kozo/sync/data
import kozo/sync/inventory
import kozo/sync/model.{
  type Actor, type Audience, type Change, type Command, type Cursor,
  type MigrationItem, type Object, type Outcome, type Target,
}
import kozo/sync/records
import kozo/sync/state.{type View}
import kozo/sync/tree

pub type Transaction {
  Transaction(
    view: View,
    root: Storage,
    actor: Actor,
    base: Cursor,
    next: Cursor,
    now: Int,
    edits: Dict(String, Option(String)),
    prefetched: Dict(String, Option(String)),
    changes: Dict(String, Change),
    records_root: String,
    changes_root: String,
    revocations: List(Target),
    written: Dict(String, Target),
    private_targets: Dict(String, Target),
    outcomes: List(Outcome),
    workspace: account.Workspace,
    terminated: Bool,
  )
}

pub fn new(
  view: View,
  root: Storage,
  actor: Actor,
  base: Cursor,
  next: Cursor,
  now: Int,
) -> Transaction {
  Transaction(
    view,
    root,
    actor,
    base,
    next,
    now,
    dict.new(),
    dict.new(),
    dict.new(),
    view.commit.records,
    tree.empty,
    [],
    dict.new(),
    dict.new(),
    [],
    view.commit.workspace,
    view.commit.terminated,
  )
}

pub fn get(tx: Transaction, key: String) -> Result(Option(String), Problem) {
  case dict.get(tx.edits, key) {
    Ok(value) -> Ok(value)
    Error(_) -> {
      case dict.get(tx.prefetched, key) {
        Ok(value) -> Ok(value)
        Error(_) -> tree.get(tx.view.storage, tx.records_root, key)
      }
    }
  }
}

pub fn set(tx: Transaction, key: String, value: Option(String)) -> Transaction {
  Transaction(..tx, edits: dict.insert(tx.edits, key, value))
}

pub fn changed(tx: Transaction, change: Change) -> Transaction {
  let key = case change {
    model.ObjectChanged(item) -> "object/" <> state.segment(item.id)
    model.ObjectPurged(id) -> "object/" <> state.segment(id)
    model.AssetChanged(asset) | model.AssetRetained(asset) ->
      state.asset_key(asset.sha256, asset.ext)
    model.AssetRemoved(hash, ext) -> state.asset_key(hash, ext)
    model.MembersChanged(_) -> "members"
    model.WorkspaceChanged | model.WorkspaceRemoved -> "workspace"
  }
  Transaction(..tx, changes: dict.insert(tx.changes, key, change))
}

pub fn flush(tx: Transaction) -> Result(Transaction, Problem) {
  use records_edits <- result.try(inventory.with_edits(
    tx.view.storage,
    tx.records_root,
    tx.edits,
  ))
  let edits =
    dict.to_list(records_edits) |> list.map(fn(row) { tree.Edit(row.0, row.1) })
  use records_root <- result.try(tree.update(
    tx.view.storage,
    tx.records_root,
    edits,
  ))
  let edits =
    dict.to_list(tx.changes)
    |> list.map(fn(row) {
      tree.Edit("change/" <> row.0, Some(json.to_string(records.change(row.1))))
    })
  use changes_root <- result.map(tree.update(
    tx.view.storage,
    tx.changes_root,
    edits,
  ))
  Transaction(
    ..tx,
    records_root:,
    changes_root:,
    edits: dict.new(),
    prefetched: dict.new(),
    changes: dict.new(),
  )
}

pub fn keep_private(tx: Transaction, target: Target) -> Transaction {
  Transaction(
    ..tx,
    private_targets: dict.insert(tx.private_targets, target.id, target),
  )
}

fn validate_private(tx: Transaction) -> Result(Transaction, Problem) {
  let privacy =
    list.fold(tx.revocations, tx.private_targets, fn(targets, target) {
      case dict.has_key(tx.written, target.id) {
        True -> dict.insert(targets, target.id, target)
        False -> targets
      }
    })
  use _ <- result.map(
    list.try_each(dict.values(privacy), fn(target) {
      use _ <- result.try(same_generation(tx, target))
      use sharing <- result.try(has_rows(
        tx,
        state.document_shares_prefix(target.id),
      ))
      require(!sharing, "document has active shares after revocation")
    }),
  )
  tx
}

pub fn workspace(tx: Transaction, workspace: account.Workspace) -> Transaction {
  case workspace == tx.workspace {
    True -> tx
    False -> Transaction(..tx, workspace:) |> changed(model.WorkspaceChanged)
  }
}

pub fn object(tx: Transaction, id: String) -> Result(Object, Problem) {
  use found <- result.try(get(tx, state.object_key(id)))
  use text <- result.try(option.to_result(
    found,
    problem.Missing("no such sync object"),
  ))
  state.value(text, records.object_decoder())
}

fn store_object(tx: Transaction, object: Object) -> Transaction {
  let tx =
    set(
      tx,
      state.object_key(object.id),
      Some(json.to_string(records.object(object))),
    )
  changed(tx, model.ObjectChanged(object))
}

fn same_generation(tx: Transaction, target: Target) -> Result(Object, Problem) {
  use object <- result.try(object(tx, target.id))
  use _ <- result.map(require(
    object.generation == target.generation,
    "object generation changed",
  ))
  object
}

fn require(condition: Bool, reason: String) -> Result(Nil, Problem) {
  case condition {
    True -> Ok(Nil)
    False -> Error(problem.Conflict(reason))
  }
}

fn live(item: Object) -> Result(Nil, Problem) {
  require(item.deleted_at == None, "object is deleted")
}

fn deleted(item: Object) -> Result(Nil, Problem) {
  require(item.deleted_at != None, "object is not deleted")
}

fn parent(tx: Transaction, target: Target) -> Result(Nil, Problem) {
  case target {
    model.Target("", 0) -> Ok(Nil)
    _ -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(require(
        item.kind == model.Folder,
        "parent is not a folder",
      ))
      live(item)
    }
  }
}

fn validate_name(
  kind: model.Kind,
  parent_id: String,
  name: String,
) -> Result(Nil, Problem) {
  let valid =
    name != ""
    && !string.contains(name, "/")
    && !string.contains(name, "\n")
    && !string.contains(name, "\r")
    && string.code_unit_size(name) <= 255
  use _ <- result.try(case valid {
    True -> Ok(Nil)
    False -> Error(problem.Invalid("invalid sync object name"))
  })
  let check = case kind {
    model.Document -> path.check(name)
    model.Folder ->
      path.check_folder(case parent_id {
        "" -> name
        _ -> "folder/" <> name
      })
  }
  check |> result.map(fn(_) { Nil }) |> result.map_error(problem.Invalid)
}

fn validate_id(value: String) -> Result(Nil, Problem) {
  case
    value != ""
    && string.code_unit_size(value) <= 128
    && list.all(string.to_graphemes(value), string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
      _,
    ))
  {
    True -> Ok(Nil)
    False -> Error(problem.Invalid("invalid sync object or operation id"))
  }
}

fn free_name(
  tx: Transaction,
  parent: String,
  name: String,
  object_id: String,
) -> Result(Nil, Problem) {
  use occupied <- result.try(get(tx, state.child_key(parent, name)))
  require(occupied == None || occupied == Some(object_id), "name already used")
}

fn new_name(
  tx: Transaction,
  kind: model.Kind,
  parent: String,
  name: String,
  suffix: Int,
) -> Result(String, Problem) {
  let candidate = case suffix, kind {
    1, _ -> name
    _, model.Folder -> name <> "-" <> int.to_string(suffix)
    _, model.Document ->
      path.stem(name) <> "-" <> int.to_string(suffix) <> ".md"
  }
  use _ <- result.try(validate_name(kind, parent, candidate))
  use occupied <- result.try(get(tx, state.child_key(parent, candidate)))
  case occupied {
    None -> Ok(candidate)
    Some(_) -> new_name(tx, kind, parent, name, suffix + 1)
  }
}

fn check_ancestors(
  tx: Transaction,
  parent_id: String,
  moving: String,
) -> Result(Nil, Problem) {
  case parent_id {
    "" -> Ok(Nil)
    _ if parent_id == moving -> Error(problem.Conflict("directory cycle"))
    _ -> {
      use item <- result.try(object(tx, parent_id))
      check_ancestors(tx, item.parent, moving)
    }
  }
}

fn mark_ancestors(
  tx: Transaction,
  parent: String,
) -> Result(Transaction, Problem) {
  case parent {
    "" -> Ok(tx)
    _ -> {
      use item <- result.try(object(tx, parent))
      case item.tree_rev == tx.next.seq {
        True -> Ok(tx)
        False ->
          mark_ancestors(
            store_object(tx, model.Object(..item, tree_rev: tx.next.seq)),
            item.parent,
          )
      }
    }
  }
}

fn follow_path(
  tx: Transaction,
  id: String,
  parts: List(String),
) -> Result(String, Problem) {
  case id {
    "" -> Ok(string.join(parts, "/"))
    _ -> {
      use item <- result.try(object(tx, id))
      follow_path(tx, item.parent, [item.name, ..parts])
    }
  }
}

fn outcome(
  tx: Transaction,
  op_id: String,
  item: Option(Object),
) -> Result(Transaction, Problem) {
  case item {
    None ->
      Ok(
        Transaction(..tx, outcomes: [
          model.Outcome(op_id, None, None, None, None, None),
          ..tx.outcomes
        ]),
      )
    Some(item) -> {
      use path <- result.try(follow_path(tx, item.id, []))
      let result =
        model.Outcome(
          op_id,
          Some(item.id),
          Some(path),
          Some(item.generation),
          Some(item.content_rev),
          None,
        )
      Ok(Transaction(..tx, outcomes: [result, ..tx.outcomes]))
    }
  }
}

fn audience(
  tx: Transaction,
  expected: Audience,
  item: Option(Object),
) -> Result(Nil, Problem) {
  use _ <- result.try(state.check_audience(tx.view, expected.members_rev, None))
  case item {
    None -> require(expected.share_rev == 0, "new object has no share revision")
    Some(item) -> state.check_share_audience(item, expected.share_rev)
  }
}

fn stage_scope(tx: Transaction) -> Result(stage.Scope, Problem) {
  stage.make(tx.root, tx.workspace.id, tx.actor.user_id)
  |> result.map_error(stage_error)
}

fn stage_error(error: stage.Error) -> Problem {
  case error {
    stage.Incomplete | stage.Missing | stage.Expired ->
      problem.PreconditionRequired("missing_objects")
    stage.Denied(error) -> error
    stage.Store(error) | stage.Media(asset.Storage(error)) ->
      problem.storage_problem(error)
    _ -> problem.Conflict("staged original does not match the operation")
  }
}

fn stage_plan(
  scope: stage.Scope,
  upload: String,
  item: Option(Object),
  expected: Audience,
) -> Result(stage.Plan, Problem) {
  use plan <- result.try(
    stage.plan(scope, upload) |> result.map_error(stage_error),
  )
  let target = option.map(item, fn(item) { #(item.id, expected.share_rev) })
  use _ <- result.map(require(
    plan.audience == stage.Audience(expected.members_rev, target),
    "staged object audience differs",
  ))
  plan
}

fn put_body(
  tx: Transaction,
  item: Option(Object),
  body: model.Body,
  expected: Audience,
) -> Result(#(Transaction, String, Int, BitArray), Problem) {
  case body {
    model.Inline(bytes) -> {
      let size = bit_array.byte_size(bytes)
      let digest = data.hash(bytes)
      write_body(tx, size, digest, fn(offset, size) {
        bit_array.slice(bytes, offset, size)
        |> result.replace_error(data.corrupt("invalid inline body range"))
      })
    }
    model.Staged(upload, sha256, size) -> {
      use scope <- result.try(stage_scope(tx))
      use plan <- result.try(stage_plan(scope, upload, item, expected))
      use _ <- result.try(require(
        plan.sha256 == sha256 && plan.size == size,
        "staged body differs",
      ))
      use source <- result.try(
        stage.original(scope, upload, stage.Markdown)
        |> result.map_error(stage_error),
      )
      write_body(tx, size, sha256, fn(offset, size) {
        data.io(source.read(offset, size))
      })
    }
  }
}

pub fn write_body(
  tx: Transaction,
  size: Int,
  digest: String,
  read: fn(Int, Int) -> Result(BitArray, Problem),
) -> Result(#(Transaction, String, Int, BitArray), Problem) {
  use _ <- result.try(valid_body(size, digest))
  use saved <- result.try(get(tx, state.body_key(digest)))
  let written = case saved {
    Some(index) -> Ok(index)
    None -> content.put(tx.view.storage, size, digest, read)
  }
  use index <- result.try(written)
  use bytes <- result.try(content.range(
    tx.view.storage,
    index,
    digest,
    size,
    0,
    size,
  ))
  Ok(#(set(tx, state.body_key(digest), Some(index)), digest, size, bytes))
}

fn valid_body(size: Int, digest: String) -> Result(Nil, Problem) {
  case size >= 0 && size <= service.max_doc_bytes() && data.is_hash(digest) {
    True -> Ok(Nil)
    False -> Error(problem.Invalid("invalid document byte size or digest"))
  }
}

fn refs(bytes: BitArray) -> Result(List(#(String, String)), Problem) {
  use text <- result.map(
    bit_array.to_string(bytes)
    |> result.replace_error(problem.Invalid("Markdown must be UTF-8")),
  )
  markdown.asset_refs(text)
}

type ReferenceMode {
  RequireAsset
  ImportLegacyReference
}

fn set_refs(
  tx: Transaction,
  id: String,
  old: List(#(String, String)),
  next: List(#(String, String)),
) -> Result(Transaction, Problem) {
  let keep = sets.from_list(next)
  use tx <- result.try(
    list.try_fold(old, tx, fn(work, ref) {
      case sets.contains(keep, ref) {
        True -> Ok(work)
        False -> remove_ref(work, id, ref.0, ref.1)
      }
    }),
  )
  index_refs(tx, id, next, RequireAsset)
}

fn remove_ref(
  tx: Transaction,
  id: String,
  hash: String,
  ext: String,
) -> Result(Transaction, Problem) {
  let tx =
    tx
    |> set(state.asset_reference_key(id, hash, ext), None)
    |> set(state.missing_asset_reference_key(id, hash, ext), None)
  let key = state.retained_asset_key(hash, ext)
  use retained <- result.try(get(tx, key))
  case retained {
    None -> Ok(tx)
    Some(_) -> {
      use referenced <- result.map(has_rows(
        tx,
        state.asset_reference_prefix(hash, ext),
      ))
      case referenced {
        True -> tx
        False -> set(tx, key, None) |> changed(model.AssetRemoved(hash, ext))
      }
    }
  }
}

fn set_ref(
  tx: Transaction,
  id: String,
  ref: #(String, String),
  mode: ReferenceMode,
) -> Result(Transaction, Problem) {
  let missing = state.missing_asset_reference_key(id, ref.0, ref.1)
  use previously_missing <- result.try(get(tx, missing))
  case previously_missing {
    Some(_) -> Ok(tx)
    None -> {
      use asset <- result.try(get(tx, state.asset_key(ref.0, ref.1)))
      use asset <- result.try(case asset {
        Some(_) -> Ok(asset)
        None -> {
          // A retained original serves only documents that already reference it,
          // including a trashed document being restored.
          use existing <- result.try(get(
            tx,
            state.asset_reference_key(id, ref.0, ref.1),
          ))
          case existing {
            Some(_) -> get(tx, state.retained_asset_key(ref.0, ref.1))
            None -> Ok(None)
          }
        }
      })
      case asset, mode {
        Some(_), _ ->
          Ok(set(tx, state.asset_reference_key(id, ref.0, ref.1), Some(id)))
        None, ImportLegacyReference -> Ok(set(tx, missing, Some(id)))
        None, RequireAsset ->
          Error(problem.PreconditionRequired("missing_objects"))
      }
    }
  }
}

fn index_refs(
  tx: Transaction,
  id: String,
  refs: List(#(String, String)),
  mode: ReferenceMode,
) -> Result(Transaction, Problem) {
  list.try_fold(refs, tx, fn(work, ref) { set_ref(work, id, ref, mode) })
}

fn old_refs(
  tx: Transaction,
  item: Object,
) -> Result(List(#(String, String)), Problem) {
  use root <- result.try(get(tx, state.body_key(item.body_hash)))
  use root <- result.try(option.to_result(
    root,
    data.corrupt("missing document body"),
  ))
  use bytes <- result.try(content.range(
    tx.view.storage,
    root,
    item.body_hash,
    item.size,
    0,
    item.size,
  ))
  refs(bytes)
}

fn purged_key(id: String) -> String {
  "purged/" <> state.segment(id)
}

fn create(
  tx: Transaction,
  item_id: String,
  dest: Target,
  name: String,
  kind: model.Kind,
  hash: String,
  size: Int,
) -> Result(#(Transaction, Object), Problem) {
  use _ <- result.try(validate_id(item_id))
  use _ <- result.try(parent(tx, dest))
  use existing <- result.try(get(tx, state.object_key(item_id)))
  use purged <- result.try(get(tx, purged_key(item_id)))
  use _ <- result.try(require(
    existing == None && purged == None,
    "object id already used",
  ))
  use _ <- result.try(validate_name(kind, dest.id, name))
  use _ <- result.try(free_name(tx, dest.id, name, item_id))
  let item =
    model.Object(
      item_id,
      kind,
      dest.id,
      name,
      1,
      tx.next.seq,
      tx.next.seq,
      0,
      0,
      tx.next.seq,
      hash,
      size,
      tx.now,
      None,
    )
  let tx =
    set(tx, state.child_key(dest.id, name), Some(item_id)) |> store_object(item)
  use tx <- result.try(mark_ancestors(tx, dest.id))
  Ok(#(tx, item))
}

fn asset_record(
  tx: Transaction,
  asset: model.Asset,
) -> Result(Transaction, Problem) {
  let key = state.asset_key(asset.sha256, asset.ext)
  let encoded = Some(json.to_string(records.asset(asset)))
  use current <- result.map(get(tx, key))
  case current == encoded {
    True -> tx
    False -> {
      let tx = case current {
        None ->
          set(
            tx,
            state.asset_version_key(asset.sha256, asset.ext),
            Some(int.to_string(tx.next.seq)),
          )
        Some(_) -> tx
      }
      set(tx, key, encoded)
      |> set(state.retained_asset_key(asset.sha256, asset.ext), None)
      |> changed(model.AssetChanged(asset))
    }
  }
}

fn put_share(tx: Transaction, share: model.Share, item: Object) -> Transaction {
  set(
    tx,
    state.share_key(share.token),
    Some(json.to_string(records.share(share))),
  )
  |> set(
    state.document_shares_prefix(item.id) <> state.segment(share.token),
    Some(share.token),
  )
  |> store_object(
    model.Object(
      ..item,
      share_rev: tx.next.seq,
      share_expanded_rev: tx.next.seq,
    ),
  )
}

fn revoke(tx: Transaction, token: String, item: Object) -> Transaction {
  set(tx, state.share_key(token), None)
  |> set("share-retired/" <> data.hash(<<token:utf8>>), Some("1"))
  |> set(state.document_shares_prefix(item.id) <> state.segment(token), None)
  |> store_object(model.Object(..item, share_rev: tx.next.seq))
}

fn rows(
  tx: Transaction,
  prefix: String,
) -> Result(List(#(String, String)), Problem) {
  // Scanning a subtree or a single object's references is bounded by the
  // size of the mutation. Ignore rows masked by earlier edits in this batch.
  use base <- result.try(scan(tx, prefix, None, []))
  let added =
    dict.to_list(tx.edits)
    |> list.filter_map(fn(entry) {
      case entry.1, string.starts_with(entry.0, prefix) {
        Some(value), True -> Ok(#(entry.0, value))
        _, _ -> Error(Nil)
      }
    })
  Ok(list.append(base, added))
}

fn scan(
  tx: Transaction,
  prefix: String,
  after: Option(String),
  acc: List(#(String, String)),
) -> Result(List(#(String, String)), Problem) {
  use rows <- result.try(tree.scan(
    tx.view.storage,
    tx.records_root,
    prefix,
    after,
    128,
  ))
  let acc =
    list.fold(rows, acc, fn(acc, row) {
      case dict.has_key(tx.edits, row.0) {
        True -> acc
        False -> [row, ..acc]
      }
    })
  case list.last(rows) {
    Error(_) -> Ok(acc)
    Ok(last) -> scan(tx, prefix, Some(last.0), acc)
  }
}

pub fn has_rows(tx: Transaction, prefix: String) -> Result(Bool, Problem) {
  let pending =
    dict.fold(tx.edits, False, fn(found, key, edit) {
      found || { string.starts_with(key, prefix) && edit != None }
    })
  case pending {
    True -> Ok(True)
    False -> has_persisted_row(tx, prefix, None)
  }
}

fn has_persisted_row(
  tx: Transaction,
  prefix: String,
  after: Option(String),
) -> Result(Bool, Problem) {
  use rows <- result.try(tree.scan(
    tx.view.storage,
    tx.records_root,
    prefix,
    after,
    64,
  ))
  case
    list.any(rows, fn(row) { !dict.has_key(tx.edits, row.0) }),
    list.last(rows)
  {
    True, _ -> Ok(True)
    False, Error(_) -> Ok(False)
    False, Ok(last) -> has_persisted_row(tx, prefix, Some(last.0))
  }
}

fn remove_document_shares(
  tx: Transaction,
  item: Object,
) -> Result(Transaction, Problem) {
  use shares <- result.try(rows(tx, state.document_shares_prefix(item.id)))
  Ok(list.fold(shares, tx, fn(tx, entry) { revoke(tx, entry.1, item) }))
}

fn trash_tree(
  tx: Transaction,
  item: Object,
  recursive: Bool,
  group: String,
) -> Result(Transaction, Problem) {
  use origin <- result.try(follow_path(tx, item.id, []))
  let tx = case item.kind {
    model.Document -> remove_document_shares(tx, item)
    model.Folder -> {
      use children <- result.try(rows(tx, state.children_prefix(item.id)))
      use _ <- result.try(require(
        recursive || children == [],
        "folder is not empty",
      ))
      list.try_fold(children, tx, fn(tx, entry) {
        use child <- result.try(object(tx, entry.1))
        trash_tree(tx, child, True, group)
      })
    }
  }
  use tx <- result.try(tx)
  let item =
    model.Object(
      ..item,
      deleted_at: Some(tx.now),
      share_rev: tx.next.seq,
      tree_rev: tx.next.seq,
    )
  Ok(
    set(tx, state.child_key(item.parent, item.name), None)
    |> set(state.trash_key(item.id), Some(item.id))
    |> set(state.trash_origin_key(item.id), Some(origin))
    |> set(trash_group_key(item.id), Some(group))
    |> set(
      trash_child_prefix(group, item.parent) <> state.segment(item.id),
      Some(item.id),
    )
    |> store_object(item),
  )
}

fn trash_group_key(id: String) -> String {
  "trash-group/" <> state.segment(id)
}

fn trash_child_prefix(group: String, parent: String) -> String {
  "trash-child/" <> group <> "/" <> state.segment(parent) <> "/"
}

fn remove_trash_links(
  tx: Transaction,
  item: Object,
  group: Option(String),
) -> Transaction {
  let tx =
    set(tx, state.trash_key(item.id), None)
    |> set(state.trash_origin_key(item.id), None)
    |> set(trash_group_key(item.id), None)
  case group {
    Some(group) ->
      set(
        tx,
        trash_child_prefix(group, item.parent) <> state.segment(item.id),
        None,
      )
    None -> tx
  }
}

fn trash_children(
  tx: Transaction,
  item: Object,
  group: Option(String),
) -> Result(List(#(String, String)), Problem) {
  case item.kind, group {
    model.Folder, Some(group) -> rows(tx, trash_child_prefix(group, item.id))
    _, _ -> Ok([])
  }
}

fn restore_tree(
  tx: Transaction,
  item: Object,
  dest: String,
  name: String,
) -> Result(#(Transaction, Object), Problem) {
  use group <- result.try(get(tx, trash_group_key(item.id)))
  use children <- result.try(trash_children(tx, item, group))
  let prepare = case item.kind {
    model.Folder -> Ok(tx)
    model.Document -> {
      use refs <- result.try(old_refs(tx, item))
      set_refs(tx, item.id, [], refs)
    }
  }
  use tx <- result.try(prepare)
  let tx = remove_trash_links(tx, item, group)
  let item =
    model.Object(
      ..item,
      parent: dest,
      name:,
      generation: item.generation + 1,
      location_rev: tx.next.seq,
      tree_rev: tx.next.seq,
      deleted_at: None,
    )
  let tx =
    set(tx, state.child_key(dest, name), Some(item.id)) |> store_object(item)
  use tx <- result.map(
    list.try_fold(children, tx, fn(tx, row) {
      use child <- result.try(object(tx, row.1))
      use #(tx, _) <- result.map(restore_tree(tx, child, item.id, child.name))
      tx
    }),
  )
  #(tx, item)
}

fn purge_tree(tx: Transaction, item: Object) -> Result(Transaction, Problem) {
  use group <- result.try(get(tx, trash_group_key(item.id)))
  use children <- result.try(trash_children(tx, item, group))
  use tx <- result.try(case item.kind {
    model.Folder -> Ok(tx)
    model.Document -> {
      use references <- result.try(old_refs(tx, item))
      set_refs(tx, item.id, references, [])
    }
  })
  use tx <- result.map(
    list.try_fold(children, tx, fn(tx, row) {
      use child <- result.try(object(tx, row.1))
      purge_tree(tx, child)
    }),
  )
  remove_trash_links(tx, item, group)
  |> set(state.object_key(item.id), None)
  |> set(purged_key(item.id), Some("1"))
  |> changed(model.ObjectPurged(item.id))
}

fn write_document(
  tx: Transaction,
  target: Target,
  rev: Int,
  body: model.Body,
  visible: Audience,
) -> Result(#(Transaction, Object), Problem) {
  use item <- result.try(same_generation(tx, target))
  use _ <- result.try(live(item))
  use _ <- result.try(require(
    item.kind == model.Document && item.content_rev == rev,
    "document content changed",
  ))
  use _ <- result.try(audience(tx, visible, Some(item)))
  use before <- result.try(old_refs(tx, item))
  use #(tx, digest, size, bytes) <- result.try(put_body(
    tx,
    Some(item),
    body,
    visible,
  ))
  use references <- result.try(refs(bytes))
  use tx <- result.try(set_refs(tx, item.id, before, references))
  let item =
    model.Object(
      ..item,
      body_hash: digest,
      size:,
      content_rev: tx.next.seq,
      tree_rev: tx.next.seq,
      updated_at: tx.now,
    )
  use tx <- result.try(mark_ancestors(store_object(tx, item), item.parent))
  let tx =
    Transaction(..tx, written: dict.insert(tx.written, target.id, target))
  Ok(#(tx, item))
}

fn move_object(
  tx: Transaction,
  item: Object,
  dest: String,
  name: String,
) -> Result(#(Transaction, Object), Problem) {
  let old_parent = item.parent
  let tx = set(tx, state.child_key(item.parent, item.name), None)
  let item =
    model.Object(
      ..item,
      parent: dest,
      name:,
      location_rev: tx.next.seq,
      tree_rev: tx.next.seq,
    )
  let tx =
    set(tx, state.child_key(dest, name), Some(item.id))
    |> store_object(item)
  use tx <- result.try(mark_ancestors(tx, old_parent))
  use tx <- result.try(mark_ancestors(tx, dest))
  Ok(#(tx, item))
}

fn apply_command(
  tx: Transaction,
  op_id: String,
  command: Command,
) -> Result(Transaction, Problem) {
  case command {
    model.CreateDocument(id, dest, name, body, visible) -> {
      use _ <- result.try(audience(tx, visible, None))
      use #(tx, digest, size, bytes) <- result.try(put_body(
        tx,
        None,
        body,
        visible,
      ))
      use references <- result.try(refs(bytes))
      use name <- result.try(new_name(tx, model.Document, dest.id, name, 1))
      use #(tx, item) <- result.try(create(
        tx,
        id,
        dest,
        name,
        model.Document,
        digest,
        size,
      ))
      use tx <- result.try(set_refs(tx, id, [], references))
      outcome(tx, op_id, Some(item))
    }
    model.CreateFolder(id, dest, name, visible) -> {
      use _ <- result.try(audience(tx, visible, None))
      use name <- result.try(new_name(tx, model.Folder, dest.id, name, 1))
      use #(tx, item) <- result.try(create(
        tx,
        id,
        dest,
        name,
        model.Folder,
        "",
        0,
      ))
      outcome(tx, op_id, Some(item))
    }
    model.Write(target, rev, body, visible) -> {
      use #(tx, item) <- result.try(write_document(
        tx,
        target,
        rev,
        body,
        visible,
      ))
      outcome(tx, op_id, Some(item))
    }
    model.WriteRenaming(target, rev, body, visible, location, name) -> {
      use #(tx, item) <- result.try(write_document(
        tx,
        target,
        rev,
        body,
        visible,
      ))
      case item.location_rev == location && item.name != name {
        False -> outcome(tx, op_id, Some(item))
        True -> {
          use _ <- result.try(validate_name(item.kind, item.parent, name))
          use occupied <- result.try(get(tx, state.child_key(item.parent, name)))
          use name <- result.try(case occupied {
            None -> Ok(name)
            Some(id) if id == item.id -> Ok(name)
            Some(_) -> new_name(tx, item.kind, item.parent, name, 2)
          })
          use #(tx, item) <- result.try(move_object(tx, item, item.parent, name))
          outcome(tx, op_id, Some(item))
        }
      }
    }
    model.ImportManifest(upload, key, sha256, dest, visible) ->
      import_manifest(
        tx,
        op_id,
        importer.Reference(upload, key, sha256),
        dest,
        visible,
      )
    model.Move(target, rev, dest, name, visible) -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(live(item))
      use _ <- result.try(require(
        item.location_rev == rev,
        "object location changed",
      ))
      use _ <- result.try(audience(tx, visible, Some(item)))
      use _ <- result.try(parent(tx, dest))
      use _ <- result.try(check_ancestors(tx, dest.id, item.id))
      use _ <- result.try(validate_name(item.kind, dest.id, name))
      use _ <- result.try(free_name(tx, dest.id, name, item.id))
      use #(tx, item) <- result.try(move_object(tx, item, dest.id, name))
      outcome(tx, op_id, Some(item))
    }
    model.Delete(target, position, body, tree, recursive) -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(live(item))
      use _ <- result.try(require(
        item.location_rev == position
          && item.content_rev == body
          && item.tree_rev == tree,
        "object or its subtree changed",
      ))
      let group = tx.next.commit_id <> "/" <> state.segment(item.id)
      use tx <- result.try(trash_tree(tx, item, recursive, group))
      use tx <- result.try(mark_ancestors(tx, item.parent))
      outcome(tx, op_id, Some(item))
    }
    model.Restore(target, dest, name, visible) -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(deleted(item))
      use _ <- result.try(audience(tx, visible, Some(item)))
      use _ <- result.try(parent(tx, dest))
      use _ <- result.try(validate_name(item.kind, dest.id, name))
      use _ <- result.try(free_name(tx, dest.id, name, item.id))
      use #(tx, item) <- result.try(restore_tree(tx, item, dest.id, name))
      use tx <- result.try(mark_ancestors(tx, dest.id))
      outcome(tx, op_id, Some(item))
    }
    model.Purge(target, rev) -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(deleted(item))
      use _ <- result.try(require(item.tree_rev == rev, "trash version changed"))
      use tx <- result.try(purge_tree(tx, item))
      outcome(tx, op_id, None)
    }
    model.PublishAsset(upload, sha256, ext, target, visible) -> {
      use item <- result.try(case target {
        None -> Ok(None)
        Some(target) -> {
          use item <- result.try(same_generation(tx, target))
          use _ <- result.map(live(item))
          Some(item)
        }
      })
      use _ <- result.try(audience(tx, visible, item))
      use scope <- result.try(stage_scope(tx))
      use _ <- result.try(stage_plan(scope, upload, item, visible))
      use media <- result.try(
        stage.resolve_asset(scope, upload, sha256, ext)
        |> result.map_error(stage_error),
      )
      let asset =
        model.Asset(
          sha256,
          ext,
          media.mime,
          media.size,
          stage.payload_path(sha256, media.ext),
          media.width,
          media.height,
        )
      use tx <- result.try(asset_record(tx, asset))
      outcome(tx, op_id, None)
    }
    model.RemoveAsset(hash, ext, force) -> {
      use _ <- result.try(require(data.is_hash(hash), "invalid asset hash"))
      use current <- result.try(get(tx, state.asset_key(hash, ext)))
      use _ <- result.try(require(current != None, "no such published asset"))
      use version <- result.try(get(tx, state.asset_version_key(hash, ext)))
      use version <- result.try(case version {
        None -> Ok(1)
        Some(version) ->
          int.parse(version)
          |> result.replace_error(data.corrupt("invalid asset version"))
      })
      use _ <- result.try(require(
        version <= tx.base.seq,
        "asset was published after the request cursor",
      ))
      use referenced <- result.try(has_rows(
        tx,
        state.asset_reference_prefix(hash, ext),
      ))
      use _ <- result.try(require(
        force || !referenced,
        "asset is still referenced",
      ))
      let tx = set(tx, state.asset_key(hash, ext), None)
      use tx <- result.try(case referenced, current {
        True, Some(record) -> {
          use asset <- result.map(state.value(record, records.asset_decoder()))
          set(tx, state.retained_asset_key(hash, ext), Some(record))
          |> changed(model.AssetRetained(asset))
        }
        _, _ -> Ok(changed(tx, model.AssetRemoved(hash, ext)))
      })
      outcome(tx, op_id, None)
    }
    model.OpenShare(target, nonce, rev, visible) -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(live(item))
      use _ <- result.try(require(
        item.kind == model.Document && item.content_rev == rev,
        "shared document content changed",
      ))
      use _ <- result.try(audience(tx, visible, Some(item)))
      use _ <- result.try(require(
        string.code_unit_size(nonce) >= 16
          && string.code_unit_size(nonce) <= 128,
        "invalid share creation nonce",
      ))
      use token <- result.try(share_locator.reserve_sync(
        control.new(tx.root),
        tx.view.location.namespace,
        tx.workspace.id,
        tx.actor.user_id,
        target,
        op_id,
        nonce,
      ))
      use existing <- result.try(get(tx, state.share_key(token)))
      use spent <- result.try(get(
        tx,
        "share-retired/" <> data.hash(<<token:utf8>>),
      ))
      use _ <- result.try(require(
        existing == None && spent == None,
        "share token already used",
      ))
      use tx <- result.try(outcome(
        put_share(
          tx,
          model.Share(token, target, tx.actor.user_id, tx.now),
          item,
        ),
        op_id,
        Some(item),
      ))
      case tx.outcomes {
        [result, ..rest] ->
          Ok(
            Transaction(..tx, outcomes: [
              model.Outcome(..result, token: Some(token)),
              ..rest
            ]),
          )
        [] -> Error(data.corrupt("missing share outcome"))
      }
    }
    model.RevokeShare(token, target, rev) -> {
      use item <- result.try(same_generation(tx, target))
      use _ <- result.try(require(
        item.share_rev == rev,
        "share version changed",
      ))
      use found <- result.try(get(tx, state.share_key(token)))
      use found <- result.try(option.to_result(
        found,
        problem.Missing("no such share"),
      ))
      use current <- result.try(state.value(found, records.share_decoder()))
      use _ <- result.try(require(
        current.target == target,
        "share target changed",
      ))
      let tx = revoke(tx, token, item)
      let tx = Transaction(..tx, revocations: [target, ..tx.revocations])
      outcome(tx, op_id, Some(item))
    }
    model.RenameWorkspace(name, revision) -> {
      use _ <- result.try(state.authorize(tx.view, tx.actor, account.Admin))
      use _ <- result.try(require(
        revision == tx.view.commit.revision,
        "workspace changed",
      ))
      use name <- result.try(
        account.workspace_name(name) |> result.map_error(problem.Invalid),
      )
      outcome(
        workspace(tx, account.Workspace(..tx.workspace, name:)),
        op_id,
        None,
      )
    }
    model.RemoveWorkspace(revision) -> {
      use _ <- result.try(state.authorize(tx.view, tx.actor, account.Owner))
      use _ <- result.try(require(
        revision == tx.view.commit.revision,
        "workspace changed",
      ))
      let tx =
        Transaction(..tx, terminated: True) |> changed(model.WorkspaceRemoved)
      outcome(tx, op_id, None)
    }
  }
}

pub fn op_key(actor: Actor, op_id: String) -> String {
  "operation/" <> state.segment(actor.user_id) <> "/" <> state.segment(op_id)
}

pub fn authorize_commands(
  actor: Actor,
  commands: List(model.Operation),
) -> Result(Nil, Problem) {
  list.try_each(commands, fn(op) {
    let scope = case op.command {
      model.OpenShare(..) | model.RevokeShare(..) -> account.ScopeShare
      model.RenameWorkspace(..) | model.RemoveWorkspace(..) ->
        account.ScopeAdmin
      _ -> account.ScopeWrite
    }
    state.require_scope(actor, scope)
  })
}

pub fn apply(
  tx: Transaction,
  commands: List(model.Operation),
  dependency: fn(Transaction, Command, model.Dependency) ->
    Result(Transaction, Problem),
) -> Result(Transaction, Problem) {
  use tx <- result.try(
    list.try_fold(commands, tx, fn(tx, op) {
      use _ <- result.try(require(!tx.terminated, "workspace terminated"))
      use _ <- result.try(validate_id(op.op_id))
      let key = op_key(tx.actor, op.op_id)
      use previous <- result.try(get(tx, key))
      use _ <- result.try(require(previous == None, "operation id already used"))
      use tx <- result.try(
        list.try_fold(op.dependencies, tx, fn(tx, dep) {
          dependency(tx, op.command, dep)
        }),
      )
      use tx <- result.try(apply_command(tx, op.op_id, op.command))
      Ok(set(tx, key, Some(int.to_string(tx.next.seq))))
    }),
  )
  validate_private(tx)
}

type MigrationEdit {
  MigrationEdit(
    keys: List(String),
    apply: fn(Transaction) -> Result(Transaction, Problem),
  )
}

type ImportBody {
  ImportBody(
    bytes: BitArray,
    hash: String,
    references: Result(List(#(String, String)), Problem),
  )
}

/// Resolve a bounded import's known keys against exactly its starting root.
pub fn import_items(
  tx: Transaction,
  items: List(MigrationItem),
) -> Result(Transaction, Problem) {
  let edits = list.map(items, migration_edit)
  let keys = list.flat_map(edits, fn(edit) { edit.keys })
  use found <- result.try(tree.get_many(tx.view.storage, tx.records_root, keys))
  let prefetched =
    list.fold(keys, dict.new(), fn(known, key) {
      dict.insert(known, key, dict.get(found, key) |> option.from_result)
    })
  use tx <- result.map(
    list.try_fold(edits, Transaction(..tx, prefetched:), fn(tx, edit) {
      edit.apply(tx)
    }),
  )
  Transaction(..tx, prefetched: dict.new())
}

fn create_keys(id: String, parent: String, name: String) -> List(String) {
  let keys = [
    state.object_key(id),
    purged_key(id),
    state.child_key(parent, name),
  ]
  case parent {
    "" -> keys
    _ -> [state.object_key(parent), ..keys]
  }
}

fn import_body(bytes: BitArray) -> ImportBody {
  ImportBody(bytes, data.hash(bytes), refs(bytes))
}

fn import_body_keys(id: String, body: ImportBody) -> List(String) {
  let references = result.unwrap(body.references, [])
  [
    state.body_key(body.hash),
    ..list.flat_map(references, fn(ref) {
      [
        state.missing_asset_reference_key(id, ref.0, ref.1),
        state.asset_key(ref.0, ref.1),
        state.asset_reference_key(id, ref.0, ref.1),
      ]
    })
  ]
}

fn migration_edit(item: MigrationItem) -> MigrationEdit {
  case item {
    model.ImportFolder(id, at, name) ->
      MigrationEdit(create_keys(id, at, name), fn(tx) {
        use parent <- result.try(migration_parent(tx, at))
        use #(tx, _) <- result.map(create(
          tx,
          id,
          parent,
          name,
          model.Folder,
          "",
          0,
        ))
        tx
      })
    model.ImportDocument(id, at, name, bytes, mtime) -> {
      let body = import_body(bytes)
      let keys =
        list.append(create_keys(id, at, name), import_body_keys(id, body))
      MigrationEdit(keys, fn(tx) {
        use parent <- result.try(migration_parent(tx, at))
        use #(tx, size) <- result.try(save_import_body(tx, body))
        use references <- result.try(body.references)
        use #(tx, object) <- result.try(create(
          tx,
          id,
          parent,
          name,
          model.Document,
          body.hash,
          size,
        ))
        use tx <- result.map(index_refs(
          tx,
          id,
          references,
          ImportLegacyReference,
        ))
        store_object(tx, model.Object(..object, updated_at: mtime))
      })
    }
    model.ImportTrash(id, original, bytes, deleted_at) -> {
      let body = import_body(bytes)
      MigrationEdit(
        [state.object_key(id), ..import_body_keys(id, body)],
        fn(tx) {
          import_trash(
            tx,
            id,
            original,
            body,
            deleted_at,
            ImportLegacyReference,
          )
        },
      )
    }
    model.ImportAsset(asset) ->
      MigrationEdit([state.asset_key(asset.sha256, asset.ext)], fn(tx) {
        use _ <- result.try(require(
          data.is_hash(asset.sha256)
            && asset.payload_path == stage.payload_path(asset.sha256, asset.ext),
          "invalid imported asset location",
        ))
        asset_record(tx, asset)
      })
    model.ImportShare(share) ->
      MigrationEdit(
        [state.object_key(share.target.id), state.share_key(share.token)],
        fn(tx) {
          use item <- result.try(same_generation(tx, share.target))
          use _ <- result.try(live(item))
          use existing <- result.try(get(tx, state.share_key(share.token)))
          use _ <- result.try(require(
            existing == None && item.kind == model.Document,
            "invalid imported share",
          ))
          Ok(put_share(tx, share, item))
        },
      )
  }
}

fn import_trash(
  tx: Transaction,
  id: String,
  original: Option(#(String, String)),
  body: ImportBody,
  deleted_at: Int,
  mode: ReferenceMode,
) -> Result(Transaction, Problem) {
  use _ <- result.try(validate_id(id))
  use existing <- result.try(get(tx, state.object_key(id)))
  use _ <- result.try(require(existing == None, "object id already used"))
  use #(tx, size) <- result.try(save_import_body(tx, body))
  use references <- result.try(body.references)
  use tx <- result.try(index_refs(tx, id, references, mode))
  let name = case original {
    Some(path) -> path.1
    None -> ""
  }
  let object =
    model.Object(
      id,
      model.Document,
      "",
      name,
      1,
      tx.next.seq,
      tx.next.seq,
      0,
      0,
      tx.next.seq,
      body.hash,
      size,
      deleted_at,
      Some(deleted_at),
    )
  let tx = case original {
    Some(#(folder, name)) ->
      set(tx, state.trash_origin_key(id), Some(path.join(folder, name)))
    None -> tx
  }
  Ok(set(tx, state.trash_key(id), Some(id)) |> store_object(object))
}

fn migration_parent(tx: Transaction, id: String) -> Result(Target, Problem) {
  case id {
    "" -> Ok(model.Target("", 0))
    _ -> {
      use object <- result.map(object(tx, id))
      model.Target(id, object.generation)
    }
  }
}

fn save_import_body(
  tx: Transaction,
  body: ImportBody,
) -> Result(#(Transaction, Int), Problem) {
  let size = bit_array.byte_size(body.bytes)
  use _ <- result.try(valid_body(size, body.hash))
  let key = state.body_key(body.hash)
  use saved <- result.try(get(tx, key))
  case saved {
    Some(_) -> Ok(#(tx, size))
    None -> {
      use index <- result.map(
        content.put(tx.view.storage, size, body.hash, fn(offset, size) {
          bit_array.slice(body.bytes, offset, size)
          |> result.replace_error(data.corrupt("invalid Markdown byte range"))
        }),
      )
      #(set(tx, key, Some(index)), size)
    }
  }
}

fn import_manifest(
  tx: Transaction,
  op_id: String,
  reference: importer.Reference,
  dest: Target,
  expected: Audience,
) -> Result(Transaction, Problem) {
  use _ <- result.try(parent(tx, dest))
  use _ <- result.try(audience(tx, expected, None))
  use scope <- result.try(stage_scope(tx))
  use manifest <- result.try(
    importer.open(scope, reference) |> result.map_error(import_error),
  )
  use _ <- result.try(require(
    importer.audience(manifest) == stage.Audience(expected.members_rev, None),
    "import manifest audience differs",
  ))
  let salt = op_id
  use tx <- result.try(
    importer.fold(manifest, tx, fn(tx, index, item) {
      use tx <- result.try(import_entry(tx, manifest, dest, salt, item))
      case index % 64 {
        63 -> flush(tx)
        _ -> Ok(tx)
      }
    }),
  )
  outcome(tx, op_id, None)
}

fn import_error(error: importer.Error) -> Problem {
  case error {
    importer.Stage(error) -> stage_error(error)
    importer.Index(error) -> error
    importer.Storage(error) -> problem.storage_problem(error)
    _ -> problem.Conflict("staged import manifest is invalid")
  }
}

fn import_entry(
  tx: Transaction,
  manifest: importer.Manifest,
  dest: Target,
  salt: String,
  item: importer.Item,
) -> Result(Transaction, Problem) {
  case item {
    importer.Media(_, hash, ext, mime, size, width, height) -> {
      let path = stage.payload_path(hash, ext)
      use stat <- result.try(data.io(tx.view.space.stat(path)))
      use _ <- result.try(require(
        !stat.is_dir && stat.size == size,
        "imported media changed before publication",
      ))
      asset_record(tx, model.Asset(hash, ext, mime, size, path, width, height))
    }
    importer.Folder(path) -> {
      use #(tx, _) <- result.map(import_folders(
        tx,
        dest,
        salt,
        split_folders(path),
        "",
      ))
      tx
    }
    importer.Markdown(path, hash, size) -> {
      let #(folder, name) = path.split(path)
      use #(tx, dest) <- result.try(import_folders(
        tx,
        dest,
        salt,
        split_folders(folder),
        "",
      ))
      use bytes <- result.try(
        importer.body(manifest, hash, size) |> result.map_error(import_error),
      )
      let body = import_body(bytes)
      use #(tx, size) <- result.try(save_import_body(tx, body))
      use references <- result.try(body.references)
      let id = import_id(salt, "document", path)
      use #(tx, _) <- result.try(create(
        tx,
        id,
        dest,
        name,
        model.Document,
        body.hash,
        size,
      ))
      set_refs(tx, id, [], references)
    }
    importer.Trash(path, hash, size) -> {
      use bytes <- result.try(
        importer.body(manifest, hash, size) |> result.map_error(import_error),
      )
      import_trash(
        tx,
        import_id(salt, "trash", path),
        None,
        import_body(bytes),
        tx.now,
        RequireAsset,
      )
    }
  }
}

fn import_id(salt: String, kind: String, path: String) -> String {
  "obj_" <> data.hash(<<salt:utf8, 0, kind:utf8, 0, path:utf8>>)
}

fn split_folders(folder: String) -> List(String) {
  case folder {
    "" -> []
    _ -> string.split(folder, "/")
  }
}

fn import_folders(
  tx: Transaction,
  dest: Target,
  salt: String,
  segments: List(String),
  previous: String,
) -> Result(#(Transaction, Target), Problem) {
  case segments {
    [] -> Ok(#(tx, dest))
    [name, ..remaining] -> {
      let current = path.join(previous, name)
      let id = import_id(salt, "folder", current)
      use existing <- result.try(get(tx, state.object_key(id)))
      use #(tx, item) <- result.try(case existing {
        None -> create(tx, id, dest, name, model.Folder, "", 0)
        Some(raw) -> {
          use folder <- result.try(state.value(raw, records.object_decoder()))
          use _ <- result.map(require(
            folder.kind == model.Folder
              && folder.parent == dest.id
              && folder.deleted_at == None
              && folder.location_rev == tx.next.seq
              && folder.generation == 1,
            "import folder identity was already used",
          ))
          #(tx, folder)
        }
      })
      import_folders(
        tx,
        model.Target(item.id, item.generation),
        salt,
        remaining,
        current,
      )
    }
  }
}
