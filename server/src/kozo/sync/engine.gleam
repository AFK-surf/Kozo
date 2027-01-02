//// The workspace publication authority. Every completed operation, including
//// a rejection or cancellation, resolves against the same conditional head.

import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/id
import kozo/store/model as account
import kozo/store/workspace_record.{type Location, type Origin}
import kozo/sync/content
import kozo/sync/data
import kozo/sync/digest as canonical
import kozo/sync/head
import kozo/sync/migration_checkpoint.{type Checkpoint}
import kozo/sync/model.{
  type Actor, type Batch, type BatchKey, type Cursor, type Query, type Receipt,
  type ReceiptStatus,
}
import kozo/sync/reachability
import kozo/sync/records.{type Commit, Commit}
import kozo/sync/state.{type View}
import kozo/sync/transaction.{type Transaction}
import kozo/sync/tree

pub fn digest(operations: List(model.Operation)) -> String {
  canonical.digest(operations)
}

fn save_commit(
  storage: Storage,
  commit: Commit,
) -> Result(head.Pointer, Problem) {
  use reference <- result.map(data.put(
    storage,
    "commits",
    data.bytes(records.commit(commit)),
  ))
  head.Pointer(commit.cursor, commit.parent, reference)
}

fn genesis(workspace: account.Workspace, cursor: Cursor) -> Commit {
  Commit(
    cursor:,
    parent: "",
    parent_ref: "",
    records: tree.empty,
    changes: tree.empty,
    history: tree.empty,
    receipts: tree.empty,
    receipt_link: None,
    workspace:,
    revision: 1,
    members_rev: 1,
    terminated: False,
    restore_id: None,
  )
}

pub fn initialize(
  root: Storage,
  workspace: account.Workspace,
) -> Result(View, Problem) {
  use space <- result.try(state.scoped(root, workspace.id))
  use registered <- result.try(workspace_record.read(
    control.new(root),
    workspace.id,
  ))
  let opened = case registered {
    Some(workspace_record.Synced(location)) ->
      state.open_registered(root, workspace.id, location)
    Some(_) -> Error(problem.Conflict("workspace id already registered"))
    None -> {
      use location <- result.try(head.prepare(space))
      let commit =
        genesis(workspace, model.Cursor(id.new("epoch"), 1, id.new("commit")))
      let publication = head.content(space, location)
      let storage = head.payload(publication, commit.cursor.epoch)
      use pointer <- result.try(save_commit(storage, commit))
      use _ <- result.try(head.publish_initial(
        publication,
        location.format,
        pointer,
      ))
      use location <- result.try(workspace_record.activate(
        control.new(root),
        workspace.id,
        None,
        location,
      ))
      state.open_registered(root, workspace.id, location)
    }
  }
  use view <- result.try(opened)
  use original <- result.try(state.at_sequence(view, 1))
  case
    view.location.migration == None && original.commit.workspace == workspace
  {
    True -> Ok(view)
    False ->
      Error(problem.Conflict(
        "workspace creation does not match the published origin",
      ))
  }
}

fn prefix(actor: Actor, key: BatchKey) -> String {
  let user = state.segment(actor.user_id)
  case key {
    model.Replica(replica, _) ->
      "replica/" <> user <> "/" <> state.segment(replica) <> "/"
    model.Idempotent(key) ->
      "independent/" <> user <> "/" <> state.segment(key) <> "/"
  }
}

fn receipt_key(actor: Actor, key: BatchKey) -> String {
  let base = prefix(actor, key)
  case key {
    model.Replica(_, number) -> base <> "receipt/" <> content.sequence(number)
    model.Idempotent(_) -> base <> "receipt"
  }
}

pub fn bounded_token(value: String) -> Bool {
  value != "" && string.code_unit_size(value) <= 128
}

pub fn validate(query: Query) -> Result(Nil, Problem) {
  let valid = case query.key {
    model.Replica(replica, n) ->
      bounded_token(replica)
      && n >= 1
      && query.consumed >= 0
      && query.consumed < n
    model.Idempotent(key) -> bounded_token(key) && query.consumed == 0
  }
  case valid && data.is_hash(query.digest) {
    True -> Ok(Nil)
    False ->
      Error(problem.Invalid("invalid sync key, digest or consumed watermark"))
  }
}

