//// Document operations against a published view and read-only legacy input.

import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/published
import kozo/doc/service.{Edit}
import kozo/mem_storage
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/model as account
import kozo/sync/engine
import kozo/sync/model
import kozo/sync/state

pub const ws_id = "ws_TEST"

pub const workspace_root = model.Target("", 0)

pub fn initialize(store: Storage) -> #(model.Actor, state.View) {
  let actor = model.Actor("usr_TEST", account.all_scopes, fn() { Ok(Nil) })
  let workspace =
    account.Workspace(
      ws_id,
      "Notes",
      actor.user_id,
      1,
      [
        account.Membership(actor.user_id, account.Owner, 1),
      ],
      [],
    )
  let assert Ok(initial) = engine.initialize(store, workspace)
  #(actor, initial)
}

pub fn batch(
  view: state.View,
  key: String,
  commands: List(model.Command),
) -> model.Batch {
  let operations =
    list.index_map(commands, fn(command, i) {
      model.Operation(key <> "_" <> int.to_string(i), [], command)
    })
  model.Batch(
    model.Idempotent(key),
    engine.digest(operations),
    state.cursor(view),
    0,
    operations,
  )
}

pub fn current(store: Storage, actor: model.Actor) -> state.View {
  let assert Ok(view) = state.current(store, ws_id, actor, account.Member)
  view
}

pub fn submit(
  store: Storage,
  actor: model.Actor,
  view: state.View,
  key: String,
  commands: List(model.Command),
) -> state.View {
  let assert Ok(model.Receipt(decision: model.Accepted(_), ..)) =
    engine.push(store, ws_id, actor, batch(view, key, commands))
  current(store, actor)
}

pub fn target(item: model.Object) -> model.Target {
  model.Target(item.id, item.generation)
}

pub fn delete(item: model.Object, recursive: Bool) -> model.Command {
  model.Delete(
    target(item),
    item.location_rev,
    item.content_rev,
    item.tree_rev,
    recursive,
  )
}

pub fn audience(view: state.View, share_rev: Int) -> model.Audience {
  model.Audience(state.members_rev(view), share_rev)
}

fn files(store: Storage, view: state.View) -> service.Workspace {
  service.workspace(published.files(view, store))
}

pub fn slugs_are_file_names_in_any_script_test() {
  assert path.slugify("  Hello,  World! ") == "hello-world"
  assert path.slugify("晨间笔记: 第一篇") == "晨间笔记-第一篇"
  assert path.slugify("***") == "untitled"
  assert path.slugify(string.repeat("字", 200)) == string.repeat("字", 80)
  assert path.check_folder("/Notes//Daily Log/") == Ok("Notes/Daily Log")
  let assert Error(_) = path.check_folder("a/../b")
  let assert Error(_) = path.check_folder(".trash")
  let assert Error(_) = path.check_folder("assets/x")
}

pub fn create_preserves_markdown_and_keeps_same_titles_distinct_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, view) = initialize(store)
  let assert Ok(plain) = service.created_content("晨间笔记", "", None, [])
  assert plain == "# 晨间笔记\n"
  let assert Ok(body) =
    service.created_content("Ignored", "# Existing\r\n", None, [])
  assert body == "# Existing\r\n"
  let assert Ok(formatted) =
    service.created_content("Title", "", Some(markdown.Serif), ["one", "二"])
  let assert Error(service.Invalid(_)) =
    service.created_content("Title", "", None, ["a]"])

  let visible = audience(view, 0)
  let view =
    submit(store, actor, view, "create", [
      model.CreateDocument(
        "first",
        workspace_root,
        "晨间笔记.md",
        model.Inline(<<plain:utf8>>),
        visible,
      ),
      model.CreateDocument(
        "second",
        workspace_root,
        "晨间笔记.md",
        model.Inline(<<formatted:utf8>>),
        visible,
      ),
    ])
  let docs = files(store, view)
  let assert Ok(first) = service.get(docs, "晨间笔记.md")
  let assert Ok(second) = service.get(docs, "晨间笔记-2.md")
  assert first.content == plain && first.title == "晨间笔记"
  assert first.rev == service.rev_of(<<plain:utf8>>)
  assert second.content == formatted
  assert second.title == "Title" && second.font == Some(markdown.Serif)
  assert second.tags == ["one", "二"]
  assert state.path_of(view, "first") == Ok(first.path)
  assert state.path_of(view, "second") == Ok(second.path)
}

