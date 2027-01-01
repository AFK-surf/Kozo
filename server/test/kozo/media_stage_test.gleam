import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem
import kozo/doc/path
import kozo/http/transport
import kozo/maintenance/temporary
import kozo/media/archive
import kozo/media/asset
import kozo/media/importer
import kozo/media/relink
import kozo/media/sniff
import kozo/media/stage
import kozo/media/zip
import kozo/media_fixtures as fx
import kozo/mem_storage
import kozo/storage/port
import kozo/transfer_test

const upload = "0123456789abcdef0123456789abcdef"

fn reader(bytes: BitArray) -> transport.Reader {
  fn(_) { Ok(transport.Chunk(bytes, transport.no_body())) }
}

fn allow(_) {
  Ok(Nil)
}

pub fn resumes_by_offset_and_keeps_the_original_private_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(owner) = stage.make(storage, "workspace", "author")
  let assert Ok(other) = stage.make(storage, "workspace", "reader")
  let png = fx.decode(fx.png_37x21)
  let assert Ok(padding) =
    bit_array.slice(
      <<0:size(8_388_608)>>,
      0,
      stage.part_bytes - bit_array.byte_size(png),
    )
  let first = bit_array.append(png, padding)
  let last = <<"last":utf8>>
  let original = bit_array.append(first, last)
  let hash = stage.digest(original)
  let size = bit_array.byte_size(original)
  let plan =
    stage.Plan(
      stage.Asset,
      hash,
      size,
      stage.Audience(5, Some(#("document", 2))),
    )
  let assert Ok(stage.Status(next_offset: 0, ..)) =
    stage.start(owner, upload, plan, size, allow)
  assert stage.put_part(owner, upload, stage.part_bytes, reader(last), allow)
    == Error(stage.Incomplete)
  assert stage.status(other, upload) == Error(stage.Missing)
  let assert Ok(stage.Status(next_offset: resume_offset, ..)) =
    stage.put_part(owner, upload, 0, reader(first), allow)
  assert resume_offset == stage.part_bytes
  let assert Ok(reconnected) = stage.make(storage, "workspace", "author")
  assert stage.start(reconnected, upload, plan, size, allow)
    == stage.status(owner, upload)
  let assert Ok(_) =
    stage.put_part(reconnected, upload, 0, reader(first), allow)
  let assert Ok(_) =
    stage.put_part(reconnected, upload, stage.part_bytes, reader(last), allow)
  assert stage.put_part(
      owner,
      upload,
      stage.part_bytes,
      reader(<<"LAST":utf8>>),
      allow,
    )
    == Error(stage.Conflict)
  assert stage.resolve_asset(owner, upload, hash, "png")
    == Error(stage.Incomplete)
  let assert Ok(stage.Status(seal: Some(stage.Seal(Some("png"))), ..)) =
    stage.seal(owner, upload, allow)
  let assert Ok(found) = stage.resolve_asset(owner, upload, hash, "png")
  assert found.hash == hash && found.size == size
  assert stage.resolve_asset(other, upload, hash, "png") == Error(stage.Missing)
  let scoped = port.scoped(storage, "workspaces/workspace")
  assert scoped.stat(asset.path_of(hash, "png")) == Error(port.NotFound)
  assert scoped.read_all(stage.payload_path(hash, "png")) == Ok(original)
}

pub fn permission_change_and_same_length_corruption_preserve_parts_test() {
  let #(tree, storage) = mem_storage.new()
  let assert Ok(owner) = stage.make(storage, "workspace", "author")
  let bytes = fx.decode(fx.png_37x21)
  let hash = stage.digest(bytes)
  let size = bit_array.byte_size(bytes)
  let plan = stage.Plan(stage.Asset, hash, size, stage.Audience(5, None))
  let assert Ok(_) = stage.start(owner, upload, plan, size, allow)
  let assert Ok(_) = stage.put_part(owner, upload, 0, reader(bytes), allow)
  let deny = fn(_) { Error(problem.Conflict("audience changed")) }
  assert stage.seal(owner, upload, deny)
    == Error(stage.Denied(problem.Conflict("audience changed")))
  let scoped = port.scoped(storage, "workspaces/workspace")
  let target = stage.payload_path(hash, "png")
  let assert Ok(_) = scoped.mkdir_p(".kozo/sync-media/assets/" <> prefix(hash))
  let assert Ok(rest) = bit_array.slice(bytes, 1, size - 1)
  let corrupt = <<0, rest:bits>>
  let assert Ok(_) = scoped.write_atomic(target, corrupt)
  assert stage.seal(owner, upload, allow) == Error(stage.HashMismatch)
  assert mem_storage.temps(tree) == 0
  let assert Ok(stage.Status(next_offset:, seal: None, ..)) =
    stage.status(owner, upload)
  assert next_offset == size
  assert scoped.read_all(target) == Ok(corrupt)
  let assert Ok(_) = scoped.delete(target)
  let assert Ok(_) = stage.seal(owner, upload, allow)
  assert scoped.read_all(target) == Ok(bytes)
}

pub fn streams_zip_members_and_checks_the_exact_byte_count_test() {
  let text = <<"# 光\r\n":utf8, 0:size(800_000)>>
  let assert Ok(bytes) = transfer_test.fixture_zip([#("笔记/a.md", text)])
  let source =
    stage.Source(bit_array.byte_size(bytes), fn(offset, length) {
      assert length <= 65_557
      bit_array.slice(bytes, offset, length)
      |> result.replace_error(port.NotFound)
    })
  let assert Ok(archive) = zip.open_source(source, transfer_test.fixture_limits)
  let assert Ok([entry]) =
    zip.fold_entries(archive, [], fn(acc, _, entry) { Ok([entry, ..acc]) })
  assert entry.name == "笔记/a.md"
  let assert Ok(digest) =
    zip.fold_entry(
      archive,
      entry,
      bit_array.byte_size(text),
      <<>>,
      fn(acc, chunk) {
        assert bit_array.byte_size(chunk) <= 65_536
        Ok(bit_array.append(acc, chunk))
      },
    )
  assert digest == text
  let assert Error(zip.Broken(zip.TooLarge)) =
    zip.fold_entry(archive, entry, 1, Nil, fn(_, _) { Ok(Nil) })
}

fn prefix(hash: String) -> String {
  let assert Ok(bytes) = bit_array.slice(<<hash:utf8>>, 0, 2)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

pub fn one_verified_zip_import_manifest_retains_its_original_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let png = fx.decode(fx.png_37x21)
  let prose = <<
    "The literal `![example](../image.png)` and \\![escape](../image.png) stay.\r\n":utf8,
  >>
  let source = <<
    "# 睡眠\r\n\r\n":utf8,
    prose:bits,
    "![图](../image.png#t=1)\r\n":utf8,
  >>
  let assert Ok(zip_bytes) =
    transfer_test.fixture_zip([
      #("project/note/a.md", source),
      #("project/image.png", png),
    ])
  let size = bit_array.byte_size(zip_bytes)
  let plan =
    stage.Plan(
      stage.Zip,
      stage.digest(zip_bytes),
      size,
      stage.Audience(2, None),
    )
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader(zip_bytes), allow)
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let assert Ok(manifest) =
    importer.prepare(scope, upload, "", 4096, 4096, allow)
  let assert Ok(again) = importer.open(scope, importer.reference(manifest))
  let assert Ok([
    importer.Markdown("project/note/a.md", body_hash, body_size),
    importer.Media(
      "project/image.png",
      png_hash,
      "png",
      "image/png",
      _,
      Some(37),
      Some(21),
    ),
  ]) = importer.fold(again, [], fn(acc, _, item) { Ok([item, ..acc]) })
  let assert [_] = importer.warnings(again)
  let link = asset.path_of(png_hash, "png")
  assert png_hash == stage.digest(png)
  assert importer.body(again, body_hash, body_size)
    == Ok(<<
      "# 睡眠\r\n\r\n":utf8,
      prose:bits,
      "![图](":utf8,
      link:utf8,
      "#t=1)\r\n":utf8,
    >>)
  let assert Ok(original) = stage.original(scope, upload, stage.Zip)
  assert original.read(0, original.size) == Ok(zip_bytes)
}

pub fn late_invalid_markdown_keeps_zip_recoverable_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let assert Ok(zip_bytes) =
    transfer_test.fixture_zip([#("a.md", <<"# Keep":utf8>>), #("b.md", <<255>>)])
  let size = bit_array.byte_size(zip_bytes)
  let plan =
    stage.Plan(
      stage.Zip,
      stage.digest(zip_bytes),
      size,
      stage.Audience(2, None),
    )
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader(zip_bytes), allow)
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let assert Error(importer.InvalidText("b.md")) =
    importer.prepare(scope, upload, "", 4096, 4096, allow)
  let assert Ok(original) = stage.original(scope, upload, stage.Zip)
  assert original.read(0, original.size) == Ok(zip_bytes)
}

pub fn export_verifies_sources_before_exposing_archive_test() {
  let #(tree, storage) = mem_storage.new()
  let text = <<"# A\r\n":utf8, 0:size(8_400_000)>>
  let source =
    stage.Source(bit_array.byte_size(text), fn(offset, length) {
      assert length <= 1_048_576
      bit_array.slice(text, offset, length)
      |> result.replace_error(port.NotFound)
    })
  let assert Ok(finished) =
    archive.prepare(storage, "workspace.zip", fn(writer) {
      archive.add(writer, "笔记/a.md", stage.digest(text), source)
    })
  let assert Ok(zip) = zip.open_source(finished, transfer_test.fixture_limits)
  let assert Ok([manifest, document]) =
    zip.fold_entries(zip, [], fn(acc, _, entry) { Ok([entry, ..acc]) })
  assert document.name == "笔记/a.md"
  assert manifest.name == ".kozo-export.jsonl"
  let assert Ok(decoded) =
    zip.fold_entry(zip, document, source.size, <<>>, fn(acc, chunk) {
      Ok(bit_array.append(acc, chunk))
    })
  assert decoded == text
  let assert Error(archive.CollidingNames("Folder", "folder")) =
    archive.prepare(storage, "collision.zip", fn(writer) {
      use writer <- result.try(archive.add(
        writer,
        "Folder/a.md",
        stage.digest(text),
        source,
      ))
      archive.add(writer, "folder/b.md", stage.digest(text), source)
    })
  let missing = stage.Source(source.size, fn(_, _) { Error(port.NotFound) })
  let assert Error(archive.Missing("lost.md")) =
    archive.prepare(storage, "missing.zip", fn(writer) {
      archive.add(writer, "lost.md", stage.digest(text), missing)
    })
  assert storage.stat("collision.zip") == Error(port.NotFound)
  assert storage.stat("missing.zip") == Error(port.NotFound)
  assert mem_storage.temps(tree) == 0
}

pub fn authentic_mp3_and_m4a_support_private_range_reads_test() {
  let #(_, storage) = mem_storage.new()
  let examples = [
    #(fx.decode(fx.mp3_silence), "mp3", "audio/mpeg"),
    #(fx.decode(fx.m4a_silence), "m4a", "audio/mp4"),
  ]
  use #(bytes, ext, mime) <- list.each(examples)
  let assert Ok(upload) = asset.begin_at(storage, ".kozo/sync-media", 4096)
  let assert Ok(upload) = asset.feed(upload, bytes)
  let assert Ok(found) =
    asset.finish_as(upload, Some(stage.digest(bytes)), stage.payload_path)
  assert found.mime == mime && found.ext == ext
  let reply =
    asset.serve_published(
      storage,
      stage.payload_path(found.hash, found.ext),
      found.hash,
      found.ext,
      Some("bytes=7-48"),
      None,
    )
  assert reply.status == 206
  assert list.contains(reply.headers, #("cache-control", "no-store"))
  assert list.contains(reply.headers, #("content-type", mime))
  let assert asset.Stored(read:, size: 42) = reply.body
  let assert Ok(expected) = bit_array.slice(bytes, 7, 42)
  assert read(0, 42) == Ok(expected)
}

pub fn mp3_sniff_handles_a_large_id3_and_a_split_frame_header_test() {
  let #(tree, storage) = mem_storage.new()
  let mp3 = fx.decode(fx.mp3_silence)
  let assert Ok(old_start) = sniff.mp3_offset(mp3)
  let assert Ok(audio) =
    bit_array.slice(mp3, old_start, bit_array.byte_size(mp3) - old_start)
  // The synthetic tag places the original MPEG frames past the sniff prefix.
  let tagged = <<"ID3":utf8, 4, 0, 0, 0, 0, 32, 0, 0:size(32_768), audio:bits>>
  let assert Ok(first) = bit_array.slice(tagged, 0, 4108)
  let assert Ok(rest) =
    bit_array.slice(tagged, 4108, bit_array.byte_size(tagged) - 4108)
  let assert Ok(upload) =
    asset.begin_at(storage, "", bit_array.byte_size(tagged))
  let assert Ok(upload) = asset.feed(upload, first)
  let assert Ok(upload) = asset.feed(upload, rest)
  let assert Ok(found) =
    asset.finish_as(upload, Some(stage.digest(tagged)), stage.payload_path)
  assert found.mime == "audio/mpeg" && found.hash == stage.digest(tagged)
  let id3_only = <<"ID3":utf8, 4, 0, 0, 0, 0, 0, 0, "text":utf8>>
  let assert Ok(upload) =
    asset.begin_at(storage, "", bit_array.byte_size(id3_only))
  let assert Error(asset.Unsupported) = asset.feed(upload, id3_only)
  assert mem_storage.temps(tree) == 0
}

pub fn retries_after_unacknowledged_stage_records_keep_original_id_test() {
  let #(_, storage) = mem_storage.new()
  let reply_lost =
    port.Storage(..storage, publish: fn(key, expected, bytes) {
      use _ <- result.try(storage.publish(key, expected, bytes))
      Error(port.OutcomeUnknown("acknowledgement lost"))
    })
  let assert Ok(scope) = stage.make(reply_lost, "workspace", "author")
  let png = fx.decode(fx.png_37x21)
  let hash = stage.digest(png)
  let size = bit_array.byte_size(png)
  let plan = stage.Plan(stage.Asset, hash, size, stage.Audience(1, None))
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let assert Ok(stage.Status(next_offset:, ..)) =
    stage.put_part(scope, upload, 0, reader(png), allow)
  assert next_offset == size
  let assert Ok(sealed) = stage.seal(scope, upload, allow)
  assert stage.start(scope, upload, plan, size, allow) == Ok(sealed)
  let assert Ok(stored) = stage.resolve_asset(scope, upload, hash, "png")
  assert stored.hash == hash && stored.size == size
}

pub fn ordinary_import_warns_about_trash_and_recovery_keeps_it_deleted_test() {
  let #(_, storage) = mem_storage.new()
  let live = <<"# Live\r\n":utf8>>
  let media = fx.decode(fx.png_37x21)
  let media_hash = stage.digest(media)
  let media_path = asset.path_of(media_hash, "png")
  let deleted = <<
    "# Recovered later\r\n\r\n![Original](":utf8,
    media_path:utf8,
    ")\r\n":utf8,
  >>
  let assert Ok(file) =
    archive.prepare(storage, "workspace.zip", fn(writer) {
      use writer <- result.try(archive.add_directory(writer, "Empty"))
      use writer <- result.try(archive.add(
        writer,
        ".trash/deleted.md",
        stage.digest(deleted),
        bytes_source(deleted),
      ))
      use writer <- result.try(archive.add(
        writer,
        "Live.md",
        stage.digest(live),
        bytes_source(live),
      ))
      archive.add(writer, media_path, media_hash, bytes_source(media))
    })
  let assert Ok(bytes) = file.read(0, file.size)
  let assert Ok(scope) = stage.make(storage, "ws_recovery", "usr_author")
  let plan =
    stage.Plan(
      stage.Zip,
      stage.digest(bytes),
      file.size,
      stage.Audience(1, None),
    )
  let assert Ok(_) = stage.start(scope, upload, plan, file.size, allow)
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader(bytes), allow)
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let assert Ok(ordinary) =
    importer.prepare(scope, upload, "", 4096, 4096, allow)
  assert importer.warnings(ordinary) != []
  let assert Ok([
    importer.Markdown("Live.md", _, _),
    importer.Media(_, _, "png", _, _, _, _),
    importer.Folder("Empty"),
  ]) = importer.fold(ordinary, [], fn(acc, _, entry) { Ok([entry, ..acc]) })
  let assert Ok(recovery) =
    importer.prepare_recovery(scope, upload, "", 4096, 4096, allow)
  assert importer.warnings(recovery) == []
  let assert Ok([
    importer.Markdown("Live.md", _, _),
    importer.Trash(".trash/deleted.md", original, length),
    importer.Media(_, _, "png", _, _, _, _),
    importer.Folder("Empty"),
  ]) = importer.fold(recovery, [], fn(acc, _, entry) { Ok([entry, ..acc]) })
  assert importer.body(recovery, original, length) == Ok(deleted)
  assert importer.reference(ordinary) != importer.reference(recovery)
}

fn bytes_source(bytes: BitArray) -> stage.Source {
  stage.Source(bit_array.byte_size(bytes), fn(offset, length) {
    bit_array.slice(bytes, offset, length)
    |> result.replace_error(port.NotFound)
  })
}

pub fn revoking_authorization_cuts_off_the_fixed_media_stream_test() {
  let #(_, storage) = mem_storage.new()
  let bytes = fx.decode(fx.png_37x21)
  let hash = stage.digest(bytes)
  let at = stage.payload_path(hash, "png")
  let assert Ok(_) = storage.mkdir_p(path.split(at).0)
  let assert Ok(_) = storage.write_atomic(at, bytes)
  let marker = "authorized"
  let assert Ok(_) = storage.write_atomic(marker, <<>>)
  let original =
    port.Storage(..storage, read_range: fn(path, offset, size) {
      assert offset == 0
      storage.read_range(path, offset, size)
    })
  let reply = asset.serve_published(original, at, hash, "png", None, None)
  let approved =
    asset.with_authorized_read(reply, fn() {
      case storage.stat(marker) {
        Ok(_) -> Ok(Nil)
        Error(_) -> Error(port.PermissionDenied)
      }
    })
  let assert asset.Stored(read:, ..) = approved.body
  assert read(0, 1) == Ok(<<0x89>>)
  let assert Ok(_) = storage.delete(marker)
  assert read(1, 1) == Error(port.PermissionDenied)
}

pub fn a_kozo_archive_preserves_normalized_markdown_bytes_and_paths_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let png = fx.decode(fx.png_37x21)
  let hash = stage.digest(png)
  let canonical = asset.path_of(hash, "png")
  let raw = <<
    0xEF,
    0xBB,
    0xBF,
    "# 正文\r\n\r\n![原图](":utf8,
    canonical:utf8,
    "?v=1#t=2)\r\n":utf8,
  >>
  let source = fn(bytes) {
    stage.Source(bit_array.byte_size(bytes), fn(offset, length) {
      bit_array.slice(bytes, offset, length)
      |> result.replace_error(port.NotFound)
    })
  }
  let assert Ok(bundle) =
    archive.prepare(storage, "export.zip", fn(writer) {
      use writer <- result.try(archive.add_directory(writer, "notes/empty"))
      use writer <- result.try(archive.add_directory(writer, "assets"))
      use writer <- result.try(archive.add(
        writer,
        "notes/Exact.md",
        stage.digest(raw),
        source(raw),
      ))
      archive.add(writer, canonical, hash, source(png))
    })
  let assert Ok(zip_bytes) = bundle.read(0, bundle.size)
  let plan =
    stage.Plan(
      stage.Zip,
      stage.digest(zip_bytes),
      bundle.size,
      stage.Audience(2, None),
    )
  let assert Ok(_) = stage.start(scope, upload, plan, bundle.size, allow)
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader(zip_bytes), allow)
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let assert Ok(manifest) =
    importer.prepare(scope, upload, "export.zip", 8192, 65_536, allow)
  let assert Ok([
    importer.Markdown("notes/Exact.md", body_hash, body_size),
    importer.Media(asset_path, _, "png", "image/png", _, Some(37), Some(21)),
    importer.Folder("notes/empty"),
  ]) = importer.fold(manifest, [], fn(acc, _, item) { Ok([item, ..acc]) })
  assert asset_path == canonical
  assert importer.warnings(manifest) == []
  assert importer.body(manifest, body_hash, body_size) == Ok(raw)
}

pub fn a_device_backup_cannot_be_prepared_for_server_publication_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let assert Ok(bytes) =
    transfer_test.fixture_zip([
      #("source.md", <<"# Private copy":utf8>>),
      #("kozo-backup/records/private.json", <<"{}":utf8>>),
    ])
  let size = bit_array.byte_size(bytes)
  let plan =
    stage.Plan(stage.Zip, stage.digest(bytes), size, stage.Audience(2, None))
  let assert Ok(_) = stage.start(scope, upload, plan, size, allow)
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader(bytes), allow)
  let assert Ok(_) = stage.seal(scope, upload, allow)
  let assert Error(importer.PrivateBackup) =
    importer.prepare(scope, upload, "device.zip", 8192, 65_536, allow)
  let assert Error(importer.PrivateBackup) =
    importer.prepare_recovery(scope, upload, "device.zip", 8192, 65_536, allow)
  let assert Ok(original) = stage.original(scope, upload, stage.Zip)
  assert original.read(0, size) == Ok(bytes)
}