fn lookup(
  view: View,
  actor: Actor,
  query: Query,
) -> Result(ReceiptStatus, Problem) {
  let key = query.key
  let old = case key {
    model.Idempotent(_) -> Ok(False)
    model.Replica(_, number) -> {
      use acked <- result.map(state.receipt_integer(
        view,
        prefix(actor, key) <> "consumed",
      ))
      number <= acked
    }
  }
  use old <- result.try(old)
  case old {
    True -> Ok(model.Archived)
    False -> {
      use reference <- result.try(state.receipt_row(
        view,
        receipt_key(actor, key),
      ))
      case reference {
        None -> Ok(model.Unknown)
        Some(reference) -> {
          use bytes <- result.try(data.get(view.storage, "receipts", reference))
          use receipt <- result.try(data.decode(
            bytes,
            records.receipt_decoder(),
          ))
          case
            receipt.key == key,
            receipt.digest == query.digest && receipt.base == query.base
          {
            False, _ ->
              Error(data.corrupt("receipt stored under the wrong key"))
            True, False ->
              Error(problem.Conflict(
                "batch key already used with different content",
              ))
            True, True -> Ok(model.Found(receipt))
          }
        }
      }
    }
  }
}

pub fn status(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  query: Query,
) -> Result(ReceiptStatus, Problem) {
  use _ <- result.try(state.require_scope(actor, account.ScopeRead))
  use _ <- result.try(validate(query))
  use _ <- result.try(actor.revalidate())
  use view <- result.try(state.require_view(root, workspace_id))
  case view.commit.terminated {
    True -> terminal_receipt(view, actor, query) |> result.map(model.Found)
    False -> {
      use _ <- result.try(state.authorize(view, actor, account.Member))
      use _ <- result.try(state.verify_cursor(view, query.base))
      lookup(view, actor, query)
    }
  }
}

/// A leave receipt can outlive membership. Confirm the caller's own accepted
/// operation and its commit without returning workspace contents.
pub fn confirm_leave(
  view: View,
  actor: Actor,
  query: Query,
) -> Result(Nil, Problem) {
  use _ <- result.try(state.not_terminated(view))
  use _ <- result.try(validate(query))
  use found <- result.try(lookup(view, actor, query))
  let missing = problem.Missing("no such workspace")
  case found {
    model.Found(model.Receipt(decision: model.Accepted(_), cursor: at, ..)) -> {
      use published <- result.try(state.checked_view(view, at))
      case
        published.commit.receipt_link == Some(receipt_key(actor, query.key)),
        account.membership(published.commit.workspace, actor.user_id)
      {
        True, Error(_) -> Ok(Nil)
        _, _ -> Error(missing)
      }
    }
    _ -> Error(missing)
  }
}

fn terminal_receipt(
  view: View,
  actor: Actor,
  query: Query,
) -> Result(Receipt, Problem) {
  let missing = problem.Missing("no such workspace")
  let expected_link = receipt_key(actor, query.key)
  case
    account.membership(view.commit.workspace, actor.user_id),
    view.commit.receipt_link
  {
    Ok(account.Membership(role: account.Owner, ..)), Some(link)
      if link == expected_link
    -> {
      use _ <- result.try(
        state.verify_cursor(view, query.base) |> result.replace_error(missing),
      )
      use receipt <- result.try(lookup(view, actor, query))
      case receipt {
        model.Found(model.Receipt(decision: model.Accepted(_), ..) as receipt)
          if receipt.cursor == view.commit.cursor
        -> Ok(receipt)
        _ -> Error(missing)
      }
    }
    _, _ -> Error(missing)
  }
}

type Added(a) {
  Added(
    transaction: Transaction,
    decision: model.Decision,
    attribute: Option(a),
  )
}

pub fn push(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  batch: Batch,
) -> Result(Receipt, Problem) {
  push_checked(root, workspace_id, actor, batch, fn(_) { Ok(Nil) })
}

