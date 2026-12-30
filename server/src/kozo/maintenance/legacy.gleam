//// An explicit, read-only inventory of a legacy workspace.

import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import kozo/auth/problem
import kozo/doc/path
import kozo/doc/service
import kozo/index/reconcile
import kozo/maintenance/tree
import kozo/media/asset
import kozo/media/sniff
import kozo/share/store as share_store
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/workspace/access

pub type Document {
  Document(path: String, sha256: String, size: Int, mtime_ms: Int)
}

pub type Trashed {
  Trashed(file: Document, original_path: Option(String), deleted_at_ms: Int)
}

pub type Media {
  Media(
    path: String,
    sha256: String,
    ext: String,
    mime: String,
    size: Int,
    width: Option(Int),
    height: Option(Int),
  )
}

pub type Link {
  Link(share: model.Share, target_rev: Result(String, String))
}

pub type Plan {
  Plan(
    workspace: model.Workspace,
    folders: List(service.Folder),
    documents: List(Document),
    trash: List(Trashed),
    media: List(Media),
    shares: List(Link),
    missing_media: List(String),
    digest: String,
  )
}

pub fn source(root: Storage, workspace_id: String) -> Storage {
  port.scoped(root, model.workspace_files(workspace_id))
}

pub fn read(root: Storage, workspace_id: String) -> Result(Plan, String) {
  use _ <- result.try(
    access.valid_id(workspace_id) |> result.map_error(string.inspect),
  )
  use workspace <- result.try(
    access.read_plain(control.new(root), workspace_id)
    |> result.map_error(string.inspect),
  )
  read_known(root, workspace)
}

/// After activation the original metadata is preserved in the genesis
/// commit. The source Markdown, trash and legacy share records remain.
pub fn read_known(
  root: Storage,
  workspace: model.Workspace,
) -> Result(Plan, String) {
  let c = control.new(root)
  let workspace_id = workspace.id
  let storage = source(root, workspace_id)
  let ws =
    service.workspace(workspace_id, storage, fn(_) { Nil }, fn(_) { Nil })
  use #(folders, entries) <- result.try(
    reconcile.legacy_entries(ws) |> result.map_error(string.inspect),
  )
  use listed <- result.try(
    asset.all(storage) |> result.map_error(string.inspect),
  )
  use media <- result.try(list.try_map(listed, media_entry(storage, _)))
  let available = list.map(media, fn(m) { #(m.sha256, m.ext) }) |> set.from_list
  use docs <- result.try(
    list.try_map(entries, fn(entry) {
      use doc <- result.map(
        service.get(ws, entry.path) |> result.map_error(string.inspect),
      )
      #(
        Document(doc.path, doc.rev, doc.size, doc.mtime_ms),
        list.filter_map(doc.assets, fn(ref) {
          case set.contains(available, ref) {
            True -> Error(Nil)
            False -> Ok(doc.path <> ": " <> asset.path_of(ref.0, ref.1))
          }
        }),
      )
    }),
  )
  let documents = list.map(docs, fn(pair) { pair.0 })
  let missing_media =
    list.flat_map(docs, fn(pair) { pair.1 }) |> list.sort(string.compare)
  use trashed <- result.try(
    service.trash_list(ws) |> result.map_error(string.inspect),
  )
  use trash <- result.try(list.try_map(trashed, trash_entry(storage, _)))
  use shares <- result.try(share_links(c, workspace_id, documents))
  let plan =
    Plan(workspace, folders, documents, trash, media, shares, missing_media, "")
  let digest =
    json.array(
      [
        summary(plan),
        model.workspace_to_json(workspace),
        json.array(shares, fn(link) { model.share_to_json(link.share) }),
      ],
      fn(value) { value },
    )
    |> json.to_string
    |> id.sha256_hex
  Ok(Plan(..plan, digest:))
}

fn trash_entry(
  storage: Storage,
  entry: service.Trashed,
) -> Result(Trashed, String) {
  let file = ".trash/" <> entry.name <> ".md"
  let origin_file = ".trash/" <> entry.name <> ".path"
  use hash <- result.try(tree.digest(storage, file, entry.size))
  use origin <- result.try(case storage.read_all(origin_file) {
    Error(port.NotFound) -> Ok(None)
    Error(reason) -> Error(tree.error(origin_file, reason))
    Ok(bytes) ->
      Ok(case bit_array.to_string(bytes) {
        Ok(found) ->
          case path.is_doc(found) && path.check(found) == Ok(found) {
            True -> Some(found)
            False -> None
          }
        Error(_) -> None
      })
  })
  Ok(Trashed(
    Document(file, hash, entry.size, entry.deleted_at_ms),
    origin,
    entry.deleted_at_ms,
  ))
}

