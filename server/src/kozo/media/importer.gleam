//// Prepare a sealed Markdown or ZIP for one atomic synchronization commit.
//// The archive, media, document bodies and the manifest live in Storage.
//// Control-plane readers see one manifest item or one document at a time.

import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem}
import kozo/doc/path
import kozo/media/asset
import kozo/media/relink
import kozo/media/sniff
import kozo/media/stage.{type Authorize, type Scope, type Source}
import kozo/media/zip
import kozo/storage/port.{type Storage, type StorageError}
import kozo/sync/content
import kozo/sync/tree

pub type Item {
  Folder(path: String)
  Trash(path: String, sha256: String, size: Int)
  Markdown(path: String, sha256: String, size: Int)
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

pub type Reference {
  Reference(upload_id: String, key: String, sha256: String)
}

pub opaque type Manifest {
  Manifest(
    reference: Reference,
    count: Int,
    root: String,
    audience: stage.Audience,
    storage: Storage,
    skipped_trash: Bool,
    converted_links: Bool,
    normalized_names: Int,
  )
}

pub type Error {
  Stage(stage.Error)
  Index(Problem)
  Storage(StorageError)
  Archive(zip.ZipError)
  InvalidPath(String)
  DuplicatePath(String)
  InvalidText(String)
  UnsupportedMedia(String)
  PrivateBackup
  TooLarge(String)
  NoDocuments
  Conflict
}

// Coalesce index updates. The shared tree chooses its page boundaries.
const pending_edit_bytes = 1_048_576

type Prep {
  Prep(
    storage: Storage,
    index: Int,
    root: String,
    pending: List(tree.Edit),
    pending_bytes: Int,
    hasher: crypto.Hasher,
    skipped_trash: Bool,
    converted_links: Bool,
    normalized_names: Int,
  )
}

/// Prepare the whole source before sealing the manifest. For Markdown, name
/// is its intended filename. ZIP keeps archive member names and folders.
pub fn prepare(
  scope: Scope,
  upload_id: String,
  name: String,
  max_document_bytes: Int,
  max_asset_bytes: Int,
  authorize: Authorize,
) -> Result(Manifest, Error) {
  prepare_mode(
    scope,
    upload_id,
    name,
    max_document_bytes,
    max_asset_bytes,
    authorize,
    False,
  )
}

/// Explicitly recover exported trash as trash. The paths in an archive
/// identify the bytes, not a prior workspace, object ID, or sharing grant.
pub fn prepare_recovery(
  scope: Scope,
  upload_id: String,
  name: String,
  max_document_bytes: Int,
  max_asset_bytes: Int,
  authorize: Authorize,
) -> Result(Manifest, Error) {
  prepare_mode(
    scope,
    upload_id,
    name,
    max_document_bytes,
    max_asset_bytes,
    authorize,
    True,
  )
}

fn prepare_mode(
  scope: Scope,
  upload_id: String,
  name: String,
  max_document_bytes: Int,
  max_asset_bytes: Int,
  authorize: Authorize,
  recovery: Bool,
) -> Result(Manifest, Error) {
  use plan <- result.try(
    stage.plan(scope, upload_id) |> result.map_error(Stage),
  )
  use _ <- result.try(case plan.audience.target {
    None ->
      authorize(plan.audience)
      |> result.map_error(fn(error) { Stage(stage.Denied(error)) })
    Some(_) -> Error(Conflict)
  })
  use source <- result.try(
    stage.original(scope, upload_id, plan.kind) |> result.map_error(Stage),
  )
  let mode = case recovery {
    True -> 1
    False -> 0
  }
  let key = stage.digest(<<"import-v4", mode, name:utf8>>)
  use storage <- result.try(
    stage.import_storage(scope, upload_id, key) |> result.map_error(Stage),
  )
  case stage.read_record(storage, "manifest") {
    Ok(bytes) -> load(storage, upload_id, key, plan.audience, bytes)
    Error(port.NotFound) -> {
      let prep =
        Prep(
          storage,
          0,
          tree.empty,
          [],
          0,
          crypto.new_hasher(crypto.Sha256),
          False,
          False,
          0,
        )
      use prep <- result.try(case plan.kind {
        stage.Markdown if !recovery ->
          prepare_markdown(prep, source, name, max_document_bytes)
        stage.Zip ->
          prepare_zip(
            prep,
            scope,
            upload_id,
            source,
            max_document_bytes,
            max_asset_bytes,
            recovery,
          )
        stage.Asset | stage.Markdown -> Error(Conflict)
      })
      use prep <- result.try(flush_edits(prep))
      use _ <- result.try(
        authorize(plan.audience)
        |> result.map_error(fn(error) { Stage(stage.Denied(error)) }),
      )
      let sha256 =
        bit_array.base16_encode(crypto.digest(prep.hasher)) |> string.lowercase
      let manifest =
        Manifest(
          Reference(upload_id, key, sha256),
          prep.index,
          prep.root,
          plan.audience,
          storage,
          prep.skipped_trash,
          prep.converted_links,
          prep.normalized_names,
        )
      let bytes =
        json.object([
          #("count", json.int(prep.index)),
          #("root", json.string(prep.root)),
          #("sha256", json.string(sha256)),
          #("skipped_trash", json.bool(prep.skipped_trash)),
          #("converted_links", json.bool(prep.converted_links)),
          #("normalized_names", json.int(prep.normalized_names)),
        ])
        |> json.to_string
        |> bit_array.from_string
      use _ <- result.try(
        stage.store_once(storage, "manifest", bytes) |> result.map_error(Stage),
      )
      Ok(manifest)
    }
    Error(error) -> Error(Storage(error))
  }
}

pub fn open(scope: Scope, reference: Reference) -> Result(Manifest, Error) {
  use storage <- result.try(
    stage.import_storage(scope, reference.upload_id, reference.key)
    |> result.map_error(Stage),
  )
  use plan <- result.try(
    stage.plan(scope, reference.upload_id) |> result.map_error(Stage),
  )
  use bytes <- result.try(
    stage.read_record(storage, "manifest") |> result.map_error(Storage),
  )
  use manifest <- result.try(load(
    storage,
    reference.upload_id,
    reference.key,
    plan.audience,
    bytes,
  ))
  case manifest.reference.sha256 == reference.sha256 {
    True -> Ok(manifest)
    False -> Error(Conflict)
  }
}

pub fn reference(manifest: Manifest) -> Reference {
  manifest.reference
}

pub fn audience(manifest: Manifest) -> stage.Audience {
  manifest.audience
}

pub fn count(manifest: Manifest) -> Int {
  manifest.count
}

pub fn warnings(manifest: Manifest) -> List(String) {
  let trash = case manifest.skipped_trash {
    False -> []
    True -> [
      "The archive's trash was kept in the original. Select recovery to import it.",
    ]
  }
  let changed = case manifest.converted_links {
    False -> trash
    True -> [
      "Verified relative attachment links were converted to content-addressed paths. The original archive was kept.",
      ..trash
    ]
  }
  case manifest.normalized_names {
    0 -> changed
    count -> [
      int.to_string(count)
        <> " Markdown path(s) were mapped from .markdown to .md. The original was kept.",
      ..changed
    ]
  }
}

/// Traverse the common content-addressed index while building an invisible
/// candidate. The consumer must wait for digest validation before publishing.
pub fn fold(
  manifest: Manifest,
  initial: a,
  consume: fn(a, Int, Item) -> Result(a, Problem),
) -> Result(a, Problem) {
  let start = #(0, crypto.new_hasher(crypto.Sha256), initial)
  use #(count, hasher, result) <- result.try(
    tree.visit(
      manifest.storage,
      manifest.root,
      start,
      fn(state, _) { Ok(#(state, True)) },
      fn(state, row) {
        let #(index, hasher, current) = state
        let #(key, record) = row
        case index < manifest.count && key == content.sequence(index) {
          False -> Error(problem.Unavailable("invalid import manifest order"))
          True -> {
            let bytes = <<record:utf8>>
            use item <- result.try(
              json.parse_bits(bytes, item_decoder())
              |> result.replace_error(problem.Unavailable(
                "invalid import manifest entry",
              )),
            )
            use current <- result.try(consume(current, index, item))
            Ok(#(index + 1, hash_record(hasher, bytes), current))
          }
        }
      },
    ),
  )
  let actual =
    bit_array.base16_encode(crypto.digest(hasher)) |> string.lowercase
  case count == manifest.count && actual == manifest.reference.sha256 {
    True -> Ok(result)
    False -> Error(problem.Unavailable("import manifest digest mismatch"))
  }
}

pub fn body(
  manifest: Manifest,
  sha256: String,
  size: Int,
) -> Result(BitArray, Error) {
  case asset.is_hash(sha256) && size >= 0 {
    False -> Error(Conflict)
    True ->
      read_text(
        stage.Source(size, fn(offset, length) {
          manifest.storage.read_range("bodies/" <> sha256, offset, length)
        }),
        sha256,
        size,
      )
      |> result.try(fn(bytes) {
        case stage.digest(bytes) == sha256 {
          True -> Ok(bytes)
          False -> Error(Conflict)
        }
      })
  }
}

fn load(
  storage: Storage,
  upload_id: String,
  key: String,
  audience: stage.Audience,
  bytes: BitArray,
) -> Result(Manifest, Error) {
  let decoder = {
    use count <- decode.field("count", decode.int)
    use root <- decode.field("root", decode.string)
    use hash <- decode.field("sha256", decode.string)
    use skipped <- decode.field("skipped_trash", decode.bool)
    use converted <- decode.field("converted_links", decode.bool)
    use normalized <- decode.field("normalized_names", decode.int)
    decode.success(#(count, root, hash, skipped, converted, normalized))
  }
  case json.parse_bits(bytes, decoder) {
    Ok(#(count, root, hash, skipped, converted, normalized))
      if count >= 0 && normalized >= 0 && normalized <= count
    ->
      case
        asset.is_hash(hash)
        && {
          count == 0 && root == tree.empty || count > 0 && asset.is_hash(root)
        }
      {
        True ->
          Ok(Manifest(
            Reference(upload_id, key, hash),
            count,
            root,
            audience,
            storage,
            skipped,
            converted,
            normalized,
          ))
        False -> Error(Conflict)
      }
    _ -> Error(Conflict)
  }
}

fn prepare_markdown(
  prep: Prep,
  source: Source,
  name: String,
  max: Int,
) -> Result(Prep, Error) {
  use name <- result.try(safe_name(name))
  case
    relink.is_markdown(name)
    && !string.contains(name, "/")
    && !relink.is_junk(name)
  {
    False -> Error(InvalidPath(name))
    True -> {
      use bytes <- result.try(read_text(source, name, max))
      write_markdown(prep, name, bytes)
    }
  }
}

fn prepare_zip(
  prep: Prep,
  scope: Scope,
  upload_id: String,
  source: Source,
  max_doc: Int,
  max_asset: Int,
  recovery: Bool,
) -> Result(Prep, Error) {
  // Check both budgets before staging any extracted entries. The largest
  // staged object also bounds unpacked bytes. Cap the number of entries
  // separately because small entries still incur storage work per entry.
  let limits = zip.Limits(int.min(source.size / 46, 10_000), max_asset)
  use archive <- result.try(
    zip.open_source(source, limits) |> result.map_error(zip_error),
  )
  use _ <- result.try(
    zip.fold_entries(archive, Nil, fn(_, _, entry) {
      use name <- result.try(safe_name(entry.name))
      let folded = string.lowercase(name)
      case
        folded == "kozo-backup" || string.starts_with(folded, "kozo-backup/")
      {
        True -> Error(PrivateBackup)
        False -> Ok(Nil)
      }
    })
    |> result.map_error(zip_error),
  )
  use prep <- result.try(
    zip.fold_entries(archive, prep, fn(prep, offset, entry) {
      use name <- result.try(safe_name(entry.name))
      let destination = case is_document(name, entry.name) {
        True -> markdown_name(name)
        False -> name
      }
      use _ <- result.try(claim_name(
        prep.storage,
        destination,
        entry.name,
        offset,
      ))
      prepare_member(
        prep,
        archive,
        entry,
        name,
        scope,
        upload_id,
        max_asset,
        recovery,
      )
    })
    |> result.map_error(zip_error),
  )
  use prep <- result.try(
    zip.fold_entries(archive, prep, fn(prep, _, entry) {
      use name <- result.try(safe_name(entry.name))
      // Every attachment is already present when a body enters the manifest,
      // including a recovered body whose ZIP member preceded its assets.
      case
        is_document(name, entry.name),
        recovery && trash_file(name, entry.name)
      {
        False, False -> Ok(prep)
        False, True -> {
          use bytes <- result.try(document_bytes(archive, entry, max_doc))
          write_text(prep, name, bytes, Trash)
        }
        True, _ -> {
          use bytes <- result.try(document_bytes(archive, entry, max_doc))
          use text <- result.try(
            bit_array.to_string(bytes)
            |> result.replace_error(InvalidText(name)),
          )
          let parent = path.split(name).0
          use attachments <- result.try(document_links(
            prep.storage,
            parent,
            text,
          ))
          let changed = relink.relink_verified(text, parent, attachments)
          let prep =
            Prep(
              ..prep,
              converted_links: prep.converted_links || changed != text,
            )
          write_markdown(prep, name, <<changed:utf8>>)
        }
      }
    })
    |> result.map_error(zip_error),
  )
  case prep.index == 0 && !prep.skipped_trash {
    True -> Error(NoDocuments)
    False -> Ok(prep)
  }
}

fn prepare_member(
  prep: Prep,
  archive: zip.Directory,
  entry: zip.Entry,
  name: String,
  scope: Scope,
  upload_id: String,
  max_asset: Int,
  recovery: Bool,
) -> Result(Prep, Error) {
  let directory = string.ends_with(entry.name, "/")
  case trash_path(name), directory, is_document(name, entry.name) {
    True, False, _ if recovery -> Ok(prep)
    True, _, _ ->
      validate_member(archive, entry)
      |> result.replace(Prep(..prep, skipped_trash: !recovery))
    False, True, _ -> {
      // A ZIP folder is empty even when its method is deflate.
      use _ <- result.try(
        zip.fold_entry(archive, entry, 0, Nil, fn(_, _) { Ok(Nil) })
        |> result.map_error(zip_error),
      )
      case media_directory(name) || relink.is_junk(name) {
        True -> Ok(prep)
        False -> append(prep, Folder(name))
      }
    }
    False, False, True -> Ok(prep)
    False, False, False -> {
      case relink.is_junk(name) {
        True -> validate_member(archive, entry) |> result.replace(prep)
        False -> {
          use found <- result.try(read_media(
            archive,
            entry,
            scope,
            upload_id,
            max_asset,
          ))
          case found, media_directory(name) {
            None, True -> Error(UnsupportedMedia(entry.name))
            None, False -> Ok(prep)
            Some(found), _ -> {
              let canonical = asset.path_of(found.hash, found.ext)
              use _ <- result.try(
                stage.store_once(prep.storage, link_key(name), <<
                  canonical:utf8,
                >>)
                |> result.map_error(Stage),
              )
              append(
                prep,
                Media(
                  name,
                  found.hash,
                  found.ext,
                  found.mime,
                  found.size,
                  found.width,
                  found.height,
                ),
              )
            }
          }
        }
      }
    }
  }
}

fn trash_path(name: String) -> Bool {
  name == path.trash || string.starts_with(name, path.trash <> "/")
}

fn trash_file(name: String, archive_name: String) -> Bool {
  trash_path(name) && !string.ends_with(archive_name, "/")
}

fn media_directory(name: String) -> Bool {
  name == path.assets || string.starts_with(name, path.assets <> "/")
}

fn is_document(name: String, archive_name: String) -> Bool {
  relink.is_markdown(name)
  && !media_directory(name)
  && !relink.is_junk(name)
  && !string.ends_with(archive_name, "/")
}

fn markdown_name(name: String) -> String {
  case string.ends_with(string.lowercase(name), ".markdown") {
    True -> string.drop_end(name, 9) <> ".md"
    False -> name
  }
}

fn write_markdown(
  prep: Prep,
  name: String,
  bytes: BitArray,
) -> Result(Prep, Error) {
  let destination = markdown_name(name)
  let prep = case name == destination {
    True -> prep
    False -> Prep(..prep, normalized_names: prep.normalized_names + 1)
  }
  write_text(prep, destination, bytes, Markdown)
}

fn claim_name(
  storage: Storage,
  name: String,
  original: String,
  offset: Int,
) -> Result(Nil, Error) {
  let folded = relink.portable_name(name)
  let key = "names/" <> stage.digest(<<folded:utf8>>)
  case stage.store_once(storage, key, <<offset:size(64), original:utf8>>) {
    Ok(_) -> Ok(Nil)
    Error(stage.Conflict) -> {
      use prior <- result.try(
        stage.read_record(storage, key) |> result.map_error(Storage),
      )
      case prior {
        <<_:size(64), previous:bits>> ->
          case bit_array.to_string(previous) {
            Ok(previous) ->
              Error(DuplicatePath(original <> " conflicts with " <> previous))
            Error(_) -> Error(Conflict)
          }
        _ -> Error(Conflict)
      }
    }
    Error(error) -> Error(Stage(error))
  }
}

fn link_key(name: String) -> String {
  "links/" <> stage.digest(<<name:utf8>>)
}

fn document_links(
  storage: Storage,
  parent: String,
  text: String,
) -> Result(Dict(String, String), Error) {
  relink.sources(text)
  |> list.flat_map(relink.candidates(parent, _))
  |> list.unique
  |> list.try_fold(dict.new(), fn(found, name) {
    case stage.read_record(storage, link_key(name)) {
      Ok(bytes) -> {
        use path <- result.map(
          bit_array.to_string(bytes) |> result.replace_error(Conflict),
        )
        dict.insert(found, name, path)
      }
      Error(port.NotFound) -> Ok(found)
      Error(error) -> Error(Storage(error))
    }
  })
}

fn validate_member(
  archive: zip.Directory,
  entry: zip.Entry,
) -> Result(Nil, Error) {
  zip.fold_entry(archive, entry, entry.size, Nil, fn(_, _) { Ok(Nil) })
  |> result.map_error(zip_error)
}

fn document_bytes(
  archive: zip.Directory,
  entry: zip.Entry,
  max: Int,
) -> Result(BitArray, Error) {
  case entry.size > max {
    True -> Error(TooLarge(entry.name))
    False ->
      zip.fold_entry(archive, entry, max, <<>>, fn(acc, bytes) {
        Ok(bit_array.append(acc, bytes))
      })
      |> result.map_error(zip_error)
  }
}

fn safe_name(name: String) -> Result(String, Error) {
  case zip.is_safe(name), relink.normalize(name) {
    True, Ok(clean) if clean != "" -> Ok(clean)
    _, _ -> Error(InvalidPath(name))
  }
}

type ProbeError {
  Header(BitArray)
}

fn read_media(
  archive: zip.Directory,
  entry: zip.Entry,
  scope: Scope,
  upload_id: String,
  max: Int,
) -> Result(Option(asset.Asset), Error) {
  let head =
    zip.fold_entry(archive, entry, entry.size, <<>>, fn(acc, bytes) {
      let wanted = 4096 - bit_array.byte_size(acc)
      case bit_array.byte_size(bytes) >= wanted {
        True -> {
          let assert Ok(prefix) = bit_array.slice(bytes, 0, wanted)
          Error(Header(<<acc:bits, prefix:bits>>))
        }
        False -> Ok(bit_array.append(acc, bytes))
      }
    })
  use head <- result.try(case head {
    Ok(head) | Error(zip.Sink(Header(head))) -> Ok(head)
    Error(zip.Broken(error)) -> Error(Archive(error))
    Error(zip.ReadStorage(error)) -> Error(Storage(error))
  })
  case result.is_ok(sniff.sniff(head)) || result.is_ok(sniff.mp3_offset(head)) {
    False -> {
      use _ <- result.map(
        zip.fold_entry(archive, entry, entry.size, Nil, fn(_, _) { Ok(Nil) })
        |> result.map_error(zip_error),
      )
      None
    }
    True -> {
      use upload <- result.try(
        stage.begin_import_asset(scope, upload_id, max)
        |> result.map_error(Stage),
      )
      case
        zip.fold_entry(archive, entry, max, upload, fn(upload, bytes) {
          asset.feed(upload, bytes)
          |> result.map_error(fn(error) { Stage(stage.Media(error)) })
        })
      {
        Ok(upload) ->
          stage.put_import_asset(upload)
          |> result.map(Some)
          |> result.map_error(Stage)
        Error(zip.Sink(error)) -> Error(error)
        Error(error) -> {
          asset.cancel(upload)
          Error(zip_error(error))
        }
      }
    }
  }
}

fn zip_error(error: zip.RangeError(Error)) -> Error {
  case error {
    zip.Broken(error) -> Archive(error)
    zip.ReadStorage(error) -> Storage(error)
    zip.Sink(error) -> error
  }
}

fn read_text(
  source: Source,
  name: String,
  max: Int,
) -> Result(BitArray, Error) {
  case source.size > max {
    True -> Error(TooLarge(name))
    False if source.size == 0 -> Ok(<<>>)
    False -> {
      use bytes <- result.try(
        source.read(0, source.size) |> result.map_error(Storage),
      )
      case bit_array.byte_size(bytes) == source.size {
        True -> Ok(bytes)
        False -> Error(Storage(port.IoError("short Markdown source")))
      }
    }
  }
}

fn write_text(
  prep: Prep,
  name: String,
  bytes: BitArray,
  item: fn(String, String, Int) -> Item,
) -> Result(Prep, Error) {
  use _ <- result.try(
    bit_array.to_string(bytes) |> result.replace_error(InvalidText(name)),
  )
  let digest = stage.digest(bytes)
  let size = bit_array.byte_size(bytes)
  let key = "bodies/" <> digest
  let storage = prep.storage
  use _ <- result.try(case storage.stat(key) {
    Ok(port.Stat(is_dir: False, size: found, ..)) if found == size ->
      asset.verify(storage, key, size, digest)
      |> result.map_error(fn(error) { Stage(stage.Media(error)) })
    Error(port.NotFound) -> {
      use _ <- result.try(
        storage.mkdir_p("bodies") |> result.map_error(Storage),
      )
      storage.write_atomic(key, bytes) |> result.map_error(Storage)
    }
    Error(error) -> Error(Storage(error))
    Ok(_) -> Error(Conflict)
  })
  append(prep, item(name, digest, size))
}

fn append(prep: Prep, item: Item) -> Result(Prep, Error) {
  let record = encode(item)
  let bytes = <<record:utf8>>
  let size = bit_array.byte_size(bytes)
  use prep <- result.map(case prep.pending_bytes + size > pending_edit_bytes {
    True -> flush_edits(prep)
    False -> Ok(prep)
  })
  let edit = tree.Edit(content.sequence(prep.index), Some(record))
  Prep(
    ..prep,
    index: prep.index + 1,
    pending: [edit, ..prep.pending],
    pending_bytes: prep.pending_bytes + size,
    hasher: hash_record(prep.hasher, bytes),
  )
}

fn flush_edits(prep: Prep) -> Result(Prep, Error) {
  use root <- result.map(
    tree.update(prep.storage, prep.root, prep.pending)
    |> result.map_error(Index),
  )
  Prep(..prep, root:, pending: [], pending_bytes: 0)
}

fn hash_record(hasher: crypto.Hasher, bytes: BitArray) -> crypto.Hasher {
  let size = bit_array.byte_size(bytes)
  crypto.hash_chunk(hasher, <<size:size(32), bytes:bits>>)
}

fn encode(item: Item) -> String {
  let #(path, sha256, size, details) = case item {
    Folder(path) -> #(path, "", 0, [#("kind", json.string("folder"))])
    Trash(path, sha256, size) -> #(path, sha256, size, [
      #("kind", json.string("trash")),
    ])
    Markdown(path, sha256, size) -> #(path, sha256, size, [
      #("kind", json.string("markdown")),
    ])
    Media(path, sha256, ext, mime, size, width, height) -> #(
      path,
      sha256,
      size,
      [
        #("kind", json.string("asset")),
        #("ext", json.string(ext)),
        #("mime", json.string(mime)),
        #("width", json.nullable(width, json.int)),
        #("height", json.nullable(height, json.int)),
      ],
    )
  }
  json.object([
    #("path", json.string(path)),
    #("sha256", json.string(sha256)),
    #("size", json.int(size)),
    ..details
  ])
  |> json.to_string
}

fn item_decoder() -> decode.Decoder(Item) {
  use kind <- decode.field("kind", decode.string)
  use path <- decode.field("path", decode.string)
  use hash <- decode.field("sha256", decode.string)
  use size <- decode.field("size", decode.int)
  case kind {
    "asset" -> {
      use ext <- decode.field("ext", decode.string)
      use mime <- decode.field("mime", decode.string)
      use width <- decode.optional_field(
        "width",
        None,
        decode.optional(decode.int),
      )
      use height <- decode.optional_field(
        "height",
        None,
        decode.optional(decode.int),
      )
      decode.success(Media(path, hash, ext, mime, size, width, height))
    }
    "markdown" -> decode.success(Markdown(path, hash, size))
    "folder" -> decode.success(Folder(path))
    "trash" -> decode.success(Trash(path, hash, size))
    _ -> decode.failure(Markdown("", "", 0), "manifest item")
  }
}