pub fn push_checked(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  batch: Batch,
  check_receipt: fn(Receipt) -> Result(Nil, Problem),
) -> Result(Receipt, Problem) {
  use _ <- result.try(
    case batch.commands != [] && digest(batch.commands) == batch.digest {
      True -> Ok(Nil)
      False ->
        Error(problem.Invalid(
          "batch commands are empty or their digest does not match",
        ))
    },
  )
  use _ <- result.try(transaction.authorize_commands(actor, batch.commands))
  let query = model.Query(batch.key, batch.digest, batch.base, batch.consumed)
  use #(receipt, _) <- result.map(
    run(root, workspace_id, actor, query, True, fn(tx) {
      let proposed = case transaction.apply(tx, batch.commands, dependency) {
        Ok(tx) ->
          Ok(Added(tx, model.Accepted(list.reverse(tx.outcomes)), Some(Nil)))
        Error(problem.Conflict(message)) ->
          Ok(Added(tx, model.Rejected(message), None))
        Error(problem.Missing(_)) ->
          Ok(Added(tx, model.Rejected("object_missing"), None))
        Error(problem.Forbidden(_)) ->
          Ok(Added(tx, model.Rejected("forbidden"), None))
        Error(other) -> Error(other)
      }
      use proposed <- result.try(proposed)
      use _ <- result.map(
        check_receipt(make_receipt(tx.next, query, proposed.decision)),
      )
      proposed
    }),
  )
  receipt
}

pub fn cancel(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  query: Query,
) -> Result(Receipt, Problem) {
  use _ <- result.try(state.require_scope(actor, account.ScopeWrite))
  use #(receipt, _) <- result.map(
    run(root, workspace_id, actor, query, True, fn(tx) {
      Ok(Added(tx, model.Cancelled, Some(Nil)))
    }),
  )
  receipt
}

