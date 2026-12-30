//// Documents by path: listing, reading, the editing primitives, moves,
//// `.trash/` and search, over the in-memory storage.

import gleam/bit_array
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service.{type Workspace, Edit, Entry, Moved, Workspace}
import kozo/events/event.{type Event}
import kozo/mem_storage.{type Tree}
import kozo/storage/port

type World {
  World(
    tree: Tree,
    ws: Workspace,
    events: Subject(Event),
    moves: Subject(#(String, String)),
  )
}

const now = 1_796_627_045_123

/// A workspace on a fresh tree, with a fixed clock (2026-12-07T07:04:05.123Z).
fn world() -> World {
  let #(tree, storage) = mem_storage.new()
  let events = process.new_subject()
  let moves = process.new_subject()
  let ws =
    Workspace(
      key: "test-" <> int.to_string(unique()),
      storage:,
      notify: process.send(events, _),
      moved: fn(all) {
        list.each(all, process.send(moves, _))
        Ok(Nil)
      },
      now_ms: fn() { now },
      index: service.no_index,
    )
  World(tree:, ws:, events:, moves:)
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

fn drain(inbox: Subject(a)) -> List(a) {
  case process.receive(inbox, 0) {
    Ok(e) -> [e, ..drain(inbox)]
    Error(_) -> []
  }
}

fn file(w: World, at: String) -> String {
  let assert Ok(bytes) = w.ws.storage.read_all(at)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

pub fn slugs_are_file_names_in_any_script_test() {
  assert path.slugify("  Hello,  World! ") == "hello-world"
  assert path.slugify("晨间笔记: 第一篇") == "晨间笔记-第一篇"
  assert path.slugify("../../etc/passwd") == "etcpasswd"
  assert path.slugify("?!") == "untitled"
  assert path.slugify(".hidden.") == "hidden"
  assert path.clean_folder("/Notes//Daily Log/") == Ok("notes/daily-log")
  assert path.clean_folder("") == Ok("")
  let assert Error(_) = path.clean_folder("a/../b")
  let assert Error(_) = path.clean_folder(".trash")
  let assert Error(_) = path.clean_folder("assets/x")
  assert path.check_folder("/Inbox/Sub Folder/") == Ok("Inbox/Sub Folder")
  let assert Error(_) = path.check_folder("a/../b")
  let assert Error(_) = path.check_folder("assets")
  assert path.is_doc("notes/a.md") && path.is_doc("Inbox/My Note.MD")
  use bad <- list.each([
    ".trash/a.md", "assets/ab/x.md", "notes/a.txt", "../a.md", "a//b.md",
    "/etc/a.md", "notes/.hidden/a.md", "a\\b.md", "",
  ])
  let assert Error(_) = path.check(bad)
}

pub fn create_writes_a_readable_path_and_no_frontmatter_test() {
  let w = world()
  let assert Ok(doc) =
    service.create(w.ws, "Notes", "晨间笔记: 第一篇", "", None, [], "u1")
  assert doc.path == "notes/晨间笔记-第一篇.md"
  // No body given: the title becomes the heading.  Nothing else is written.
  assert file(w, doc.path) == "# 晨间笔记: 第一篇\n"
  assert doc.title == "晨间笔记: 第一篇" && doc.font == None && doc.tags == []
  // rev is the sha256 of the file, updated_at its mtime.
  assert doc.rev == service.rev_of(<<"# 晨间笔记: 第一篇\n":utf8>>)
  let assert Ok(stat) = w.ws.storage.stat(doc.path)
  assert doc.mtime_ms == stat.mtime_ms && doc.size == stat.size
  assert drain(w.events)
    == [
      event.DocChanged(doc.path, doc.rev, "u1", now),
      event.WorkspaceChanged("doc.created", "u1", now),
    ]
  // The same title again takes the next free name.
  let assert Ok(second) =
    service.create(w.ws, "notes", "晨间笔记: 第一篇", "body\n", None, [], "u1")
  assert second.path == "notes/晨间笔记-第一篇-2.md"
  assert file(w, second.path) == "body\n"
  // A frontmatter appears only for a font or tags.
  let assert Ok(styled) =
    service.create(
      w.ws,
      "",
      "Styled",
      "text\n",
      Some(markdown.Serif),
      ["日记", "b"],
      "u1",
    )
  assert file(w, "styled.md")
    == "---\nfont: serif\ntags: [日记, b]\n---\n\ntext\n"
  assert styled.font == Some(markdown.Serif) && styled.tags == ["日记", "b"]
  let assert Error(service.Invalid(_)) =
    service.create(w.ws, "", "t", "", None, ["a,b"], "u1")
  let assert Error(service.Invalid(_)) =
    service.create(w.ws, "../x", "t", "", None, [], "u1")
}

pub fn external_files_are_documents_and_reading_never_writes_test() {
  let w = world()
  mem_storage.plant(w.tree, "Inbox/My Note.md", "# From outside\n\nhello\n")
  mem_storage.plant(w.tree, "plain.md", "no heading\n")
  mem_storage.plant(
    w.tree,
    "tagged.md",
    "---\ntitle: Titled\nfont: mono\ntags: [x]\naliases: [kept]\n---\nbody\n",
  )
  mem_storage.plant(w.tree, "assets/ab/readme.md", "not a document\n")
  mem_storage.plant(w.tree, ".git/x.md", "not a document\n")
  mem_storage.plant(w.tree, ".trash/old.md", "not a document\n")
  mem_storage.plant(w.tree, "Inbox/data.txt", "not a document\n")
  let before = mem_storage.writes(w.tree)

  let assert Ok(#(folders, listed)) = service.scan_all(w.ws)
  assert list.map(folders, fn(f) { f.path }) == ["Inbox"]
  assert list.map(listed, fn(e) { e.path })
    == ["Inbox/My Note.md", "plain.md", "tagged.md"]
  let assert [Entry(path: "Inbox/My Note.md", size: 22, ..), ..] = listed
  let assert Ok(service.Page(docs: [only], ..)) =
    service.list_page(w.ws, folder: "Inbox", limit: None, cursor: None)
  assert only.path == "Inbox/My Note.md"
  let assert Ok(service.Page(docs: [], folders: [], ..)) =
    service.list_page(w.ws, folder: "nowhere", limit: None, cursor: None)
  let assert Error(service.Invalid(_)) =
    service.list_page(w.ws, folder: ".git", limit: None, cursor: None)

  let detailed = list.map(listed, service.summarize(w.ws, _))
  assert list.map(detailed, fn(s) { #(s.path, s.title, s.font, s.tags) })
    == [
      #("Inbox/My Note.md", "From outside", None, []),
      #("plain.md", "no heading", None, []),
      #("tagged.md", "Titled", Some(markdown.Mono), ["x"]),
    ]

  let assert Ok(doc) = service.get(w.ws, "Inbox/My Note.md")
  assert doc.content == "# From outside\n\nhello\n"
  assert doc.title == "From outside"
  assert doc.rev == service.rev_of(<<"# From outside\n\nhello\n":utf8>>)
  let assert Ok(_) = service.match(doc, "hello")
  let assert Error(service.NotFound) = service.get(w.ws, "missing.md")
  let assert Error(service.NotFound) = service.get(w.ws, "Inbox.md")
  let assert Error(service.Invalid(_)) = service.get(w.ws, ".trash/old.md")
  let assert Error(service.Invalid(_)) = service.get(w.ws, "../outside.md")
  let assert Error(service.Invalid(_)) = service.get(w.ws, "Inbox/data.txt")
  // Not one write so far.
  assert mem_storage.writes(w.tree) == before

  // Editing it changes the text and nothing else: no frontmatter is added.
  let assert Ok(edited) =
    service.edit(w.ws, "Inbox/My Note.md", [Edit("hello", "hi")], None, "agent")
  assert file(w, "Inbox/My Note.md") == "# From outside\n\nhi\n"
  assert edited.path == "Inbox/My Note.md"
}

pub fn a_long_file_is_summarised_from_its_start_test() {
  let w = world()
  // A multi-byte character sits across the 4 KiB cut.
  let body = string.repeat("字", 3000)
  mem_storage.plant(w.tree, "long.md", "# 长文\n\n" <> body <> "\n")
  let detailed = fn() {
    let assert Ok(#(_, entries)) = service.scan_all(w.ws)
    list.map(entries, service.summarize(w.ws, _))
  }
  let assert [summary] = detailed()
  assert summary.title == "长文" && summary.size > 9000
  // A file that is not text is listed by its name.
  let assert Ok(_) = w.ws.storage.write_atomic("bin.md", <<255, 254, 0>>)
  let assert [bin, _] = detailed()
  assert bin.title == "bin"
  let assert Error(service.NotText("bin.md")) = service.get(w.ws, "bin.md")
  let assert Error(service.NotText(_)) =
    service.edit(w.ws, "bin.md", [Edit("a", "b")], None, "u1")
  let assert Ok(long) = service.get(w.ws, "long.md")
  let assert Ok(hit) = service.match(long, "字字")
  assert hit.path == "long.md"
}

pub fn edit_needs_exactly_one_match_test() {
  let w = world()
  let assert Ok(doc) =
    service.create(
      w.ws,
      "",
      "T",
      "alpha beta\nalpha gamma\naaa\n",
      None,
      [],
      "u",
    )
  let _ = drain(w.events)
  let writes = mem_storage.writes(w.tree)
  let at = doc.path

  let assert Error(service.EditNoMatch(0, "delta")) =
    service.edit(w.ws, at, [Edit("delta", "x")], None, "u")
  let assert Error(service.EditAmbiguous(0, "alpha", 2)) =
    service.edit(w.ws, at, [Edit("alpha", "x")], None, "u")
  // Overlapping occurrences are occurrences.
  let assert Error(service.EditAmbiguous(0, "aa", 2)) =
    service.edit(w.ws, at, [Edit("aa", "x")], None, "u")
  let assert Error(service.EditEmpty(0)) =
    service.edit(w.ws, at, [Edit("", "x")], None, "u")
  let assert Error(service.Invalid(_)) = service.edit(w.ws, at, [], None, "u")
  // All or none: the second edit fails, so the first is not written either.
  let assert Error(service.EditNoMatch(1, "beta")) =
    service.edit(
      w.ws,
      at,
      [Edit("alpha beta", "one"), Edit("beta", "two")],
      None,
      "u",
    )
  assert file(w, at) == doc.content
  assert mem_storage.writes(w.tree) == writes
  assert drain(w.events) == []

  // In order, each against the result of the one before.
  let assert Ok(edited) =
    service.edit(
      w.ws,
      at,
      [Edit("alpha beta", "alpha"), Edit("alpha\n", "first\n"), Edit("aaa", "")],
      Some(doc.rev),
      "agent",
    )
  assert edited.content == "first\nalpha gamma\n\n"
  assert file(w, at) == edited.content
  assert edited.rev == service.rev_of(<<edited.content:utf8>>)
  assert drain(w.events) == [event.DocChanged(at, edited.rev, "agent", now)]
  // A stale base_rev conflicts and says what is there now.
  let assert Error(service.Conflict(rev, content)) =
    service.edit(w.ws, at, [Edit("first", "x")], Some(doc.rev), "u")
  assert rev == edited.rev && content == edited.content
  // An edit that changes nothing writes nothing.
  let writes = mem_storage.writes(w.tree)
  let assert Ok(same) =
    service.edit(w.ws, at, [Edit("first", "first")], None, "u")
  assert same.rev == edited.rev && mem_storage.writes(w.tree) == writes
  let assert Error(service.NotFound) =
    service.edit(w.ws, "nope.md", [Edit("a", "b")], None, "u")
}

pub fn write_needs_the_current_rev_test() {
  let w = world()
  let assert Ok(doc) = service.create(w.ws, "", "T", "v1\n", None, [], "u")
  let at = doc.path
  let assert Error(service.Conflict(rev, content)) =
    service.write(w.ws, at, "v2\n", None, "u")
  assert rev == doc.rev && content == "v1\n"
  let assert Error(service.Conflict(_, _)) =
    service.write(w.ws, at, "v2\n", Some("0000"), "u")
  assert file(w, at) == "v1\n"

  let assert Ok(v2) = service.write(w.ws, at, "v2\n", Some(doc.rev), "u")
  assert v2.content == "v2\n" && file(w, at) == "v2\n"
  // Someone changes the file outside Kozo: the rev the client holds is stale.
  mem_storage.plant(w.tree, at, "outside\n")
  let assert Error(service.Conflict(rev, content)) =
    service.write(w.ws, at, "mine\n", Some(v2.rev), "u")
  assert content == "outside\n" && rev == service.rev_of(<<"outside\n":utf8>>)
  assert file(w, at) == "outside\n"

  // A path that does not exist is created, and only without a base_rev.
  let _ = drain(w.events)
  let assert Error(service.NotFound) =
    service.write(w.ws, "new/Agent Note.md", "x\n", Some(doc.rev), "u")
  let assert Ok(made) =
    service.write(w.ws, "new/Agent Note.md", "x\n", None, "agent")
  assert made.path == "new/Agent Note.md" && file(w, made.path) == "x\n"
  assert drain(w.events)
    == [
      event.DocChanged(made.path, made.rev, "agent", now),
      event.WorkspaceChanged("doc.created", "agent", now),
    ]
  let assert Error(service.Invalid(_)) =
    service.write(w.ws, "assets/x.md", "x", None, "u")
  let assert Error(service.Invalid(_)) =
    service.write(w.ws, "notes/x.txt", "x", None, "u")
}

pub fn update_meta_touches_only_the_fields_given_test() {
  let w = world()
  mem_storage.plant(
    w.tree,
    "n.md",
    "---\naliases: [x]\ntitle: Old\n---\nbody\n",
  )
  let assert Ok(doc) =
    service.update_meta(w.ws, "n.md", Some("New"), None, Some(["a", "b"]), "u")
  assert doc.content
    == "---\naliases: [x]\ntitle: New\ntags: [a, b]\n---\nbody\n"
  assert doc.title == "New" && doc.tags == ["a", "b"]
  // The first font on a bare file writes a minimal frontmatter.
  mem_storage.plant(w.tree, "bare.md", "# Bare\n")
  let assert Ok(doc) =
    service.update_meta(w.ws, "bare.md", None, Some(markdown.Mono), None, "u")
  assert doc.content == "---\nfont: mono\n---\n\n# Bare\n"
  assert doc.title == "Bare" && doc.font == Some(markdown.Mono)
  let assert Error(service.Invalid(_)) =
    service.update_meta(w.ws, "bare.md", None, None, Some(["a]"]), "u")
}

pub fn move_keeps_the_bytes_and_tells_who_points_at_the_path_test() {
  let w = world()
  mem_storage.plant(w.tree, "Alpha.md", "a\n")
  mem_storage.plant(w.tree, "Archive/Alpha.md", "other\n")
  // Into an existing folder, named as it is, where the name is taken.
  let assert Ok(Moved("Alpha.md", "Archive/Alpha-2.md")) =
    service.move(w.ws, "Alpha.md", "Archive/", "u")
  assert file(w, "Archive/Alpha-2.md") == "a\n"
  let assert Error(port.NotFound) = w.ws.storage.stat("Alpha.md")
  assert drain(w.moves) == [#("Alpha.md", "Archive/Alpha-2.md")]
  assert drain(w.events)
    == [
      event.DocMoved(
        "Alpha.md",
        "Archive/Alpha-2.md",
        service.rev_of(<<"a\n":utf8>>),
        "u",
        now,
      ),
      event.WorkspaceChanged("doc.moved", "u", now),
    ]
  // Rename with a free-form name: slugified, same folder.
  let assert Ok(Moved(_, "Archive/new-name.md")) =
    service.move(w.ws, "Archive/Alpha-2.md", "Archive/ New Name?.md", "u")
  // Into a folder that does not exist yet: its name is slugified.
  let assert Ok(Moved(_, "new-place/new-name.md")) =
    service.move(w.ws, "Archive/new-name.md", "New Place/", "u")
  // To the root.
  let assert Ok(Moved(_, "new-name.md")) =
    service.move(w.ws, "new-place/new-name.md", "", "u")
  // To where it already is: nothing happens.
  let _ = drain(w.moves)
  let writes = mem_storage.writes(w.tree)
  let assert Ok(Moved("new-name.md", "new-name.md")) =
    service.move(w.ws, "new-name.md", "new name", "u")
  assert drain(w.moves) == [] && mem_storage.writes(w.tree) == writes

  let assert Error(service.Invalid(_)) =
    service.move(w.ws, "new-name.md", "../up/", "u")
  let assert Error(service.Invalid(_)) =
    service.move(w.ws, "new-name.md", ".trash/x", "u")
  let assert Error(service.Invalid(_)) =
    service.move(w.ws, "new-name.md", "assets/x", "u")
  let assert Error(service.NotFound) =
    service.move(w.ws, "missing.md", "x", "u")
}

pub fn delete_moves_to_trash_and_restore_brings_it_back_test() {
  let w = world()
  let assert Ok(doc) =
    service.create(w.ws, "notes", "Gone", "bye\n", None, [], "u")
  let _ = drain(w.events)
  let assert Ok(trashed) = service.delete(w.ws, doc.path, "u")
  assert trashed.name == "20261207T070405123Z-gone"
  assert trashed.original_path == Some("notes/gone.md")
  assert file(w, ".trash/20261207T070405123Z-gone.md") == "bye\n"
  let assert Error(port.NotFound) = w.ws.storage.stat("notes/gone.md")
  assert drain(w.events)
    == [
      event.DocDeleted("notes/gone.md", "u", now),
      event.WorkspaceChanged("doc.deleted", "u", now),
    ]
  let assert Ok(#(_, [])) = service.scan_all(w.ws)
  let assert Error(service.NotFound) = service.get(w.ws, doc.path)
  let assert Error(service.NotFound) = service.delete(w.ws, doc.path, "u")

  // A second document of the same name deleted in the same millisecond.
  let assert Ok(twin) =
    service.create(w.ws, "notes", "Gone", "twin\n", None, [], "u")
  let assert Ok(second) = service.delete(w.ws, twin.path, "u")
  assert second.name == "20261207T070405123Z-gone-2"
  let assert Ok(listed) = service.trash_list(w.ws)
  assert list.map(listed, fn(t) { #(t.name, t.original_path) })
    == [
      #("20261207T070405123Z-gone-2", Some("notes/gone.md")),
      #("20261207T070405123Z-gone", Some("notes/gone.md")),
    ]

  // The place is taken again: restore under the next free name, same bytes.
  let assert Ok(_) =
    service.create(w.ws, "notes", "Gone", "new\n", None, [], "u")
  let _ = drain(w.events)
  let assert Ok(back) = service.trash_restore(w.ws, trashed.name, "u")
  assert back.path == "notes/gone-2.md" && back.content == "bye\n"
  assert drain(w.events)
    == [
      event.DocChanged("notes/gone-2.md", back.rev, "u", now),
      event.WorkspaceChanged("doc.restored", "u", now),
    ]
  let assert Ok([_]) = service.trash_list(w.ws)
  let assert Error(service.NotFound) =
    service.trash_restore(w.ws, trashed.name, "u")
  let assert Error(service.Invalid(_)) =
    service.trash_restore(w.ws, "../x", "u")

  // Purge one, then all.
  let assert Error(service.NotFound) = service.trash_purge(w.ws, Some("nope"))
  let assert Ok(1) = service.trash_purge(w.ws, Some(second.name))
  let assert Ok(t) = service.delete(w.ws, back.path, "u")
  mem_storage.plant(w.tree, ".trash/20250101T000000000Z-manual.md", "m\n")
  let assert Ok(2) = service.trash_purge(w.ws, None)
  let assert Ok([]) = service.trash_list(w.ws)
  let assert Error(port.NotFound) =
    w.ws.storage.stat(".trash/" <> t.name <> ".path")
}

pub fn a_hand_trashed_file_restores_to_the_root_test() {
  let w = world()
  mem_storage.plant(w.tree, ".trash/20250101T000000000Z-my-note.md", "m\n")
  let assert Ok([t]) = service.trash_list(w.ws)
  assert t.original_path == None
  let assert Ok(doc) = service.trash_restore(w.ws, t.name, "u")
  assert doc.path == "my-note.md"
}

/// Where a query occurs in a document the index found (the index itself is
/// `index_test`): byte offsets, snippets, title matches.
pub fn match_finds_substrings_in_any_script_test() {
  let w = world()
  mem_storage.plant(w.tree, "zh.md", "# 晨间笔记\n\n今天天气很好，适合写作。\n第二行也提到写作。\n")
  mem_storage.plant(w.tree, "en.md", "# Writing\n\nThe Quick brown fox.\n")
  mem_storage.plant(w.tree, "other.md", "nothing relevant\n")
  let before = mem_storage.writes(w.tree)
  let matched = fn(at, q) {
    let assert Ok(doc) = service.get(w.ws, at)
    service.match(doc, q)
  }
  let assert Ok(hit) = matched("zh.md", "写作")
  assert hit.path == "zh.md" && hit.title == "晨间笔记"
  assert hit.count == 2
  // Byte offsets into the file.
  let source = file(w, "zh.md")
  assert list.map(hit.offsets, fn(at) { slice_bytes(source, at, 6) })
    == ["写作", "写作"]
  let assert Some(at) = hit.snippet_offset
  assert slice_bytes(hit.snippet, at, 6) == "写作"
  assert !string.contains(hit.snippet, "\n")
  assert string.contains(hit.snippet, "适合写作。")

  // ASCII letters match in either case; the title counts.
  let assert Ok(hit) = matched("en.md", "quick BROWN")
  assert hit.path == "en.md" && hit.count == 1
  mem_storage.plant(
    w.tree,
    "mentions.md",
    "# Notes\n\nabout writing, writing, writing\n",
  )
  let assert Ok(first) = matched("en.md", "writing")
  assert first.title_match
  let assert Ok(second) = matched("mentions.md", "writing")
  assert !second.title_match && second.count == 3
  let assert Error(_) = matched("other.md", "absent")
  assert mem_storage.writes(w.tree) == before + 1
  // A document the index matched by its words, not by the exact text.
  let hit =
    service.hit_of(
      "other.md",
      "Other",
      "nothing relevant\n",
      "relevant nothing",
    )
  assert hit.count == 0
    && hit.offsets == []
    && hit.snippet == "nothing relevant "

  // A snippet never cuts a character in half.
  let assert Ok(doc) =
    service.write(
      w.ws,
      "cut.md",
      "好，适合写诗。" <> string.repeat("字", 200),
      None,
      "u",
    )
  let assert Ok(hit) = service.match(doc, "写诗")
  let assert Ok(_) = bit_array.to_string(<<hit.snippet:utf8>>)
  assert string.starts_with(hit.snippet, "好，适合写诗。字")
}

/// Two edits at once both land: the second waits for the first.
pub fn concurrent_edits_do_not_lose_each_other_test() {
  let w = world()
  let items = [
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20,
  ]
  let body =
    list.map(items, fn(n) { "line-" <> int.to_string(n) <> ";\n" })
    |> string.concat
  let assert Ok(doc) = service.write(w.ws, "race.md", body, None, "u")
  let done = process.new_subject()
  list.each(items, fn(n) {
    process.spawn(fn() {
      let line = "line-" <> int.to_string(n) <> ";"
      let outcome =
        service.edit(
          w.ws,
          doc.path,
          [Edit(line, "done-" <> int.to_string(n) <> ";")],
          None,
          "u",
        )
      process.send(done, outcome)
    })
  })
  list.each(items, fn(_) {
    let assert Ok(Ok(_)) = process.receive(done, 5000)
  })
  let final = file(w, "race.md")
  assert !string.contains(final, "line-")
  assert list.length(string.split(final, "done-")) == 21
}

fn expected_hex8(path_str: String, rev: String) -> String {
  service.rev_of(<<path_str:utf8, ":", rev:utf8>>) |> string.slice(0, 8)
}

pub fn write_auto_rename_atomic_conflict_collision_and_opt_out_test() {
  let w = world()
  // 1. auto_rename=True atomically saves + renames to <slug>-<8hex>.md in same folder,
  //    notifies share follow & DocMoved + DocChanged.
  let assert Ok(orig) =
    service.write(w.ws, "notes/old.md", "# Old Title\n\nBody.\n", None, "u")
  let tag1 = expected_hex8("notes/old.md", orig.rev)
  let dest1 = "notes/new-title-" <> tag1 <> ".md"
  let _ = drain(w.events)
  let _ = drain(w.moves)
  let assert Ok(renamed) =
    service.write_with(
      w.ws,
      path: "notes/old.md",
      content: "# New Title\n\nBody updated.\n",
      base_rev: Some(orig.rev),
      auto_rename: True,
      actor: "u",
    )
  assert renamed.path == dest1
  assert file(w, dest1) == "# New Title\n\nBody updated.\n"
  let assert Error(port.NotFound) = w.ws.storage.stat("notes/old.md")
  assert drain(w.moves) == [#("notes/old.md", dest1)]
  let evs = drain(w.events)
  assert list.any(evs, fn(ev) {
    case ev {
      event.DocMoved(from: "notes/old.md", to:, ..) if to == dest1 -> True
      _ -> False
    }
  })
  assert list.any(evs, fn(ev) {
    case ev {
      event.DocChanged(path:, rev:, ..) if path == dest1 && rev == renamed.rev ->
        True
      _ -> False
    }
  })

  // 1b. Second title change on the same doc REUSES the same 8-hex tag (never stacks suffixes).
  let dest1b = "notes/second-title-" <> tag1 <> ".md"
  let assert Ok(renamed2) =
    service.write_with(
      w.ws,
      path: dest1,
      content: "# Second Title\n\nBody updated.\n",
      base_rev: Some(renamed.rev),
      auto_rename: True,
      actor: "u",
    )
  assert renamed2.path == dest1b
  assert file(w, dest1b) == "# Second Title\n\nBody updated.\n"
  let assert Error(port.NotFound) = w.ws.storage.stat(dest1)
  assert drain(w.moves) == [#(dest1, dest1b)]

  // 1c. Body-only save on a tagged doc with auto_rename=True stays at the same path (zero DocMoved).
  let _ = drain(w.events)
  let _ = drain(w.moves)
  let assert Ok(same_tagged) =
    service.write_with(
      w.ws,
      path: dest1b,
      content: "# Second Title\n\nBody edited only.\n",
      base_rev: Some(renamed2.rev),
      auto_rename: True,
      actor: "u",
    )
  assert same_tagged.path == dest1b
  assert drain(w.moves) == []
  assert !list.any(drain(w.events), fn(ev) {
    case ev {
      event.DocMoved(..) -> True
      _ -> False
    }
  })

  // 1d. Body-only save on an unsuffixed matching doc (notes/paper-and-ink.md with # Paper and Ink)
  //     with auto_rename=True stays at notes/paper-and-ink.md (zero DocMoved / zero gratuitous suffix).
  let assert Ok(matching) =
    service.write(
      w.ws,
      "notes/paper-and-ink.md",
      "# Paper and Ink\n\nOriginal.\n",
      None,
      "u",
    )
  let _ = drain(w.events)
  let _ = drain(w.moves)
  let assert Ok(same_matching) =
    service.write_with(
      w.ws,
      path: "notes/paper-and-ink.md",
      content: "# Paper and Ink\n\nEdited body.\n",
      base_rev: Some(matching.rev),
      auto_rename: True,
      actor: "u",
    )
  assert same_matching.path == "notes/paper-and-ink.md"
  assert file(w, "notes/paper-and-ink.md")
    == "# Paper and Ink\n\nEdited body.\n"
  assert drain(w.moves) == []
  assert !list.any(drain(w.events), fn(ev) {
    case ev {
      event.DocMoved(..) -> True
      _ -> False
    }
  })

  // 2. Stale base_rev with auto_rename=True returns Conflict and NEVER moves the file.
  let assert Error(service.Conflict(cur_rev, _)) =
    service.write_with(
      w.ws,
      path: dest1b,
      content: "# Hijacked\n\nStale.\n",
      base_rev: Some("stale-rev"),
      auto_rename: True,
      actor: "u",
    )
  assert cur_rev == same_tagged.rev
  assert file(w, dest1b) == "# Second Title\n\nBody edited only.\n"
  assert drain(w.moves) == []

  // 3. Another doc renamed to the exact same title gets its own distinct 8-hex tag (zero collision).
  let assert Ok(other) =
    service.write(w.ws, "notes/other.md", "# Other\n\nMine.\n", None, "u")
  let tag2 = expected_hex8("notes/other.md", other.rev)
  assert tag2 != tag1
  let dest2 = "notes/second-title-" <> tag2 <> ".md"
  let assert Ok(collided) =
    service.write_with(
      w.ws,
      path: "notes/other.md",
      content: "# Second Title\n\nMine.\n",
      base_rev: Some(other.rev),
      auto_rename: True,
      actor: "u",
    )
  assert collided.path == dest2
  assert file(w, dest2) == "# Second Title\n\nMine.\n"
  assert file(w, dest1b) == "# Second Title\n\nBody edited only.\n"
  let assert Error(port.NotFound) = w.ws.storage.stat("notes/other.md")

  // 4. Empty title with auto_rename=True keeps original path.
  let assert Ok(kept) =
    service.write_with(
      w.ws,
      path: dest2,
      content: "---\n",
      base_rev: Some(collided.rev),
      auto_rename: True,
      actor: "u",
    )
  assert kept.path == dest2
  assert file(w, dest2) == "---\n"

  // 5. auto_rename=False preserves custom filename even when title changes.
  let assert Ok(custom) =
    service.write(w.ws, "notes/custom-name.md", "# First\n\nBody.\n", None, "u")
  let assert Ok(still_custom) =
    service.write_with(
      w.ws,
      path: "notes/custom-name.md",
      content: "# Completely Different\n\nBody.\n",
      base_rev: Some(custom.rev),
      auto_rename: False,
      actor: "u",
    )
  assert still_custom.path == "notes/custom-name.md"
  assert file(w, "notes/custom-name.md") == "# Completely Different\n\nBody.\n"
}

pub fn write_auto_rename_stat_error_and_delete_failure_modes_test() {
  // 1. Non-NotFound stat error on target must propagate and NEVER overwrite.
  let w1 = world()
  let assert Ok(src) =
    service.write(w1.ws, "notes/old.md", "# Old\n\nBody.\n", None, "u")
  let target1 =
    "notes/target-" <> expected_hex8("notes/old.md", src.rev) <> ".md"
  let base_storage = w1.ws.storage
  let flaky_stat =
    port.Storage(..base_storage, stat: fn(p) {
      case p == target1 {
        True -> Error(port.IoError("transient S3 HEAD error"))
        False -> base_storage.stat(p)
      }
    })
  let ws_stat_err = Workspace(..w1.ws, storage: flaky_stat)
  let assert Error(service.Storage(port.IoError(_))) =
    service.write_with(
      ws_stat_err,
      path: "notes/old.md",
      content: "# Target\n\nNew.\n",
      base_rev: Some(src.rev),
      auto_rename: True,
      actor: "u",
    )
  let assert Error(port.NotFound) = w1.ws.storage.stat(target1)
  assert file(w1, "notes/old.md") == "# Old\n\nBody.\n"

  // 2. Delete fails BEFORE deleting source -> keeps dest (no delete(dest)),
  //    retry on healthy storage computes the EXACT SAME <slug>-<8hex>.md,
  //    idempotently overwrites and deletes source -> ONLY 1 file left, zero duplicates.
  let w2 = world()
  let assert Ok(src2) =
    service.write(w2.ws, "notes/old.md", "# Old\n\nBody.\n", None, "u")
  let dest2 = "notes/beta-" <> expected_hex8("notes/old.md", src2.rev) <> ".md"
  let _ = drain(w2.moves)
  let base2 = w2.ws.storage
  let fail_before_del =
    port.Storage(..base2, delete: fn(p) {
      case p == "notes/old.md" {
        True -> Error(port.IoError("transient delete error"))
        False -> base2.delete(p)
      }
    })
  let ws_fail_before = Workspace(..w2.ws, storage: fail_before_del)
  let assert Error(service.Storage(port.IoError(_))) =
    service.write_with(
      ws_fail_before,
      path: "notes/old.md",
      content: "# Beta\n\nUpdated.\n",
      base_rev: Some(src2.rev),
      auto_rename: True,
      actor: "u",
    )
  assert file(w2, "notes/old.md") == "# Old\n\nBody.\n"
  assert file(w2, dest2) == "# Beta\n\nUpdated.\n"
  // The document is at `dest2`, so what points at it is told already.
  assert drain(w2.moves) == [#("notes/old.md", dest2)]
  // Retry on healthy storage lands on the EXACT same dest2 with zero duplicate files.
  let assert Ok(retried) =
    service.write_with(
      w2.ws,
      path: "notes/old.md",
      content: "# Beta\n\nUpdated.\n",
      base_rev: Some(src2.rev),
      auto_rename: True,
      actor: "u",
    )
  assert retried.path == dest2
  assert file(w2, dest2) == "# Beta\n\nUpdated.\n"
  let assert Error(port.NotFound) = w2.ws.storage.stat("notes/old.md")
  let assert Ok(entries) = w2.ws.storage.list("notes")
  assert list.map(entries, fn(e) { e.path }) == [dest2]
  assert drain(w2.moves) == [#("notes/old.md", dest2)]

  // 3. Delete actually removes source, THEN returns IoError timeout -> stat confirms source gone,
  //    keeps dest, migrates shares (ws.moved), and returns Ok(doc).
  let w3 = world()
  let assert Ok(src3) =
    service.write(w3.ws, "notes/old.md", "# Old\n\nBody.\n", None, "u")
  let dest3 = "notes/beta-" <> expected_hex8("notes/old.md", src3.rev) <> ".md"
  let _ = drain(w3.moves)
  let base3 = w3.ws.storage
  let delete_then_timeout =
    port.Storage(..base3, delete: fn(p) {
      case p == "notes/old.md" {
        True -> {
          let _ = base3.delete(p)
          Error(port.IoError("S3 DELETE timeout after removal"))
        }
        False -> base3.delete(p)
      }
    })
  let ws_del_timeout = Workspace(..w3.ws, storage: delete_then_timeout)
  let assert Ok(recovered_doc) =
    service.write_with(
      ws_del_timeout,
      path: "notes/old.md",
      content: "# Beta\n\nUpdated.\n",
      base_rev: Some(src3.rev),
      auto_rename: True,
      actor: "u",
    )
  assert recovered_doc.path == dest3
  assert file(w3, dest3) == "# Beta\n\nUpdated.\n"
  let assert Error(port.NotFound) = w3.ws.storage.stat("notes/old.md")
  assert drain(w3.moves) == [#("notes/old.md", dest3)]

  // 4. Delete returns NotFound -> returns Error(NotFound) and keeps dest (never deletes dest).
  let w4 = world()
  let assert Ok(src4) =
    service.write(w4.ws, "notes/old.md", "# Old\n\nBody.\n", None, "u")
  let dest4 = "notes/beta-" <> expected_hex8("notes/old.md", src4.rev) <> ".md"
  let _ = drain(w4.moves)
  let base4 = w4.ws.storage
  let delete_not_found =
    port.Storage(..base4, delete: fn(p) {
      case p == "notes/old.md" {
        True -> Error(port.NotFound)
        False -> base4.delete(p)
      }
    })
  let ws_del_nf = Workspace(..w4.ws, storage: delete_not_found)
  let assert Error(service.NotFound) =
    service.write_with(
      ws_del_nf,
      path: "notes/old.md",
      content: "# Beta\n\nUpdated.\n",
      base_rev: Some(src4.rev),
      auto_rename: True,
      actor: "u",
    )
  assert file(w4, dest4) == "# Beta\n\nUpdated.\n"
  // The shares went with it before the delete.
  assert drain(w4.moves) == [#("notes/old.md", dest4)]
}

pub fn write_auto_rename_multi_replica_same_title_race_test() {
  // Two independent replicas (distinct Workspace keys bypassing single-node lock)
  // sharing the same Storage concurrently rename doc A and doc B to "# Same Title".
  let #(tree, storage) = mem_storage.new()
  let moves_a = process.new_subject()
  let moves_b = process.new_subject()
  let ws_a =
    Workspace(
      key: "replica-a-" <> int.to_string(unique()),
      storage:,
      notify: fn(_) { Nil },
      moved: fn(all) {
        list.each(all, process.send(moves_a, _))
        Ok(Nil)
      },
      now_ms: fn() { now },
      index: service.no_index,
    )
  let ws_b =
    Workspace(
      key: "replica-b-" <> int.to_string(unique()),
      storage:,
      notify: fn(_) { Nil },
      moved: fn(all) {
        list.each(all, process.send(moves_b, _))
        Ok(Nil)
      },
      now_ms: fn() { now },
      index: service.no_index,
    )
  let assert Ok(doc_a) =
    service.write(ws_a, "notes/a.md", "# Doc A\n\nAlpha body.\n", None, "u")
  let assert Ok(doc_b) =
    service.write(ws_b, "notes/b.md", "# Doc B\n\nBeta body.\n", None, "u")
  let dest_a =
    "notes/same-title-" <> expected_hex8("notes/a.md", doc_a.rev) <> ".md"
  let dest_b =
    "notes/same-title-" <> expected_hex8("notes/b.md", doc_b.rev) <> ".md"
  assert dest_a != dest_b
  let _ = drain(moves_a)
  let _ = drain(moves_b)

  let results = process.new_subject()
  let _ =
    process.spawn(fn() {
      let r =
        service.write_with(
          ws_a,
          path: "notes/a.md",
          content: "# Same Title\n\nAlpha body.\n",
          base_rev: Some(doc_a.rev),
          auto_rename: True,
          actor: "u",
        )
      process.send(results, #("a", r))
    })
  let _ =
    process.spawn(fn() {
      let r =
        service.write_with(
          ws_b,
          path: "notes/b.md",
          content: "# Same Title\n\nBeta body.\n",
          base_rev: Some(doc_b.rev),
          auto_rename: True,
          actor: "u",
        )
      process.send(results, #("b", r))
    })

  let assert Ok(#(k1, Ok(res1))) = process.receive(results, 5000)
  let assert Ok(#(k2, Ok(res2))) = process.receive(results, 5000)
  assert k1 != k2
  let paths = list.sort([res1.path, res2.path], string.compare)
  assert paths == list.sort([dest_a, dest_b], string.compare)
  // Both bodies survive intact, zero overwrite, both old paths removed.
  let assert Ok(raw_a) = storage.read_all(dest_a)
  let assert Ok(raw_b) = storage.read_all(dest_b)
  assert raw_a == <<"# Same Title\n\nAlpha body.\n":utf8>>
  assert raw_b == <<"# Same Title\n\nBeta body.\n":utf8>>
  let assert Error(port.NotFound) = storage.stat("notes/a.md")
  let assert Error(port.NotFound) = storage.stat("notes/b.md")
  let all_moves = list.append(drain(moves_a), drain(moves_b))
  assert list.length(all_moves) == 2
  assert list.sort(list.map(all_moves, fn(m) { m.0 }), string.compare)
    == ["notes/a.md", "notes/b.md"]
  assert list.sort(list.map(all_moves, fn(m) { m.1 }), string.compare)
    == list.sort([dest_a, dest_b], string.compare)
  let _ = tree
}

@external(erlang, "binary", "part")
fn slice_bytes(text: String, at: Int, length: Int) -> String
