//// The published commit graph is rooted in one fixed epoch payload.
//// Verify its immutable dependencies for rotation or archive capture.

import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/doc/path
import kozo/media/stage
import kozo/storage/port.{type Storage}
import kozo/storage/verified_read
import kozo/store/model as account
import kozo/store/workspace_record.{Head}
import kozo/sync/content
import kozo/sync/data
import kozo/sync/head
import kozo/sync/model
import kozo/sync/records
import kozo/sync/state.{type View}
import kozo/sync/tree

type CommitRoots {
  CommitRoots(records: String, history: String, changes: String)
}

type Published {
  Published(
    cursor: model.Cursor,
    reference: String,
    receipt_link: Option(String),
  )
}

type Destination {
  VerifyOnly
  CopyPayload(Storage)
  EmitArchive(
    workspace: String,
    payload: String,
    emit: fn(String, Int, String) -> Result(Nil, String),
  )
}

type Scan {
  Scan(
    source: Storage,
    originals: Storage,
    destination: Destination,
    commits: Dict(Int, Published),
    copied: Set(String),
    media: Dict(String, #(String, Int)),
    bodies: Dict(String, String),
    body_sizes: Dict(String, Int),
    latest_history: Set(Int),
  )
}

type Rows {
  Records
  Changes
  Receipts
  History(track_count: Bool)
}

pub fn verify(view: View) -> Result(Nil, Problem) {
  walk(view, VerifyOnly) |> result.replace(Nil)
}

pub fn copy(view: View, destination: Storage) -> Result(Nil, Problem) {
  walk(view, CopyPayload(destination)) |> result.replace(Nil)
}

/// Capture the fixed published head and all of its dependencies in archive
/// data. The callback writes immutable files at instance-relative paths.
pub fn snapshot(
  view: View,
  target: Storage,
  emit: fn(String, Int, String) -> Result(Nil, String),
) -> Result(Nil, String) {
  case view.location.format {
    Head -> {
      let workspace = account.workspace_files(view.commit.workspace.id)
      let publication =
        head.content(port.scoped(target, workspace), view.location)
      let pointer = view.observed.pointer
      let payload =
        workspace
        |> path.join(head.content_path(view.location))
        |> path.join(head.payload_path(pointer.cursor.epoch))
      {
        use _ <- result.try(head.prepare_storage(publication, Head))
        use _ <- result.try(walk(view, EmitArchive(workspace, payload, emit)))
        head.publish_initial(publication, Head, pointer)
      }
      |> result.map_error(fn(error) {
        case error {
          problem.Unavailable(message) -> message
          _ -> string.inspect(error)
        }
      })
    }
    _ -> Error("online snapshot requires head publication")
  }
}

/// Verify a fixed candidate's records and bytes while the caller compares
/// the same rows against its approved inventory. It has no published head.
pub fn verify_records(
  view: View,
  initial: a,
  compare: fn(a, #(String, String)) -> Result(a, Problem),
) -> Result(a, Problem) {
  use #(scan, compared) <- result.try(
    tree.visit(
      view.storage,
      view.commit.records,
      #(new_scan(view, VerifyOnly), initial),
      fn(state, _) { Ok(#(state, True)) },
      fn(state, row) {
        use compared <- result.try(compare(state.1, row))
        use scan <- result.map(visit_row(state.0, Records, row.0, row.1))
        #(scan, compared)
      },
    ),
  )
  use _ <- result.map(verify_bodies(scan))
  compared
}

fn new_scan(view: View, destination: Destination) -> Scan {
  Scan(
    view.storage,
    view.space,
    destination,
    dict.new(),
    set.new(),
    dict.new(),
    dict.new(),
    dict.new(),
    set.new(),
  )
}

fn walk(view: View, destination: Destination) -> Result(Scan, Problem) {
  let scan = new_scan(view, destination)
  let pointer = view.observed.pointer
  use #(scan, roots) <- result.try(
    walk_commits(
      scan,
      pointer.reference,
      pointer.cursor.seq,
      pointer.cursor.commit_id,
      view.commit.workspace.id,
      [],
    ),
  )
  use _ <- result.try(match(
    dict.get(scan.commits, pointer.cursor.seq)
      == Ok(Published(
      pointer.cursor,
      pointer.reference,
      view.commit.receipt_link,
    )),
    "published head cursor does not match its payload",
  ))
  use scan <- result.try(walk_tree(scan, view.commit.history, History(True)))
  use _ <- result.try(match(
    set.size(scan.latest_history) == pointer.cursor.seq - 1,
    "published history has missing sequences",
  ))
  use scan <- result.try(
    list.try_fold(roots, scan, fn(scan, roots) {
      use scan <- result.try(walk_tree(scan, roots.records, Records))
      use scan <- result.try(walk_tree(scan, roots.history, History(False)))
      walk_tree(scan, roots.changes, Changes)
    }),
  )
  // A historical link identifies a retained receipt. The current
  // receipt tree also records which receipts the client consumed.
  use scan <- result.try(walk_tree(scan, view.commit.receipts, Receipts))
  verify_bodies(scan)
}

fn verify_bodies(scan: Scan) -> Result(Scan, Problem) {
  use scan <- result.try(list.try_fold(
    dict.to_list(scan.bodies),
    scan,
    verify_body,
  ))
  use _ <- result.map(
    list.try_each(dict.to_list(scan.body_sizes), fn(found) {
      match(dict.has_key(scan.bodies, found.0), "document has no body manifest")
    }),
  )
  scan
}

fn walk_commits(
  scan: Scan,
  reference: String,
  seq: Int,
  commit_id: String,
  workspace: String,
  roots: List(CommitRoots),
) -> Result(#(Scan, List(CommitRoots)), Problem) {
  use _ <- result.try(match(
    seq >= 1 && commit_id != "",
    "invalid ancestry cursor",
  ))
  use bytes <- result.try(data.get(scan.source, "commits", reference))
  use commit <- result.try(data.decode(bytes, records.commit_decoder()))
  use _ <- result.try(match(
    commit.cursor.seq == seq
      && commit.cursor.commit_id == commit_id
      && commit.workspace.id == workspace,
    "commit is out of its published workspace history",
  ))
  use scan <- result.try(copy_blob(scan, "commits", reference, bytes))
  let scan =
    Scan(
      ..scan,
      commits: dict.insert(
        scan.commits,
        seq,
        Published(commit.cursor, reference, commit.receipt_link),
      ),
    )
  let roots = [
    CommitRoots(commit.records, commit.history, commit.changes),
    ..roots
  ]
  case seq {
    1 -> {
      use _ <- result.map(match(
        commit.parent == "" && commit.parent_ref == "",
        "genesis has a parent",
      ))
      #(scan, roots)
    }
    _ ->
      walk_commits(
        scan,
        commit.parent_ref,
        seq - 1,
        commit.parent,
        workspace,
        roots,
      )
  }
}

fn walk_tree(scan: Scan, root: String, rows: Rows) -> Result(Scan, Problem) {
  tree.fold_pages(
    scan.source,
    root,
    scan,
    fn(scan, reference) { copied(scan, "pages", reference) },
    fn(scan, reference, bytes, items) {
      use scan <- result.try(copy_blob(scan, "pages", reference, bytes))
      list.try_fold(items, scan, fn(scan, row) {
        visit_row(scan, rows, row.0, row.1)
      })
    },
  )
}

fn visit_row(
  scan: Scan,
  rows: Rows,
  key: String,
  value: String,
) -> Result(Scan, Problem) {
  case rows, key {
    Records, "asset/" <> _ | Records, "asset-retained/" <> _ -> {
      use asset <- result.try(state.value(value, records.asset_decoder()))
      check_asset(scan, asset)
    }
    Records, "object/" <> _ -> {
      use object <- result.try(state.value(value, records.object_decoder()))
      expect_body(scan, object)
    }
    Records, "body/" <> hash -> {
      use _ <- result.try(match(data.is_hash(hash), "invalid document body key"))
      use bodies <- result.map(insert_equal(
        scan.bodies,
        hash,
        value,
        "body digest has inconsistent manifests",
      ))
      Scan(..scan, bodies:)
    }
    Records, _ -> Ok(scan)
    Receipts, _ ->
      case state.receipt_owner(key) {
        Some(_) -> check_receipt(scan, key, value)
        None -> Ok(scan)
      }
    Changes, "change/" <> _ -> {
      use change <- result.try(state.value(value, records.change_decoder()))
      case change {
        model.AssetChanged(asset) | model.AssetRetained(asset) ->
          check_asset(scan, asset)
        model.ObjectChanged(object) -> expect_body(scan, object)
        _ -> Ok(scan)
      }
    }
    History(track), "sequence/" <> sequence -> {
      use seq <- result.try(parse_sequence(sequence))
      use reference <- result.try(
        dict.get(scan.commits, seq)
        |> result.replace_error(data.corrupt(
          "history references a commit outside its ancestry",
        )),
      )
      use _ <- result.try(match(
        reference.reference == value,
        "history indexes the wrong commit",
      ))
      case track {
        False -> Ok(scan)
        True -> {
          use _ <- result.map(match(
            seq < dict.size(scan.commits)
              && !set.contains(scan.latest_history, seq),
            "invalid or duplicate history sequence",
          ))
          Scan(..scan, latest_history: set.insert(scan.latest_history, seq))
        }
      }
    }
    _, _ -> Error(data.corrupt("unexpected sequence tree record"))
  }
}

fn check_receipt(
  scan: Scan,
  key: String,
  reference: String,
) -> Result(Scan, Problem) {
  use bytes <- result.try(data.get(scan.source, "receipts", reference))
  use receipt <- result.try(data.decode(bytes, records.receipt_decoder()))
  use commit <- result.try(
    dict.get(scan.commits, receipt.cursor.seq)
    |> result.replace_error(data.corrupt("receipt is outside published history")),
  )
  use _ <- result.try(match(
    receipt.cursor == commit.cursor && commit.receipt_link == Some(key),
    "receipt has the wrong commit or key",
  ))
  copy_blob(scan, "receipts", reference, bytes)
}

fn expect_body(scan: Scan, object: model.Object) -> Result(Scan, Problem) {
  case object.kind {
    model.Folder -> Ok(scan)
    model.Document -> {
      use sizes <- result.map(insert_equal(
        scan.body_sizes,
        object.body_hash,
        object.size,
        "body digest has inconsistent byte lengths",
      ))
      Scan(..scan, body_sizes: sizes)
    }
  }
}

fn check_asset(scan: Scan, asset: model.Asset) -> Result(Scan, Problem) {
  let at = asset.payload_path
  use _ <- result.try(match(
    data.is_hash(asset.sha256)
      && at == stage.payload_path(asset.sha256, asset.ext),
    "asset refers outside the shared media store",
  ))
  let expected = #(asset.sha256, asset.size)
  case dict.get(scan.media, at) {
    Ok(found) ->
      match(found == expected, "asset has inconsistent metadata")
      |> result.replace(scan)
    Error(_) -> {
      use hash <- result.try(
        data.io(verified_read.digest(scan.originals, at, asset.size)),
      )
      use _ <- result.try(match(
        hash == asset.sha256,
        "shared asset digest mismatch",
      ))
      use _ <- result.map(case scan.destination {
        EmitArchive(workspace, _, emit) ->
          emit(path.join(workspace, at), asset.size, asset.sha256)
          |> result.map_error(problem.Unavailable)
        _ -> Ok(Nil)
      })
      Scan(..scan, media: dict.insert(scan.media, at, expected))
    }
  }
}

type Body {
  Body(scan: Scan, hasher: crypto.Hasher, parts: Int, length: Int, last: Int)
}

fn verify_body(scan: Scan, body: #(String, String)) -> Result(Scan, Problem) {
  let #(expected, index) = body
  use inline <- result.try(content.inline(index, expected))
  case inline {
    Some(bytes) ->
      verify_body_length(scan, expected, bit_array.byte_size(bytes))
    None -> verify_chunked_body(scan, expected, index)
  }
}

fn verify_chunked_body(
  scan: Scan,
  expected: String,
  root: String,
) -> Result(Scan, Problem) {
  use read <- result.try(
    tree.fold_pages(
      scan.source,
      root,
      Body(scan, crypto.new_hasher(crypto.Sha256), 0, 0, 0),
      fn(_, _) { False },
      fn(body, reference, bytes, items) {
        // Distinct body manifests can share pages. Reuse the physical
        // page copy but include all bytes in each body's ordered digest.
        use scan <- result.try(copy_blob(body.scan, "pages", reference, bytes))
        list.try_fold(items, Body(..body, scan:), verify_chunk)
      },
    ),
  )
  let hash =
    crypto.digest(read.hasher) |> bit_array.base16_encode |> string.lowercase
  use _ <- result.try(match(hash == expected, "document body digest mismatch"))
  verify_body_length(read.scan, expected, read.length)
}

fn verify_body_length(
  scan: Scan,
  expected: String,
  length: Int,
) -> Result(Scan, Problem) {
  case dict.get(scan.body_sizes, expected) {
    Ok(size) -> match(size == length, "document body length mismatch")
    Error(_) -> Ok(Nil)
  }
  |> result.replace(scan)
}

fn verify_chunk(body: Body, row: #(String, String)) -> Result(Body, Problem) {
  let #(key, reference) = row
  use _ <- result.try(match(
    key == "chunk/" <> content.sequence(body.parts)
      && { body.parts == 0 || body.last == content.chunk_bytes },
    "body chunks are not contiguous",
  ))
  let scan = body.scan
  use bytes <- result.try(data.get(scan.source, "body", reference))
  let size = bit_array.byte_size(bytes)
  use _ <- result.try(match(
    size > 0 && size <= content.chunk_bytes,
    "invalid body chunk size",
  ))
  use scan <- result.map(copy_blob(scan, "body", reference, bytes))
  Body(
    scan,
    crypto.hash_chunk(body.hasher, bytes),
    body.parts + 1,
    body.length + size,
    size,
  )
}

fn parse_sequence(key: String) -> Result(Int, Problem) {
  use n <- result.try(
    int.parse(key) |> result.replace_error(data.corrupt("invalid sequence key")),
  )
  use _ <- result.map(match(
    n > 0 && key == content.sequence(n),
    "invalid sequence key",
  ))
  n
}

fn copied(scan: Scan, domain: String, reference: String) -> Bool {
  set.contains(scan.copied, domain <> "/" <> reference)
}

fn mark(scan: Scan, domain: String, reference: String) -> Scan {
  Scan(..scan, copied: set.insert(scan.copied, domain <> "/" <> reference))
}

fn copy_blob(
  scan: Scan,
  domain: String,
  reference: String,
  bytes: BitArray,
) -> Result(Scan, Problem) {
  case scan.destination, copied(scan, domain, reference) {
    CopyPayload(destination), False -> {
      use written <- result.try(data.put(destination, domain, bytes))
      use _ <- result.try(match(
        written == reference,
        "copied payload has the wrong reference",
      ))
      use stored <- result.try(data.get(destination, domain, reference))
      use _ <- result.map(match(
        stored == bytes,
        "copied payload differs from its source",
      ))
      mark(scan, domain, reference)
    }
    EmitArchive(_, payload, emit), False -> {
      use _ <- result.map(
        emit(
          path.join(payload, data.key(domain, reference)),
          bit_array.byte_size(bytes),
          reference,
        )
        |> result.map_error(problem.Unavailable),
      )
      mark(scan, domain, reference)
    }
    _, _ -> Ok(mark(scan, domain, reference))
  }
}

fn insert_equal(
  values: Dict(String, a),
  key: String,
  value: a,
  why: String,
) -> Result(Dict(String, a), Problem) {
  case dict.get(values, key) {
    Ok(existing) -> match(existing == value, why) |> result.replace(values)
    Error(_) -> Ok(dict.insert(values, key, value))
  }
}

fn match(condition: Bool, why: String) -> Result(Nil, Problem) {
  case condition {
    True -> Ok(Nil)
    False -> Error(data.corrupt(why))
  }
}

/// Offline only. Receipt/history verification also proves that the active
/// copy can outlive removal of the older payload. Epoch names never repeat.
pub fn collect(view: View, retired_epoch: String) -> Result(Int, Problem) {
  use _ <- result.try(case view.commit.cursor.epoch == retired_epoch {
    True -> Error(problem.Conflict("cannot collect the active epoch"))
    False -> Ok(Nil)
  })
  use scan <- result.try(walk(view, VerifyOnly))
  use _ <- result.try(
    case
      list.any(dict.values(scan.commits), fn(commit) {
        commit.cursor.epoch == retired_epoch
      })
    {
      True -> Ok(Nil)
      False ->
        Error(problem.Conflict(
          "retired epoch is absent from published ancestry",
        ))
    },
  )
  use current <- result.try(head.observe(view.publication, view.location.format))
  use _ <- result.try(case current.pointer == view.observed.pointer {
    True -> Ok(Nil)
    False -> Error(problem.Conflict("workspace moved before collection"))
  })
  let old = head.payload(view.publication, retired_epoch)
  use removed <- result.try(remove_tree(old, ""))
  use _ <- result.map(remove(view.publication, head.payload_path(retired_epoch)))
  removed
}

fn remove_tree(storage: Storage, folder: String) -> Result(Int, Problem) {
  use entries <- result.try(case storage.list(folder) {
    Error(port.NotFound) -> Ok([])
    other -> data.io(other)
  })
  list.try_fold(entries, 0, fn(count, entry) {
    let at = path.child(folder, entry.path)
    case entry.is_dir {
      True -> {
        use count_below <- result.try(remove_tree(storage, at))
        use _ <- result.map(remove(storage, at))
        count + count_below
      }
      False -> {
        use removed <- result.map(remove(storage, at))
        count + removed
      }
    }
  })
}

fn remove(storage: Storage, at: String) -> Result(Int, Problem) {
  case storage.delete(at) {
    Ok(_) -> Ok(1)
    Error(port.NotFound) -> Ok(0)
    Error(reason) -> Error(problem.storage_problem(reason))
  }
}