pub fn legacy_files_and_trash_are_read_without_writes_test() {
  let #(tree, store) = mem_storage.new()
  let ws = service.workspace(store)
  let source = "# From outside\r\n\r\nhello\r\n"
  mem_storage.plant(tree, "Inbox/My Note.md", source)
  mem_storage.plant(tree, "plain.md", "no heading\n")
  mem_storage.plant(
    tree,
    "tagged.md",
    "---\ntitle: Titled\nfont: mono\ntags: [x]\n---\n",
  )
  mem_storage.plant(tree, "Inbox/data.txt", "non-document")
  mem_storage.plant(tree, "assets/old.md", "non-document")
  mem_storage.plant(tree, ".trash/20250101T000000000Z-my-note.md", "manual\n")
  mem_storage.plant(tree, ".trash/20250102T000000000Z-gone.md", "gone\r\n")
  mem_storage.plant(
    tree,
    ".trash/20250102T000000000Z-gone.path",
    "Inbox/Gone.md",
  )
  let before = mem_storage.writes(tree)

  let assert Ok(#([service.Folder("Inbox", "Inbox")], entries)) =
    service.scan_all(ws)
  let summaries = list.map(entries, service.summarize(ws, _))
  assert list.map(summaries, fn(s) { #(s.path, s.title, s.font, s.tags) })
    == [
      #("Inbox/My Note.md", "From outside", None, []),
      #("plain.md", "no heading", None, []),
      #("tagged.md", "Titled", Some(markdown.Mono), ["x"]),
    ]
  let assert Ok(doc) = service.get(ws, "Inbox/My Note.md")
  assert doc.content == source && doc.title == "From outside"
  assert doc.rev == service.rev_of(<<source:utf8>>)
  let assert Error(service.NotFound) = service.get(ws, "missing.md")
  let assert Error(service.Invalid(_)) = service.get(ws, ".trash/old.md")
  let assert Error(service.Invalid(_)) = service.get(ws, "../outside.md")
  let assert Error(service.Invalid(_)) = service.get(ws, "Inbox/data.txt")

  let assert Ok([gone, manual]) = service.trash_list(ws)
  assert gone.name == "20250102T000000000Z-gone"
  assert gone.original_path == Some("Inbox/Gone.md") && gone.size == 6
  assert manual.original_path == None
  assert mem_storage.writes(tree) == before

  let failing =
    port.Storage(..store, read_all: fn(at) {
      case at {
        ".trash/20250102T000000000Z-gone.path" ->
          Error(port.ConnectionFailed("offline"))
        _ -> store.read_all(at)
      }
    })
  assert service.trash_list(service.workspace(failing))
    == Error(service.Storage(port.ConnectionFailed("offline")))
}

@external(erlang, "kozo_test_ffi", "tmp_dir")
fn tmp_dir() -> String

@external(erlang, "kozo_test_ffi", "symlink")
fn symlink(target: String, link: String) -> Nil

pub fn legacy_inventory_reads_33_levels_and_keeps_storage_link_checks_test() {
  let root = tmp_dir()
  let assert Ok(store) = local_fs.open(root)
  let workspace = service.workspace(store)
  let folder = string.repeat("nested/", 32) <> "nested"
  let document = folder <> "/旧稿.md"
  let source = "# Old draft\r\n\r\n原文\r\n"
  let assert Ok(Nil) = store.mkdir_p(folder)
  let assert Ok(Nil) = store.write_atomic(document, <<source:utf8>>)
  symlink("..", root <> "/outside")

  let assert Ok(#(folders, [entry])) = service.scan_all(workspace)
  assert list.length(folders) == 33
  let assert Ok(last) = list.last(folders)
  assert last.path == folder && entry.path == document
  let assert Ok(doc) = service.get(workspace, entry.path)
  assert doc.content == source && doc.rev == service.rev_of(<<source:utf8>>)

  symlink(".", root <> "/" <> folder <> "/cycle")
  let assert Error(service.Storage(port.InvalidPath(_))) =
    service.scan_all(workspace)
}

pub fn a_long_file_is_summarised_from_its_start_test() {
  let #(tree, store) = mem_storage.new()
  let ws = service.workspace(store)
  mem_storage.plant(
    tree,
    "long.md",
    "# 长文\n\n" <> string.repeat("字", 3000) <> "\n",
  )
  let assert Ok(_) = store.write_atomic("bin.md", <<255, 254, 0>>)
  let assert Ok(#(_, [bin, long])) = service.scan_all(ws)
  let summary = service.summarize(ws, long)
  assert summary.title == "长文" && summary.size > 9000
  assert service.summarize(ws, bin).title == "bin"
  assert service.get(ws, "bin.md") == Error(service.NotText("bin.md"))
}

pub fn edits_are_exact_ordered_and_all_or_none_test() {
  let source = "alpha beta\nalpha gamma\naaa\n"
  assert service.apply_edits(source, [Edit("delta", "x")])
    == Error(service.EditNoMatch(0, "delta"))
  assert service.apply_edits(source, [Edit("alpha", "x")])
    == Error(service.EditAmbiguous(0, "alpha", 2))
  assert service.apply_edits(source, [Edit("aa", "x")])
    == Error(service.EditAmbiguous(0, "aa", 2))
  assert service.apply_edits(source, [Edit("", "x")])
    == Error(service.EditEmpty(0))
  assert service.apply_edits(source, [
      Edit("alpha beta", "one"),
      Edit("beta", "two"),
    ])
    == Error(service.EditNoMatch(1, "beta"))
  assert service.apply_edits(source, [
      Edit("alpha beta", "alpha"),
      Edit("alpha\n", "first\n"),
      Edit("aaa", ""),
    ])
    == Ok("first\nalpha gamma\n\n")
  assert service.apply_edits(source, [Edit("beta", "beta")]) == Ok(source)
}

pub fn update_meta_touches_only_the_fields_given_test() {
  let source = "---\naliases: [x]\ntitle: Old\n---\nbody\n"
  assert service.patched_content(source, Some("New"), None, Some(["a", "b"]))
    == Ok("---\naliases: [x]\ntitle: New\ntags: [a, b]\n---\nbody\n")
  assert service.patched_content("# Bare\r\n", None, Some(markdown.Mono), None)
    == Ok("---\r\nfont: mono\r\n---\r\n\r\n# Bare\r\n")
  let assert Error(service.Invalid(_)) =
    service.patched_content("# Bare\n", None, None, Some(["a]"]))
}

pub fn competing_edits_preserve_the_winning_revision_and_can_be_rebased_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, base) = initialize(store)
  let original = "first\nsecond\n"
  let view =
    submit(store, actor, base, "create", [
      model.CreateDocument(
        "note",
        workspace_root,
        "note.md",
        model.Inline(<<original:utf8>>),
        audience(base, 0),
      ),
    ])
  let assert Ok(item) = state.object(view, "note")
  let assert Ok(first) = service.apply_edits(original, [Edit("first", "one")])
  let assert Ok(second) = service.apply_edits(original, [Edit("second", "two")])
  let seen = audience(view, item.share_rev)
  let winner =
    submit(store, actor, view, "first", [
      model.Write(
        target(item),
        item.content_rev,
        model.Inline(<<first:utf8>>),
        seen,
      ),
    ])
  let stale =
    batch(view, "second", [
      model.Write(
        target(item),
        item.content_rev,
        model.Inline(<<second:utf8>>),
        seen,
      ),
    ])
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(store, ws_id, actor, stale)
  assert state.body(current(store, actor), item.id) == Ok(<<first:utf8>>)

  let assert Ok(merged) = service.apply_edits(first, [Edit("second", "two")])
  let assert Ok(latest) = state.object(winner, item.id)
  let final =
    submit(store, actor, current(store, actor), "rebased", [
      model.Write(
        target(latest),
        latest.content_rev,
        model.Inline(<<merged:utf8>>),
        audience(winner, latest.share_rev),
      ),
    ])
  let assert Ok(doc) = service.get(files(store, final), "note.md")
  assert doc.content == "one\ntwo\n"
}

pub fn trash_keeps_reused_path_documents_distinct_and_purges_by_identity_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, base) = initialize(store)
  let create = fn(id, text, view) {
    model.CreateDocument(
      id,
      workspace_root,
      "note.md",
      model.Inline(<<text:utf8>>),
      audience(view, 0),
    )
  }
  let first =
    submit(store, actor, base, "create_first", [
      create("first", "old\r\n", base),
    ])
  let assert Ok(original) = state.object(first, "first")
  let deleted =
    submit(store, actor, first, "delete_first", [delete(original, False)])
  assert state.trash_origin(deleted, "first") == Ok(Some("note.md"))
  assert service.get(files(store, deleted), "note.md")
    == Error(service.NotFound)
  let assert Ok(trashed) = state.object(deleted, "first")
  let second =
    submit(store, actor, deleted, "reuse", [create("second", "new\n", deleted)])
  let assert Ok(replacement) = state.object(second, "second")
  let restore = fn(name) {
    model.Restore(
      target(trashed),
      workspace_root,
      name,
      audience(second, trashed.share_rev),
    )
  }
  let assert Ok(model.Receipt(decision: model.Rejected(_), ..)) =
    engine.push(
      store,
      ws_id,
      actor,
      batch(second, "occupied", [restore("note.md")]),
    )
  let restored =
    submit(store, actor, current(store, actor), "restore", [
      restore("note-2.md"),
    ])
  let assert Ok(back) = state.at_path(restored, "note-2.md")
  assert back.id == original.id && back.generation == original.generation + 1
  assert state.at_path(restored, "note.md") == Ok(replacement)
  let assert Ok(doc) = service.get(files(store, restored), "note-2.md")
  assert doc.content == "old\r\n"
  let assert Ok(empty) = state.trash(restored, None, 10)
  assert empty.items == []

  let again =
    submit(store, actor, restored, "delete_again", [delete(back, False)])
  let assert Ok(item) = state.object(again, original.id)
  let purged =
    submit(store, actor, again, "purge", [
      model.Purge(target(item), item.tree_rev),
    ])
  let assert Ok(empty) = state.trash(purged, None, 10)
  assert empty.items == []
  assert state.at_path(purged, "note.md") == Ok(replacement)
  let assert Error(_) = state.object(purged, original.id)
}

pub fn automatic_rename_reuses_suffix_and_keeps_matching_names_test() {
  let rev = service.rev_of(<<"# Old\n">>)
  let suffix =
    service.rev_of(<<"notes/old.md:":utf8, rev:utf8>>) |> string.slice(0, 8)
  assert service.automatic_name("notes/old.md", rev, "# Other\n")
    == Some("other-" <> suffix <> ".md")
  assert service.automatic_name(
      "notes/other-" <> suffix <> ".md",
      rev,
      "# Next\n",
    )
    == Some("next-" <> suffix <> ".md")
  assert service.automatic_name(
      "notes/other-" <> suffix <> ".md",
      rev,
      "# Other\n\nEdited body",
    )
    == None
  assert service.automatic_name(
      "notes/paper-and-ink.md",
      rev,
      "# Paper and Ink\n\nEdited body",
    )
    == None
  assert service.automatic_name("notes/old.md", rev, "---\n") == None
}

pub fn automatic_rename_publishes_one_document_even_when_reply_is_lost_test() {
  let #(_, store) = mem_storage.new()
  let #(actor, base) = initialize(store)
  let visible = audience(base, 0)
  let body = "# Other\r\n\r\nUpdated.\r\n"
  let original = model.Inline(<<"# Old\r\n">>)
  let seeded =
    submit(store, actor, base, "seed", [
      model.CreateDocument("note", workspace_root, "old.md", original, visible),
    ])
  let assert Ok(item) = state.object(seeded, "note")
  let assert Some(name) = service.automatic_name("old.md", item.body_hash, body)
  let before =
    submit(store, actor, seeded, "occupy", [
      model.CreateDocument(
        "other",
        workspace_root,
        name,
        model.Inline(<<"Unrelated\n">>),
        visible,
      ),
    ])
  let save =
    batch(before, "save", [
      model.WriteRenaming(
        target(item),
        item.content_rev,
        model.Inline(<<body:utf8>>),
        visible,
        item.location_rev,
        name,
      ),
    ])
  let dropped = process.new_subject()
  let interrupted =
    port.Storage(..store, publish: fn(at, condition, bytes) {
      let answer = store.publish(at, condition, bytes)
      case answer, string.ends_with(at, "/head") {
        Ok(_), True -> {
          process.send(dropped, Nil)
          Error(port.OutcomeUnknown("reply dropped"))
        }
        _, _ -> answer
      }
    })
  let _ = engine.push(interrupted, ws_id, actor, save)
  assert process.receive(dropped, 0) == Ok(Nil)
  let assert Ok(
    model.Receipt(decision: model.Accepted([outcome]), ..) as receipt,
  ) = engine.push(store, ws_id, actor, save)
  assert engine.push(store, ws_id, actor, save) == Ok(receipt)
  let view = current(store, actor)
  assert state.cursor(view) == receipt.cursor
  let renamed = path.stem(name) <> "-2.md"
  assert outcome.path == Some(renamed)
  let assert Ok(moved) = state.at_path(view, renamed)
  assert moved.id == item.id && moved.generation == item.generation
  assert state.body(view, moved.id) == Ok(<<body:utf8>>)
  assert state.body(view, "other") == Ok(<<"Unrelated\n">>)
  let assert Error(_) = state.at_path(view, "old.md")
}

/// Where a query occurs in a document the index found (the index itself is
/// `index_test`): byte offsets, snippets, title matches.
pub fn match_finds_substrings_in_any_script_test() {
  let #(tree, store) = mem_storage.new()
  let docs = service.workspace(store)
  mem_storage.plant(tree, "zh.md", "# 晨间笔记\n\n今天天气很好，适合写作。\n第二行也提到写作。\n")
  mem_storage.plant(tree, "en.md", "# Writing\n\nThe Quick brown fox.\n")
  mem_storage.plant(tree, "other.md", "nothing relevant\n")
  let before = mem_storage.writes(tree)
  let matched = fn(at, q) {
    let assert Ok(doc) = service.get(docs, at)
    service.match(doc, q)
  }
  let assert Ok(hit) = matched("zh.md", "写作")
  assert hit.path == "zh.md" && hit.title == "晨间笔记"
  assert hit.count == 2
  // Byte offsets into the file.
  let assert Ok(doc) = service.get(docs, "zh.md")
  let source = doc.content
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
    tree,
    "mentions.md",
    "# Notes\n\nabout writing, writing, writing\n",
  )
  let assert Ok(first) = matched("en.md", "writing")
  assert first.title_match
  let assert Ok(second) = matched("mentions.md", "writing")
  assert !second.title_match && second.count == 3
  let assert Error(_) = matched("other.md", "absent")
  assert mem_storage.writes(tree) == before + 1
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
  mem_storage.plant(tree, "cut.md", "好，适合写诗。" <> string.repeat("字", 200))
  let assert Ok(doc) = service.get(docs, "cut.md")
  let assert Ok(hit) = service.match(doc, "写诗")
  let assert Ok(_) = bit_array.to_string(<<hit.snippet:utf8>>)
  assert string.starts_with(hit.snippet, "好，适合写诗。字")
}

@external(erlang, "binary", "part")
fn slice_bytes(text: String, at: Int, length: Int) -> String
