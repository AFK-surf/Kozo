//// An explicit, read-only inventory of a legacy workspace.

import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/set
import gleam/string
import kozo/auth/problem
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service
import kozo/maintenance/tree
import kozo/media/asset
import kozo/media/sniff
import kozo/storage/port.{type Storage}
import kozo/store/control
import kozo/store/id
import kozo/store/model
import kozo/store/share_locator
import kozo/store/workspace_record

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

pub type MissingMedia {
  MissingMedia(document_path: String, asset_path: String)
}

pub type Issue {
  Issue(file: Document, reason: String)
}

pub type Plan {
  Plan(
    workspace: model.Workspace,
    folders: List(service.Folder),
    documents: List(Document),
    trash: List(Trashed),
    media: List(Media),
    shares: List(Link),
    missing_media: List(MissingMedia),
    issues: List(Issue),
    digest: String,
  )
}

pub fn source(root: Storage, workspace_id: String) -> Storage {
  port.scoped(root, model.workspace_files(workspace_id))
}

pub fn read(root: Storage, workspace_id: String) -> Result(Plan, String) {
  use registration <- result.try(
    workspace_record.read(control.new(root), workspace_id)
    |> result.map_error(string.inspect),
  )
  case registration {
    Some(workspace_record.Ordinary(workspace)) -> read_known(root, workspace)
    Some(workspace_record.Migrating(origin)) ->
      read_known(root, origin.workspace)
    _ -> Error("workspace has no unconverted source registration")
  }
}

/// The source and active share index are read without going through access,
/// because access itself uses the upgrade coordinator.
pub fn read_known(
  root: Storage,
  workspace: model.Workspace,
) -> Result(Plan, String) {
  let c = control.new(root)
  let storage = source(root, workspace.id)
  let storage =
    port.Storage(..storage, list: fn(dir) {
      case storage.list(dir) {
        Error(port.NotFound)
          if dir != "" && dir != ".trash" && dir != "assets"
        -> Error(port.IoError("listed legacy directory disappeared: " <> dir))
        answer -> answer
      }
    })
  let ws = service.workspace(storage)
  use #(folders, entries) <- result.try(
    service.scan_all(ws) |> result.map_error(string.inspect),
  )
  use listed <- result.try(
    asset.all(storage) |> result.map_error(string.inspect),
  )
  use assets <- result.try(list.try_map(listed, media_entry(storage, _)))
  let #(media, media_issues) = partition(assets)
  let media = list.sort(media, fn(a, b) { string.compare(a.path, b.path) })
  let available = list.map(media, fn(m) { #(m.sha256, m.ext) }) |> set.from_list
  use docs <- result.try(
    list.try_map(entries, fn(entry) {
      use checked <- result.map(document(
        storage,
        entry.path,
        entry.size,
        entry.mtime_ms,
      ))
      result.map(checked, fn(pair) {
        let #(file, refs) = pair
        let missing =
          list.filter_map(refs, fn(ref) {
            case set.contains(available, ref) {
              True -> Error(Nil)
              False -> Ok(MissingMedia(file.path, asset.path_of(ref.0, ref.1)))
            }
          })
        #(file, missing)
      })
    }),
  )
  let #(docs, doc_issues) = partition(docs)
  let documents = list.map(docs, fn(pair) { pair.0 })
  use trashed <- result.try(
    service.trash_list(ws) |> result.map_error(string.inspect),
  )
  use trash <- result.try(
    list.try_map(trashed, fn(entry) {
      let at = ".trash/" <> entry.name <> ".md"
      use checked <- result.map(document(
        storage,
        at,
        entry.size,
        entry.deleted_at_ms,
      ))
      result.map(checked, fn(pair) {
        Trashed(pair.0, entry.original_path, entry.deleted_at_ms)
      })
    }),
  )
  let #(trash, trash_issues) = partition(trash)
  use shares <- result.try(share_links(c, workspace.id, documents))
  let issues = list.flatten([media_issues, doc_issues, trash_issues])
  let missing_media = list.flat_map(docs, fn(pair) { pair.1 })
  Plan(
    workspace,
    folders,
    documents,
    trash,
    media,
    shares,
    missing_media,
    issues,
    "",
  )
  |> fingerprint
  |> Ok
}

fn partition(rows: List(Result(a, Issue))) -> #(List(a), List(Issue)) {
  #(
    list.filter_map(rows, fn(row) { result.replace_error(row, Nil) }),
    list.filter_map(rows, fn(row) {
      case row {
        Ok(_) -> Error(Nil)
        Error(issue) -> Ok(issue)
      }
    }),
  )
}