pub fn alter_workspace(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  query: Query,
  transform: fn(View) -> Result(#(account.Workspace, a), Problem),
) -> Result(#(Receipt, Option(a)), Problem) {
  run(root, workspace_id, actor, query, False, fn(tx) {
    use #(updated, value) <- result.try(transform(tx.view))
    case
      updated.id == tx.workspace.id
      && updated.created_by == tx.workspace.created_by
      && updated.created_at == tx.workspace.created_at
    {
      True ->
        Ok(Added(
          transaction.workspace(tx, updated),
          model.Accepted([]),
          Some(value),
        ))
      False -> Error(problem.Invalid("workspace identity must not change"))
    }
  })
}

fn next_cursor(view: View, epoch: String) -> Cursor {
  model.Cursor(epoch, view.commit.cursor.seq + 1, id.new("commit"))
}

fn run(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  query: Query,
  member_only: Bool,
  prepare: fn(Transaction) -> Result(Added(a), Problem),
) -> Result(#(Receipt, Option(a)), Problem) {
  use _ <- result.try(validate(query))
  attempt(
    root,
    workspace_id,
    actor,
    query,
    member_only,
    prepare,
    8,
    None,
    False,
  )
}

fn attempt(
  root: Storage,
  workspace_id: String,
  actor: Actor,
  query: Query,
  member_only: Bool,
  prepare: fn(Transaction) -> Result(Added(a), Problem),
  retries: Int,
  prior: Option(#(Cursor, Option(a))),
  uncertain: Bool,
) -> Result(#(Receipt, Option(a)), Problem) {
  use _ <- result.try(actor.revalidate())
  use view <- result.try(state.require_view(root, workspace_id))
  case view.commit.terminated {
    True -> {
      use receipt <- result.map(terminal_receipt(view, actor, query))
      #(receipt, None)
    }
    False ->
      attempt_live(
        root,
        workspace_id,
        view,
        actor,
        query,
        member_only,
        prepare,
        retries,
        prior,
        uncertain,
      )
  }
}

fn attempt_live(
  root: Storage,
  workspace_id: String,
  view: View,
  actor: Actor,
  query: Query,
  member_only: Bool,
  prepare: fn(Transaction) -> Result(Added(a), Problem),
  retries: Int,
  prior: Option(#(Cursor, Option(a))),
  uncertain: Bool,
) -> Result(#(Receipt, Option(a)), Problem) {
  let membership = state.authorize(view, actor, account.Member)
  use _ <- result.try(case member_only {
    True -> membership
    False -> Ok(Nil)
  })
  use _ <- result.try(state.verify_cursor(view, query.base))
  use found <- result.try(lookup(view, actor, query))
  case found {
    model.Found(receipt) -> {
      use _ <- result.try(membership)
      let value = case prior {
        Some(#(proposed, value)) if proposed == receipt.cursor -> value
        _ -> None
      }
      Ok(#(receipt, value))
    }
    model.Archived -> {
      use _ <- result.try(membership)
      Error(problem.Conflict("batch receipt archived"))
    }
    model.Unknown if retries == 0 && uncertain ->
      Error(problem.OutcomeUnknown("workspace publication outcome is unknown"))
    model.Unknown if retries == 0 ->
      Error(problem.Unavailable(
        "workspace publication busy; retry original batch",
      ))
    model.Unknown -> {
      use _ <- result.try(sequence_allowed(view, actor, query))
      let next = next_cursor(view, view.commit.cursor.epoch)
      let tx = transaction.new(view, root, actor, query.base, next, id.now_ms())
      use proposed <- result.try(prepare(tx))
      let receipt = make_receipt(next, query, proposed.decision)
      let tx = proposed.transaction
      use tx <- result.try(settle_revocations(tx, query))
      use receipts <- result.try(attach_receipt(tx, query, receipt))
      use pointer <- result.try(prepare_commit(
        tx,
        receipts,
        receipt_key(actor, query.key),
      ))
      use _ <- result.try(actor.revalidate())
      use step <- result.try(head.advance(
        view.publication,
        view.location.format,
        view.observed,
        pointer,
      ))
      case step {
        head.Published -> Ok(#(receipt, proposed.attribute))
        head.Raced | head.Uncertain -> {
          let unresolved = uncertain || step == head.Uncertain
          attempt(
            root,
            workspace_id,
            actor,
            query,
            member_only,
            prepare,
            retries - 1,
            Some(#(next, proposed.attribute)),
            unresolved,
          )
          |> result.map_error(fn(error) {
            case unresolved, error {
              True, problem.Unavailable(_) ->
                problem.OutcomeUnknown(
                  "workspace publication outcome is unknown",
                )
              _, _ -> error
            }
          })
        }
      }
    }
  }
}

fn make_receipt(
  next: Cursor,
  query: Query,
  decision: model.Decision,
) -> Receipt {
  model.Receipt(next, query.base, query.key, query.digest, decision)
}

fn sequence_allowed(
  view: View,
  actor: Actor,
  query: Query,
) -> Result(Nil, Problem) {
  case query.key {
    model.Idempotent(_) -> Ok(Nil)
    model.Replica(_, number) -> {
      use last <- result.try(state.receipt_integer(
        view,
        prefix(actor, query.key) <> "last",
      ))
      case number == last + 1 && query.consumed <= last {
        True -> Ok(Nil)
        False if number <= last ->
          Error(data.corrupt("missing unconsumed receipt"))
        False ->
          Error(problem.Conflict("batch number is not the next sequence"))
      }
    }
  }
}

fn attach_receipt(
  tx: Transaction,
  query: Query,
  receipt: Receipt,
) -> Result(String, Problem) {
  let storage = tx.view.storage
  use ref <- result.try(data.put(
    storage,
    "receipts",
    data.bytes(records.receipt(receipt)),
  ))
  let edit = tree.Edit(receipt_key(tx.actor, query.key), Some(ref))
  case query.key {
    model.Idempotent(_) -> tree.update(storage, tx.view.commit.receipts, [edit])
    model.Replica(_, number) -> {
      let base = prefix(tx.actor, query.key)
      use floor <- result.try(state.receipt_integer(tx.view, base <> "consumed"))
      let acked = int.max(floor, query.consumed)
      let edits = [
        edit,
        tree.Edit(base <> "last", Some(int.to_string(number))),
        tree.Edit(base <> "consumed", Some(int.to_string(acked))),
      ]
      use old <- result.try(receipt_trim(tx.view, base <> "receipt/", acked))
      tree.update(storage, tx.view.commit.receipts, list.append(edits, old))
    }
  }
}

// Trimming progresses in fixed pages even when one client jumps its water
// mark by months. Older keys remain archived while physical trimming catches up.
fn receipt_trim(
  view: View,
  prefix: String,
  acked: Int,
) -> Result(List(tree.Edit), Problem) {
  use rows <- result.map(tree.scan(
    view.storage,
    view.commit.receipts,
    prefix,
    None,
    128,
  ))
  let high = prefix <> content.sequence(acked)
  rows
  |> list.take_while(fn(row) { string.compare(row.0, high) != order.Gt })
  |> list.map(fn(row) { tree.Edit(row.0, None) })
}

fn proof_key(actor: Actor, key: BatchKey, target: model.Target) -> String {
  "share-proof/"
  <> data.hash(data.bytes(records.key(key)))
  <> "/"
  <> state.segment(actor.user_id)
  <> "/"
  <> state.segment(target.id)
  <> "/"
  <> int.to_string(target.generation)
}

fn settle_revocations(
  tx: Transaction,
  query: Query,
) -> Result(Transaction, Problem) {
  Ok(
    list.fold(tx.revocations, tx, fn(tx, target) {
      transaction.set(
        tx,
        proof_key(tx.actor, query.key, target),
        Some(query.digest),
      )
    }),
  )
}

fn dependency(
  tx: Transaction,
  command: model.Command,
  value: model.Dependency,
) -> Result(Transaction, Problem) {
  case value {
    model.Earlier(op_id) -> {
      use prior <- result.try(transaction.get(
        tx,
        transaction.op_key(tx.actor, op_id),
      ))
      case prior {
        Some(_) -> Ok(tx)
        None ->
          Error(problem.Conflict("operation dependency was not committed"))
      }
    }
    model.Revoked(key, digest, target) -> {
      let affected = case command {
        model.Write(target, ..) | model.WriteRenaming(target, ..) ->
          Some(target)
        model.PublishAsset(target:, ..) -> target
        _ -> None
      }
      use proof <- result.try(state.raw(
        tx.view,
        proof_key(tx.actor, key, target),
      ))
      case affected == Some(target) && proof == Some(digest) {
        True -> Ok(transaction.keep_private(tx, target))
        False ->
          Error(problem.Conflict("share revocation dependency is not verified"))
      }
    }
  }
}

pub fn receipt_at(
  current: View,
  at: View,
  actor: Actor,
) -> Result(Option(Receipt), Problem) {
  case at.commit.receipt_link {
    Some(key) -> {
      case state.receipt_owner(key) == Some(state.segment(actor.user_id)) {
        False -> Ok(None)
        True -> {
          use ref <- result.try(state.receipt_row(current, key))
          case ref {
            None -> Ok(None)
            Some(ref) -> {
              use bytes <- result.try(data.get(current.storage, "receipts", ref))
              use receipt <- result.try(data.decode(
                bytes,
                records.receipt_decoder(),
              ))
              case receipt.cursor == at.commit.cursor {
                True -> Ok(Some(receipt))
                False ->
                  Error(data.corrupt("receipt links to a different commit"))
              }
            }
          }
        }
      }
    }
    None -> Ok(None)
  }
}

fn prepare_commit(
  tx: Transaction,
  receipts: String,
  receipt_link: String,
) -> Result(head.Pointer, Problem) {
  let previous = tx.view.commit
  let changed_members = previous.workspace.members != tx.workspace.members
  let members_rev = case changed_members {
    True -> tx.next.seq
    False -> previous.members_rev
  }
  let revision = case
    previous.workspace != tx.workspace || previous.terminated != tx.terminated
  {
    True -> tx.next.seq
    False -> previous.revision
  }
  use tx <- result.try(case changed_members {
    True -> {
      let old = previous.workspace
      let widened =
        list.any(tx.workspace.members, fn(member) {
          case account.membership(old, member.user_id) {
            Ok(before) ->
              account.role_rank(member.role) > account.role_rank(before.role)
            Error(_) -> True
          }
        })
      let expansion = case widened {
        True -> Ok(members_rev)
        False -> state.members_expanded_rev(tx.view)
      }
      use expansion <- result.map(expansion)
      transaction.set(
        tx,
        state.members_expanded_key,
        Some(int.to_string(expansion)),
      )
      |> transaction.changed(model.MembersChanged(members_rev))
    }
    False -> Ok(tx)
  })
  use tx <- result.try(transaction.flush(tx))
  let records = tx.records_root
  let changes = tx.changes_root
  let previous_ref = tx.view.observed.pointer.reference
  let index = "sequence/" <> content.sequence(previous.cursor.seq)
  use history <- result.try(
    tree.update(tx.view.storage, previous.history, [
      tree.Edit(index, Some(previous_ref)),
    ]),
  )
  let commit =
    Commit(
      cursor: tx.next,
      parent: previous.cursor.commit_id,
      parent_ref: previous_ref,
      records:,
      changes:,
      history:,
      receipts:,
      receipt_link: Some(receipt_link),
      workspace: tx.workspace,
      revision:,
      members_rev:,
      terminated: tx.terminated,
      restore_id: previous.restore_id,
    )
  save_commit(tx.view.storage, commit)
}

pub fn migration_digest(view: View) -> Option(String) {
  view.location.migration
}

pub opaque type Prepared {
  Prepared(
    transaction: Transaction,
    progress: Storage,
    checkpoint: Checkpoint,
    pending: Int,
  )
}

pub opaque type Candidate {
  Candidate(view: View)
}

pub fn prepare_migration(
  root: Storage,
  origin: Origin,
  source_digest: String,
) -> Result(Prepared, Problem) {
  use _ <- result.try(case data.is_hash(source_digest) {
    True -> Ok(Nil)
    False -> Error(problem.Invalid("invalid source migration digest"))
  })
  let workspace = origin.workspace
  use space <- result.try(state.scoped(root, workspace.id))
  use registration <- result.try(workspace_record.read(
    control.new(root),
    workspace.id,
  ))
  use _ <- result.try(case registration {
    Some(workspace_record.Migrating(selected)) if selected == origin -> Ok(Nil)
    _ -> Error(problem.Conflict("migration candidate is no longer selected"))
  })
  use _ <- result.try(head.compatible(space, origin.format))
  let location =
    workspace_record.Location(
      origin.namespace,
      origin.format,
      Some(source_digest),
    )
  let publication = head.content(space, location)
  let progress = port.scoped(publication, "migration")
  use checkpoint <- result.try(migration_checkpoint.open(
    progress,
    location.format,
    origin.epoch,
    source_digest,
  ))
  let cursor = model.Cursor(origin.epoch, 1, origin.genesis_id)
  let commit = genesis(workspace, cursor)
  let commit = Commit(..commit, records: checkpoint.records)
  let storage = head.payload(publication, cursor.epoch)
  let pointer = head.Pointer(cursor, "", "")
  let view =
    state.View(
      space,
      publication,
      storage,
      location,
      head.Observed(pointer, port.version("")),
      commit,
    )
  let actor = model.Actor(workspace.created_by, [], fn() { Ok(Nil) })
  let tx = transaction.new(view, root, actor, cursor, cursor, origin.started_at)
  Ok(Prepared(tx, progress, checkpoint, 0))
}

pub fn migration_offset(prepared: Prepared) -> Int {
  prepared.checkpoint.offset
}

pub fn import_items(
  prepared: Prepared,
  items: List(model.MigrationItem),
) -> Result(Prepared, Problem) {
  use tx <- result.map(transaction.import_items(prepared.transaction, items))
  // Genesis is bootstrapped through a snapshot. Keep only immutable records.
  Prepared(
    ..prepared,
    transaction: transaction.Transaction(..tx, changes: dict.new()),
    pending: prepared.pending + list.length(items),
  )
}

pub fn checkpoint_migration(prepared: Prepared) -> Result(Prepared, Problem) {
  case prepared.pending {
    0 -> Ok(prepared)
    count -> {
      use tx <- result.try(transaction.flush(prepared.transaction))
      use checkpoint <- result.map(migration_checkpoint.advance(
        prepared.progress,
        tx.view.location.format,
        prepared.checkpoint,
        prepared.checkpoint.offset + count,
        tx.records_root,
      ))
      Prepared(..prepared, transaction: tx, checkpoint:, pending: 0)
    }
  }
}

pub fn finish_migration(prepared: Prepared) -> Result(Candidate, Problem) {
  use prepared <- result.try(checkpoint_migration(prepared))
  let tx = prepared.transaction
  let view = tx.view
  let commit = Commit(..view.commit, records: tx.records_root)
  use pointer <- result.try(save_commit(view.storage, commit))
  use _ <- result.try(head.prepare_storage(
    view.publication,
    view.location.format,
  ))
  use _ <- result.try(head.publish_initial(
    view.publication,
    view.location.format,
    pointer,
  ))
  use view <- result.try(state.open(view.space, view.location))
  use view <- result.try(state.checked_view(view, commit.cursor))
  case view.commit == commit {
    True -> Ok(Candidate(view))
    False ->
      Error(data.corrupt("initial migration root differs from candidate"))
  }
}

pub fn prepared_view(candidate: Candidate) -> View {
  candidate.view
}

pub fn activate_migration(
  root: Storage,
  origin: Origin,
  location: Location,
) -> Result(View, Problem) {
  let workspace = origin.workspace
  use _ <- result.try(case location.migration {
    Some(digest)
      if location.namespace == origin.namespace
      && location.format == origin.format
    ->
      case data.is_hash(digest) {
        True -> Ok(Nil)
        False -> Error(data.corrupt("invalid migration digest"))
      }
    _ -> Error(problem.Conflict("migration location differs from candidate"))
  })
  use view <- result.try(state.open_registered(root, workspace.id, location))
  use genesis <- result.try(state.checked_view(
    view,
    model.Cursor(origin.epoch, 1, origin.genesis_id),
  ))
  use _ <- result.try(case genesis.commit.workspace == workspace {
    True -> Ok(Nil)
    False ->
      Error(data.corrupt("migration genesis differs from frozen workspace"))
  })
  use location <- result.try(workspace_record.activate(
    control.new(root),
    workspace.id,
    Some(workspace),
    location,
  ))
  state.open_registered(root, workspace.id, location)
}

pub fn shares(
  view: View,
  after: Option(String),
  limit: Int,
) -> Result(model.Page(model.Share), Problem) {
  state.page(view.storage, view.commit.records, "share/", after, limit, fn(row) {
    state.value(row.1, records.share_decoder())
  })
}

pub fn rotate(
  root: Storage,
  workspace_id: String,
  expected: Cursor,
) -> Result(View, Problem) {
  use view <- result.try(state.require_view(root, workspace_id))
  case view.commit.cursor == expected {
    True -> rotate_view(view, None)
    False -> Error(problem.Conflict("workspace changed before epoch rotation"))
  }
}

pub fn restore_epoch(
  root: Storage,
  workspace_id: String,
  restore_id: String,
) -> Result(View, Problem) {
  use view <- result.try(state.require_view(root, workspace_id))
  case view.commit.restore_id == Some(restore_id) {
    True -> {
      use _ <- result.map(reachability.verify(view))
      view
    }
    False -> rotate_view(view, Some(restore_id))
  }
}

fn rotate_view(view: View, restored: Option(String)) -> Result(View, Problem) {
  let previous = view.commit
  let next = next_cursor(view, id.new("epoch"))
  let previous_ref = view.observed.pointer.reference
  let destination = head.payload(view.publication, next.epoch)
  use _ <- result.try(reachability.copy(view, destination))
  let index = "sequence/" <> content.sequence(previous.cursor.seq)
  use history <- result.try(
    tree.update(destination, previous.history, [
      tree.Edit(index, Some(previous_ref)),
    ]),
  )
  let commit =
    Commit(
      ..previous,
      cursor: next,
      parent: previous.cursor.commit_id,
      parent_ref: previous_ref,
      history:,
      changes: tree.empty,
      receipt_link: None,
      restore_id: option.or(restored, previous.restore_id),
    )
  use pointer <- result.try(save_commit(destination, commit))
  use step <- result.try(head.advance(
    view.publication,
    view.location.format,
    view.observed,
    pointer,
  ))
  use settled <- result.try(state.open(view.space, view.location))
  case step, engine_contains(settled, next) {
    head.Published, _ | _, True -> Ok(settled)
    head.Uncertain, _ ->
      Error(problem.OutcomeUnknown("epoch publication outcome is unknown"))
    _, _ -> Error(problem.Conflict("workspace changed during epoch rotation"))
  }
}

fn engine_contains(view: View, point: Cursor) -> Bool {
  state.verify_cursor(view, point) == Ok(Nil)
}

pub fn collect(
  root: Storage,
  workspace_id: String,
  epoch: String,
) -> Result(Int, Problem) {
  use view <- result.try(state.require_view(root, workspace_id))
  reachability.collect(view, epoch)
}