pub fn markdown_extension_mapping_keeps_bytes_and_reports_both_colliding_names_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let raw = <<"# 原稿\r\n":utf8>>
  let assert Ok(bytes) =
    transfer_test.fixture_zip([#("notes/原稿.markdown", raw)])
  stage_zip(scope, upload, bytes)
  let assert Ok(manifest) =
    importer.prepare(scope, upload, "archive.zip", 8192, 65_536, allow)
  let assert [_] = importer.warnings(manifest)
  let assert Ok([importer.Markdown("notes/原稿.md", hash, length)]) =
    importer.fold(manifest, [], fn(rows, _, item) { Ok([item, ..rows]) })
  assert importer.body(manifest, hash, length) == Ok(raw)

  let collision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  let assert Ok(bytes) =
    transfer_test.fixture_zip([
      #("notes/Test.markdown", raw),
      #("notes/test.md", raw),
    ])
  stage_zip(scope, collision, bytes)
  let assert Error(importer.DuplicatePath(names)) =
    importer.prepare(scope, collision, "archive.zip", 8192, 65_536, allow)
  assert string.contains(names, "notes/Test.markdown")
  assert string.contains(names, "notes/test.md")
  let assert Ok(source) = stage.original(scope, collision, stage.Zip)
  assert source.read(0, source.size) == Ok(bytes)
}

pub fn an_unrecognized_file_under_assets_prevents_preparing_the_batch_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let assert Ok(bytes) =
    transfer_test.fixture_zip([
      #("note.md", <<"# Note":utf8>>),
      #("assets/wrong.png", <<"Not an image":utf8>>),
    ])
  stage_zip(scope, upload, bytes)
  let assert Error(importer.UnsupportedMedia("assets/wrong.png")) =
    importer.prepare(scope, upload, "archive.zip", 8192, 65_536, allow)
  let assert Ok(source) = stage.original(scope, upload, stage.Zip)
  assert source.read(0, source.size) == Ok(bytes)
}

