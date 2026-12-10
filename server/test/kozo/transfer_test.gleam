//// Markdown and ZIP import and export.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import kozo/doc/service.{type Workspace}
import kozo/media/asset
import kozo/media/transfer
import kozo/media/zip
import kozo/media_fixtures as fx
import kozo/mem_storage.{type Tree}

fn world() -> #(Tree, Workspace) {
  let #(tree, storage) = mem_storage.new()
  #(
    tree,
    service.workspace(
      "transfer-" <> int.to_string(unique()),
      storage,
      fn(_) { Nil },
      fn(_) { Nil },
    ),
  )
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

fn text(tree: Tree, at: String) -> String {
  let assert Ok(bytes) = mem_storage.storage(tree).read_all(at)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

/// An archive with a local header and a directory entry written by hand, so a
/// name or a size can be anything.
fn stored_zip(name: String, body: BitArray, claimed_size: Int) -> BitArray {
  let name_size = bit_array.byte_size(<<name:utf8>>)
  let size = bit_array.byte_size(body)
  let crc = crc32(body)
  let local = <<
    0x04034b50:little-size(32), 20:little-size(16), 0x0800:little-size(16),
    0:little-size(16), 0:size(32), crc:little-size(32), size:little-size(32),
    claimed_size:little-size(32), name_size:little-size(16), 0:size(16),
    name:utf8, body:bits,
  >>
  let central = <<
    0x02014b50:little-size(32), 20:little-size(16), 20:little-size(16),
    0x0800:little-size(16), 0:little-size(16), 0:size(32), crc:little-size(32),
    size:little-size(32), claimed_size:little-size(32),
    name_size:little-size(16), 0:size(16), 0:size(16), 0:size(16), 0:size(16),
    0:size(32), 0:little-size(32), name:utf8,
  >>
  <<
    local:bits,
    central:bits,
    0x06054b50:little-size(32),
    0:size(32),
    1:little-size(16),
    1:little-size(16),
    { bit_array.byte_size(central) }:little-size(32),
    { bit_array.byte_size(local) }:little-size(32),
    0:size(16),
  >>
}

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

pub fn zip_round_trips_names_in_any_script_test() {
  let files = [
    #("笔记/晨间.md", <<"# 晨间\n":utf8>>),
    #("assets/x.bin", <<0:size(80_000)>>),
    #("empty.md", <<>>),
  ]
  let assert Ok(archive) = zip.create(files)
  // Deflated: ten thousand zero bytes take far less.
  assert bit_array.byte_size(archive) < 2000
  assert zip.read(archive, zip.default_limits) == Ok(files)
  assert zip.read(stored_zip("a.md", <<"hi":utf8>>, 2), zip.default_limits)
    == Ok([#("a.md", <<"hi":utf8>>)])
}

pub fn zip_refuses_paths_that_leave_the_archive_test() {
  assert zip.is_safe("notes/a.md") && zip.is_safe("a..b/c.md")
  use name <- list.each([
    "../evil.md", "notes/../../evil.md", "/etc/passwd", "C:/Windows/x.md",
    "a\\..\\b.md", "..",
  ])
  assert !zip.is_safe(name)
  assert zip.read(stored_zip(name, <<"x":utf8>>, 1), zip.default_limits)
    == Error(zip.UnsafePath(name))
  // And nothing of such an archive is imported.
  let #(tree, ws) = world()
  let writes = mem_storage.writes(tree)
  let assert Error(transfer.Zip(zip.UnsafePath(_))) =
    transfer.import_zip(
      ws,
      "",
      stored_zip(name, <<"# x\n":utf8>>, 4),
      zip.default_limits,
      "u",
    )
  assert mem_storage.writes(tree) == writes
}

pub fn zip_stops_at_its_limits_test() {
  let limits = zip.Limits(max_entries: 2, max_total_bytes: 1000)
  // Honest and too large: refused from the directory alone.
  let assert Ok(big) = zip.create([#("a.bin", <<0:size(16_000)>>)])
  assert zip.read(big, limits) == Error(zip.TooLarge)
  // A member that claims 10 bytes and inflates to 2000: stopped while inflating.
  let assert Ok(honest) = zip.create([#("a.bin", <<0:size(16_000)>>)])
  assert zip.read(lie_about_size(honest, 2000, 10), limits)
    == Error(zip.TooLarge)
  // Two members that fit one by one but not together.
  let assert Ok(two) =
    zip.create([#("a", <<0:size(4800)>>), #("b", <<0:size(4800)>>)])
  assert zip.read(lie_about_size(lie_about_size(two, 600, 1), 600, 1), limits)
    == Error(zip.TooLarge)
  let assert Ok(three) = zip.create([#("a", <<>>), #("b", <<>>), #("c", <<>>)])
  assert zip.read(three, limits) == Error(zip.TooLarge)
  let assert Error(zip.NotZip(_)) =
    zip.read(<<"not a zip at all":utf8>>, limits)
  let assert Error(zip.NotZip(_)) = zip.read(<<>>, limits)
  // A flipped byte in the data fails the checksum.
  let assert Error(zip.Damaged("a.md")) =
    zip.read(stored_zip("a.md", <<"hi":utf8>>, 2) |> flip(34), limits)
}

/// Replace the first little-endian 32-bit `size` in the archive's directory
/// (after the last local header) with `claimed`.
@external(erlang, "kozo_media_test_ffi", "lie_about_size")
fn lie_about_size(archive: BitArray, size: Int, claimed: Int) -> BitArray

@external(erlang, "kozo_media_test_ffi", "flip")
fn flip(bytes: BitArray, at: Int) -> BitArray

pub fn importing_a_markdown_file_test() {
  let #(tree, ws) = world()
  let assert Ok(done) =
    transfer.import_markdown(
      ws,
      "Inbox",
      "My Note.md",
      <<0xEF, 0xBB, 0xBF, "# 标题\n\nbody\n":utf8>>,
      "u",
    )
  let assert ["inbox/my-note.md" as at] = done.docs
  let assert Ok(doc) = service.get(ws, at)
  assert doc.title == "标题"
  // The file is what was sent, without the byte order mark.
  assert text(tree, doc.path) == "# 标题\n\nbody\n"
  let assert Error(transfer.NotText("x.md")) =
    transfer.import_markdown(ws, "", "x.md", <<255, 0, 255>>, "u")
}

pub fn importing_a_zip_stores_media_and_rewrites_links_test() {
  let #(tree, ws) = world()
  let png = fx.decode(fx.png_37x21)
  let gif = fx.decode(fx.gif_5x9)
  let video = <<24:size(32), "ftypisom":utf8, 512:size(32), "isomiso2":utf8>>
  let png_at = asset.path_of(service.rev_of(png), "png")
  let gif_at = asset.path_of(service.rev_of(gif), "gif")
  let video_at = asset.path_of(service.rev_of(video), "mp4")
  let note =
    "# Trip\n\n![cover](images/cover.PNG \"The cover\")\n\nInline ![a](./images/cover.PNG) and ![b](../shared/anim%20one.gif).\n\n![](clip.bin)\n\n![remote](https://example.com/x.png) ![gone](missing.png) ![doc](paper.pdf)\n\n```md\n![in code](images/cover.PNG)\n```\n"
  let assert Ok(archive) =
    zip.create([
      #("Export/Notes/Trip Report.md", <<note:utf8>>),
      #("Export/Notes/images/cover.PNG", png),
      #("Export/shared/anim one.gif", gif),
      #("Export/Notes/clip.bin", video),
      #("Export/Notes/paper.pdf", <<"%PDF-1.7":utf8>>),
      #("Export/Notes/Second.markdown", <<
        "---\nid: KEEPME\n---\nroot-relative ![x](shared/anim%20one.gif)\n":utf8,
      >>),
      #("Export/__MACOSX/Notes/._Trip Report.md", <<0, 1, 2>>),
      #("Export/.obsidian/config.md", <<"hidden":utf8>>),
      #("Export/Notes/binary.md", <<255, 254>>),
    ])
  let assert Ok(done) =
    transfer.import_zip(ws, "Imported", archive, zip.default_limits, "u")

  // The common top folder is dropped, the rest kept, names slugified.
  assert done.docs
    == ["imported/notes/trip-report.md", "imported/notes/second.md"]
  assert done.assets == 3
  assert done.warnings
    == [
      "Notes/paper.pdf: not a supported image or video, link left as it was",
      "Notes/binary.md: not UTF-8 text, skipped",
    ]
  let trip = text(tree, "imported/notes/trip-report.md")
  assert trip
    == "# Trip\n\n![cover]("
    <> png_at
    <> " \"The cover\")\n\nInline ![a]("
    <> png_at
    <> ") and ![b]("
    <> gif_at
    <> ").\n\n![]("
    <> video_at
    <> ")\n\n![remote](https://example.com/x.png) ![gone](missing.png) ![doc](paper.pdf)\n\n```md\n![in code](images/cover.PNG)\n```\n"
  // The media is there under its hash, with the extension of its content.
  let storage = mem_storage.storage(tree)
  assert storage.read_all(png_at) == Ok(png)
  assert storage.read_all(gif_at) == Ok(gif)
  assert storage.read_all(video_at) == Ok(video)
  let assert [Ok(trip_meta), Ok(second_meta)] =
    list.map(done.docs, service.get(ws, _))
  assert list.map(second_meta.assets, fn(a) { a.0 }) == [service.rev_of(gif)]
  assert list.length(trip_meta.assets) == 3
  // A frontmatter comes through untouched, and the same archive again
  // takes new names.
  assert text(tree, "imported/notes/second.md")
    == "---\nid: KEEPME\n---\nroot-relative ![x](" <> gif_at <> ")\n"
  let assert Ok(again) =
    transfer.import_zip(ws, "Imported", archive, zip.default_limits, "u")
  assert again.docs
    == ["imported/notes/trip-report-2.md", "imported/notes/second-2.md"]
  assert mem_storage.temps(tree) == 0

  let assert Ok(no_docs) = zip.create([#("a.png", png)])
  let assert Error(transfer.NoDocuments) =
    transfer.import_zip(ws, "", no_docs, zip.default_limits, "u")
}

pub fn exports_round_trip_through_import_test() {
  let #(tree, ws) = world()
  let png = fx.decode(fx.png_37x21)
  let assert Ok(a) = asset.put(mem_storage.storage(tree), png)
  let assert Ok(orphan) =
    asset.put(mem_storage.storage(tree), fx.decode(fx.gif_5x9))
  let assert Ok(doc) =
    service.create(
      ws,
      "notes",
      "带图",
      asset.markdown(a, "图") <> "\n",
      None,
      [],
      "u",
    )
  let assert Ok(plain) =
    service.create(ws, "", "Plain", "text\n", None, [], "u")
  let assert Ok(trashed) =
    service.create(ws, "", "Trashed", "t\n", None, [], "u")
  let assert Ok(_) = service.delete(ws, trashed.path, "u")

  let assert Ok(md) = transfer.export_markdown(ws, doc.path)
  assert md.name == "带图.md" && md.bytes == <<doc.content:utf8>>
  assert md.content_type == "text/markdown; charset=utf-8"

  let assert Ok(one) = transfer.export_doc_zip(ws, doc.path)
  assert one.name == "带图.zip" && one.content_type == "application/zip"
  assert zip.read(one.bytes, zip.default_limits)
    == Ok([
      #("带图.md", <<doc.content:utf8>>),
      #(asset.path_of(a.hash, "png"), png),
    ])

  let assert Ok(all) = transfer.export_workspace_zip(ws)
  let assert Ok(files) = zip.read(all.bytes, zip.default_limits)
  // Documents at their paths and the assets they use: no trash, no orphans.
  assert list.map(files, fn(f) { f.0 })
    == ["notes/带图.md", "plain.md", asset.path_of(a.hash, "png")]
  assert !list.any(files, fn(f) { string.contains(f.0, orphan.hash) })

  // Into an empty workspace: the same documents, ids, links and media.
  let #(tree2, ws2) = world()
  let assert Ok(done) =
    transfer.import_zip(ws2, "", all.bytes, zip.default_limits, "u")
  assert list.map(done.docs, fn(at) {
      let assert Ok(d) = service.get(ws2, at)
      #(d.path, d.rev)
    })
    == [#("notes/带图.md", doc.rev), #("plain.md", plain.rev)]
  assert done.assets == 1 && done.warnings == []
  assert text(tree2, "notes/带图.md") == doc.content
  assert mem_storage.storage(tree2).read_all(asset.path_of(a.hash, "png"))
    == Ok(png)
}