fn document(
  storage: Storage,
  at: String,
  size: Int,
  mtime: Int,
) -> Result(Result(#(Document, List(#(String, String))), Issue), String) {
  case size > service.max_doc_bytes() {
    True -> {
      use digest <- result.map(tree.digest(storage, at, size))
      Error(Issue(Document(at, digest, size, mtime), "document_too_large"))
    }
    False -> {
      use bytes <- result.try(
        storage.read_range(at, 0, size) |> result.map_error(tree.error(at, _)),
      )
      use actual <- result.try(
        storage.stat(at) |> result.map_error(tree.error(at, _)),
      )
      case
        bit_array.byte_size(bytes) == size
        && actual == port.Stat(size, mtime, False)
      {
        False -> Error("source changed while reading: " <> at)
        True -> {
          let file = Document(at, service.rev_of(bytes), size, mtime)
          Ok(case bit_array.to_string(bytes) {
            Ok(content) -> Ok(#(file, markdown.asset_refs(content)))
            Error(_) -> Error(Issue(file, "document_not_utf8"))
          })
        }
      }
    }
  }
}

fn media_entry(
  storage: Storage,
  entry: asset.Stored,
) -> Result(Result(Media, Issue), String) {
  let at = asset.path_of(entry.hash, entry.ext)
  use hash <- result.try(tree.digest(storage, at, entry.size))
  use header <- result.try(
    storage.read_range(at, 0, int.min(asset.head_bytes, entry.size))
    |> result.map_error(tree.error(at, _)),
  )
  let issue =
    Issue(Document(at, hash, entry.size, entry.mtime_ms), "asset_invalid")
  use _ <- result.try(
    case bit_array.byte_size(header) == int.min(asset.head_bytes, entry.size) {
      True -> Ok(Nil)
      False -> Error("short asset header: " <> at)
    },
  )
  Ok(case sniff.sniff(header), sniff.of_ext(entry.ext) {
    Ok(kind), Ok(expected) if hash == entry.hash && kind == expected -> {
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
    _, _ -> Error(issue)
  })
}

fn share_links(
  c: control.Control,
  ws: String,
  documents: List(Document),
) -> Result(List(Link), String) {
  use declared <- result.try(
    share_locator.legacy_list(c, ws) |> result.map_error(string.inspect),
  )
  let revisions =
    list.map(documents, fn(doc) { #(doc.path, doc.sha256) }) |> dict.from_list
  let counts =
    list.fold(declared, dict.new(), fn(counts, share) {
      dict.upsert(counts, share.token, fn(n) { option.unwrap(n, 0) + 1 })
    })
  list.try_map(declared, fn(share) {
    case share_locator.read(c, share.token) {
      Ok(found) if found.workspace_id == ws && share.workspace_id == ws -> {
        let checked = case
          share_locator.matches_legacy(found, share),
          dict.get(counts, share.token) == Ok(1)
        {
          False, _ -> Error("locator_mismatch")
          True, False -> Error("duplicate_share")
          True, True ->
            dict.get(revisions, share.path)
            |> result.replace_error("target_missing")
        }
        Ok(Link(share, checked))
      }
      Ok(_) | Error(problem.Missing(_)) ->
        Ok(Link(share, Error("locator_mismatch")))
      Error(reason) -> Error(string.inspect(reason))
    }
  })
  |> result.map(
    list.sort(_, fn(a, b) { string.compare(a.share.token, b.share.token) }),
  )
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
    #("missing_assets", json.array(plan.missing_media, missing_media_json)),
    #("retained_originals", json.array(plan.issues, issue_json)),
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

fn issue_json(issue: Issue) -> json.Json {
  json.object([
    #("file", document_json(issue.file)),
    #("reason", json.string(issue.reason)),
  ])
}

/// The candidate manifest is immutable and includes the full comparison data.
/// Its digest binds ordering, source ACL, raw byte hashes, and diagnostics.
pub fn encode(plan: Plan) -> json.Json {
  json.object([
    #("workspace", model.workspace_to_json(plan.workspace)),
    #(
      "folders",
      json.array(plan.folders, fn(folder) { json.string(folder.path) }),
    ),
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
      "media",
      json.array(plan.media, fn(media) {
        json.object([
          #("path", json.string(media.path)),
          #("sha256", json.string(media.sha256)),
          #("mime", json.string(media.mime)),
          #("ext", json.string(media.ext)),
          #("size", json.int(media.size)),
          #("width", json.nullable(media.width, json.int)),
          #("height", json.nullable(media.height, json.int)),
        ])
      }),
    ),
    #(
      "shares",
      json.array(plan.shares, fn(link) {
        let target = case link.target_rev {
          Ok(rev) -> #("sha256", json.string(rev))
          Error(reason) -> #("paused", json.string(reason))
        }
        json.object([#("share", model.share_to_json(link.share)), target])
      }),
    ),
    #("missing_media", json.array(plan.missing_media, missing_media_json)),
    #("issues", json.array(plan.issues, issue_json)),
  ])
}

fn fingerprint(plan: Plan) -> Plan {
  Plan(..plan, digest: encode(plan) |> json.to_string |> id.sha256_hex)
}

pub fn decoder() -> decode.Decoder(Plan) {
  use workspace <- decode.field("workspace", model.workspace_decoder())
  use folders <- decode.field(
    "folders",
    decode.list(
      decode.map(decode.string, fn(at) { service.Folder(at, path.split(at).1) }),
    ),
  )
  use documents <- decode.field("documents", decode.list(document_decoder()))
  use trash <- decode.field("trash", decode.list(trash_decoder()))
  use media <- decode.field("media", decode.list(media_decoder()))
  use shares <- decode.field("shares", decode.list(link_decoder()))
  use missing_media <- decode.field(
    "missing_media",
    decode.list(missing_media_decoder()),
  )
  use issues <- decode.field("issues", decode.list(issue_decoder()))
  decode.success(
    fingerprint(Plan(
      workspace,
      folders,
      documents,
      trash,
      media,
      shares,
      missing_media,
      issues,
      "",
    )),
  )
}

fn document_decoder() -> decode.Decoder(Document) {
  use path <- decode.field("path", decode.string)
  use sha256 <- decode.field("sha256", decode.string)
  use size <- decode.field("size", decode.int)
  use mtime <- decode.field("mtime_ms", decode.int)
  decode.success(Document(path, sha256, size, mtime))
}

fn trash_decoder() -> decode.Decoder(Trashed) {
  use file <- decode.field("file", document_decoder())
  use original_path <- decode.field(
    "original_path",
    decode.optional(decode.string),
  )
  use deleted_at <- decode.field("deleted_at_ms", decode.int)
  decode.success(Trashed(file, original_path, deleted_at))
}

fn media_decoder() -> decode.Decoder(Media) {
  use path <- decode.field("path", decode.string)
  use sha256 <- decode.field("sha256", decode.string)
  use ext <- decode.field("ext", decode.string)
  use mime <- decode.field("mime", decode.string)
  use size <- decode.field("size", decode.int)
  use width <- decode.field("width", decode.optional(decode.int))
  use height <- decode.field("height", decode.optional(decode.int))
  decode.success(Media(path, sha256, ext, mime, size, width, height))
}

fn link_decoder() -> decode.Decoder(Link) {
  use share <- decode.field("share", model.share_decoder())
  use target <- decode.then(
    decode.one_of(
      decode.field("sha256", decode.string, fn(rev) { decode.success(Ok(rev)) }),
      [
        decode.field("paused", decode.string, fn(reason) {
          decode.success(Error(reason))
        }),
      ],
    ),
  )
  decode.success(Link(share, target))
}

fn issue_decoder() -> decode.Decoder(Issue) {
  use file <- decode.field("file", document_decoder())
  use reason <- decode.field("reason", decode.string)
  decode.success(Issue(file, reason))
}

fn missing_media_json(reference: MissingMedia) -> json.Json {
  json.object([
    #("document_path", json.string(reference.document_path)),
    #("asset_path", json.string(reference.asset_path)),
  ])
}

fn missing_media_decoder() -> decode.Decoder(MissingMedia) {
  use document <- decode.field("document_path", decode.string)
  use asset <- decode.field("asset_path", decode.string)
  decode.success(MissingMedia(document, asset))
}