fn stage_zip(scope: stage.Scope, id: String, bytes: BitArray) -> Nil {
  let size = bit_array.byte_size(bytes)
  let plan =
    stage.Plan(stage.Zip, stage.digest(bytes), size, stage.Audience(2, None))
  let assert Ok(_) = stage.start(scope, id, plan, size, allow)
  put_zip_parts(scope, id, bytes, 0, size)
  let assert Ok(_) = stage.seal(scope, id, allow)
  Nil
}

fn put_zip_parts(
  scope: stage.Scope,
  id: String,
  bytes: BitArray,
  offset: Int,
  size: Int,
) -> Nil {
  case offset < size {
    True -> {
      let length = int.min(stage.part_bytes, size - offset)
      let assert Ok(part) = bit_array.slice(bytes, offset, length)
      let assert Ok(_) = stage.put_part(scope, id, offset, reader(part), allow)
      put_zip_parts(scope, id, bytes, offset + length, size)
    }
    False -> Nil
  }
}

pub fn import_checks_entry_count_and_unpack_budget_before_writing_test() {
  let #(tree, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let files =
    list.repeat(Nil, 10_001)
    |> list.index_map(fn(_, n) { #(int.to_string(n) <> ".md", <<>>) })
  let assert Ok(bytes) = transfer_test.fixture_zip(files)
  stage_zip(scope, upload, bytes)
  let before = mem_storage.writes(tree)
  assert importer.prepare(scope, upload, "archive.zip", 8192, 10_000_000, allow)
    == Error(importer.Archive(zip.TooLarge))
  assert mem_storage.writes(tree) == before

  let a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let raw = string.repeat("A paragraph. ", 80)
  let assert Ok(bytes) =
    transfer_test.fixture_zip([
      #("one.md", <<raw:utf8>>),
      #("two.md", <<raw:utf8>>),
    ])
  stage_zip(scope, a, bytes)
  let before = mem_storage.writes(tree)
  assert importer.prepare(scope, a, "archive.zip", 8192, 1800, allow)
    == Error(importer.Archive(zip.TooLarge))
  assert mem_storage.writes(tree) == before
}

pub fn temporary_sweep_respects_expiry_and_seals_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let expired = upload
  let sealed = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let fresh = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  let actor = stage.directory <> "/actors/" <> stage.digest(<<"author">>)
  let root = port.scoped(storage, "workspaces/workspace")
  let exports = stage.export_storage(scope)
  let raw = <<"# Note">>
  let hash = stage.digest(raw)
  let plan =
    stage.Plan(
      stage.Markdown,
      hash,
      bit_array.byte_size(raw),
      stage.Audience(1, None),
    )
  let staged = fn(id) {
    let assert Ok(_) = stage.start(scope, id, plan, 1000, allow)
    let assert Ok(_) = stage.put_part(scope, id, 0, reader(raw), allow)
    Nil
  }
  staged(expired)
  staged(sealed)
  let assert Ok(_) = stage.seal(scope, sealed, allow)
  let assert Ok(_) = exports.mkdir_p("commit")
  let assert Ok(_) = exports.write_atomic("commit/expired.zip", raw)
  let assert Ok(old) = exports.stat("commit/expired.zip")
  staged(fresh)
  let assert Ok(_) = exports.write_atomic("commit/fresh.zip", raw)

  assert temporary.sweep(storage, old.mtime_ms) == Ok(Nil)
  assert temporary.sweep(storage, old.mtime_ms) == Ok(Nil)
  assert stage.status(scope, expired) == Error(stage.Expired)
  assert stage.start(scope, expired, plan, 1000, allow) == Error(stage.Expired)
  assert stage.put_part(scope, expired, 0, reader(raw), allow)
    == Error(stage.Expired)
  assert stage.seal(scope, expired, allow) == Error(stage.Expired)
  assert root.stat(actor <> "/uploads/" <> expired <> "/slots/0")
    == Error(port.NotFound)
  assert root.stat(actor <> "/uploads/" <> expired <> "/parts/" <> hash)
    == Error(port.NotFound)
  assert root.stat(actor <> "/uploads/" <> expired <> "/plan")
    == Error(port.NotFound)
  assert root.read_all(actor <> "/uploads/" <> expired <> "/seal")
    == Ok(<<"!expired">>)
  let assert Ok(stage.Status(seal: Some(_), ..)) = stage.status(scope, sealed)
  let assert Ok(stage.Status(seal: None, ..)) = stage.status(scope, fresh)
  assert exports.stat("commit/expired.zip") == Error(port.NotFound)
  assert exports.read_all("commit/fresh.zip") == Ok(raw)
}

pub fn temporary_sweep_retries_a_failed_upload_and_keeps_sweeping_test() {
  let #(_, storage) = mem_storage.new()
  let assert Ok(scope) = stage.make(storage, "workspace", "author")
  let raw = <<"# Note">>
  let hash = stage.digest(raw)
  let plan =
    stage.Plan(
      stage.Markdown,
      hash,
      bit_array.byte_size(raw),
      stage.Audience(1, None),
    )
  let assert Ok(_) = stage.start(scope, upload, plan, 1000, allow)
  let assert Ok(_) = stage.put_part(scope, upload, 0, reader(raw), allow)
  let exports = stage.export_storage(scope)
  let assert Ok(_) = exports.mkdir_p("commit")
  let assert Ok(_) = exports.write_atomic("commit/expired.zip", raw)
  let assert Ok(old) = exports.stat("commit/expired.zip")
  let at =
    "workspaces/workspace/"
    <> stage.directory
    <> "/actors/"
    <> stage.digest(<<"author">>)
    <> "/uploads/"
    <> upload
  let faulty =
    port.Storage(..storage, delete: fn(key) {
      case key == at <> "/slots/0" {
        True -> Error(port.IoError("unavailable"))
        False -> storage.delete(key)
      }
    })
  assert temporary.sweep(faulty, old.mtime_ms) == Ok(Nil)
  assert exports.stat("commit/expired.zip") == Error(port.NotFound)
  let assert Ok(_) = storage.stat(at <> "/plan")
  assert stage.status(scope, upload) == Error(stage.Expired)
  assert temporary.sweep(storage, old.mtime_ms) == Ok(Nil)
  assert storage.stat(at <> "/plan") == Error(port.NotFound)
}

pub fn relinking_long_markdown_preserves_code_and_unmatched_punctuation_test() {
  let row = "`![quoted](pic.png)` [note ![alt](pic.png) \u{2022} "
  let original = string.repeat(row, 2400)
  let result =
    relink.relink_verified(
      original,
      "",
      dict.from_list([#("pic.png", "assets/fixture.png")]),
    )
  assert result
    == string.repeat(
      "`![quoted](pic.png)` [note ![alt](assets/fixture.png) \u{2022} ",
      2400,
    )
}