fn media_entry(storage: Storage, entry: asset.Stored) -> Result(Media, String) {
  let at = asset.path_of(entry.hash, entry.ext)
  use hash <- result.try(tree.digest(storage, at, entry.size))
  use header <- result.try(
    storage.read_range(at, 0, int.min(asset.head_bytes, entry.size))
    |> result.map_error(tree.error(at, _)),
  )
  case sniff.sniff(header) {
    Ok(kind) if hash == entry.hash ->
      case sniff.of_ext(entry.ext) == Ok(kind) {
        True -> {
          let dimensions = sniff.dimensions(kind, header)
          Ok(Media(
            at,
            hash,
            entry.ext,
            sniff.mime(kind),
            entry.size,
            option.map(dimensions, fn(size) { size.0 }),
            option.map(dimensions, fn(size) { size.1 }),
          ))
        }
        False -> Error("asset type does not match its name: " <> at)
      }
    _ -> Error("invalid asset or SHA-256 mismatch: " <> at)
  }
}

fn share_links(
  c: control.Control,
  ws: String,
  documents: List(Document),
) -> Result(List(Link), String) {
  use declared <- result.try(
    share_store.legacy_list(c, ws) |> result.map_error(string.inspect),
  )
  let revisions =
    list.map(documents, fn(doc) { #(doc.path, doc.sha256) }) |> dict.from_list
  // Also find locators missing from the index. Legacy serving could still
  // find them by token, so the comparison must report those paused links.
  let dir = ".kozo/shares"
  use tokens <- result.try(
    control.names(c, dir) |> result.map_error(tree.error(dir, _)),
  )
  use candidates <- result.try(
    list.try_map(tokens, fn(token) {
      let at = model.share_path(token)
      use share <- result.map(
        control.read(c, at, model.share_decoder())
        |> result.map_error(tree.error(at, _)),
      )
      case share {
        Some(record) if record.workspace_id == ws -> Some(#(token, record))
        _ -> None
      }
    }),
  )
  let locators =
    list.filter_map(candidates, option.to_result(_, Nil)) |> dict.from_list
  let declared_tokens = list.map(declared, fn(s) { s.token }) |> set.from_list
  let counts =
    list.fold(declared, dict.new(), fn(counts, share) {
      dict.upsert(counts, share.token, fn(n) { option.unwrap(n, 0) + 1 })
    })
  use listed <- result.try(
    list.try_map(declared, fn(share) {
      let located = share_store.locator(c, share.token)
      case located {
        Ok(found) if found.workspace_id == ws && share.workspace_id == ws -> {
          let checked = case dict.get(counts, share.token) == Ok(1) {
            True ->
              dict.get(revisions, share.path)
              |> result.replace_error("target_missing")
            False -> Error("duplicate_share")
          }
          Ok(Link(share, checked))
        }
        Ok(_) | Error(problem.Missing(_)) ->
          Ok(Link(share, Error("locator_mismatch")))
        Error(reason) -> Error(string.inspect(reason))
      }
    }),
  )
  let unlisted =
    dict.to_list(locators)
    |> list.filter_map(fn(pair) {
      let #(token, share) = pair
      case set.contains(declared_tokens, token) {
        True -> Error(Nil)
        False -> Ok(Link(share, Error("locator_unlisted")))
      }
    })
  list.append(listed, unlisted)
  |> list.sort(fn(a, b) { string.compare(a.share.token, b.share.token) })
  |> Ok
}

pub fn to_json(plan: Plan) -> json.Json {
  json.object([
    #("plan_digest", json.string(plan.digest)),
    #("comparison", summary(plan)),
  ])
}

fn summary(plan: Plan) -> json.Json {
  json.object([
    #("workspace_id", json.string(plan.workspace.id)),
    #("name", json.string(plan.workspace.name)),
    #(
      "members",
      json.array(plan.workspace.members, fn(member) {
        json.object([
          #("user_id", json.string(member.user_id)),
          #("role", json.string(model.role_name(member.role))),
        ])
      }),
    ),
    #("invites", json.int(list.length(plan.workspace.invites))),
    #("folders", json.array(plan.folders, fn(f) { json.string(f.path) })),
    #("documents", json.array(plan.documents, document_json)),
    #(
      "trash",
      json.array(plan.trash, fn(entry) {
        json.object([
          #("file", document_json(entry.file)),
          #("original_path", json.nullable(entry.original_path, json.string)),
          #("deleted_at_ms", json.int(entry.deleted_at_ms)),
        ])
      }),
    ),
    #(
      "assets",
      json.array(plan.media, fn(m) {
        json.object([
          #("path", json.string(m.path)),
          #("sha256", json.string(m.sha256)),
          #("size", json.int(m.size)),
          #("mime", json.string(m.mime)),
        ])
      }),
    ),
    #(
      "shares",
      json.array(plan.shares, fn(link) {
        let fields = case link.target_rev {
          Ok(rev) -> [#("sha256", json.string(rev))]
          Error(reason) -> [#("paused", json.string(reason))]
        }
        json.object([
          #("token_sha256", json.string(id.sha256_hex(link.share.token))),
          #("path", json.string(link.share.path)),
          ..fields
        ])
      }),
    ),
    #("missing_assets", json.array(plan.missing_media, json.string)),
  ])
}

fn document_json(doc: Document) -> json.Json {
  json.object([
    #("path", json.string(doc.path)),
    #("sha256", json.string(doc.sha256)),
    #("size", json.int(doc.size)),
    #("mtime_ms", json.int(doc.mtime_ms)),
  ])
}
