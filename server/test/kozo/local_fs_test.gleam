//// `LocalFs`: the workspace jail (`..`, absolute paths, NUL bytes and
//// symbolic links leading outside), atomic writes and ranged reads.

import gleam/erlang/process
import gleam/list
import gleam/string
import kozo/storage/instance
import kozo/storage/local_fs
import kozo/storage/port.{
  AlreadyExists, Entry, InvalidPath, IoError, NotFound, Stat,
}
import kozo/storage/s3
import kozo/support
import simplifile

@external(erlang, "kozo_localfs_ffi", "open_root")
fn real_root(path: String) -> Result(String, port.StorageError)

fn fresh() -> #(String, port.Storage) {
  // macOS temp paths can start at /var, a symlink to /private/var.
  // Use the jailed root's canonical spelling for absolute-link fixtures.
  let assert Ok(base) = real_root(support.tmp_dir())
  let root = base <> "/ws/w1"
  let assert Ok(s) = local_fs.open(root)
  #(base, s)
}

pub fn write_read_and_ranges_test() {
  let #(_, s) = fresh()
  let assert Ok(Nil) = s.mkdir_p("notes/2026")
  let assert Ok(Nil) = s.write_atomic("notes/2026/a.md", <<"hello, world">>)
  assert s.read_all("notes/2026/a.md") == Ok(<<"hello, world">>)
  assert s.read_range("notes/2026/a.md", 7, 5) == Ok(<<"world">>)
  assert s.read_range("notes/2026/a.md", 7, 100) == Ok(<<"world">>)
  assert s.read_range("notes/2026/a.md", 100, 5) == Ok(<<>>)
  let assert Ok(Nil) = s.write_atomic("notes/2026/a.md", <<"replaced">>)
  assert s.read_all("notes/2026/a.md") == Ok(<<"replaced">>)
  let assert Ok(Stat(size: 8, is_dir: False, mtime_ms: m)) =
    s.stat("notes/2026/a.md")
  assert m > 0
  let assert Ok(Stat(is_dir: True, ..)) = s.stat("notes")
  let assert Ok([Entry("notes/2026", True, 0, _)]) = s.list("notes")
  let assert Ok([Entry("notes", True, _, _)]) = s.list("")
  assert s.read_all("notes/missing.md") == Error(NotFound)
  assert s.write_atomic("missing-dir/a.md", <<"x">>) == Error(NotFound)
}

pub fn write_leaves_no_temporary_files_test() {
  let #(base, s) = fresh()
  let assert Ok(Nil) = s.write_atomic("a.md", <<"1">>)
  let assert Ok(Nil) = s.write_atomic("a.md", <<"2">>)
  let assert Ok(names) = simplifile.read_directory(base <> "/ws/w1")
  assert names == ["a.md"]
  // Reserved names cannot be written through the interface.
  let assert Error(InvalidPath(_)) = s.write_atomic(".kozo-tmp-x", <<"x">>)
}

pub fn hides_in_flight_temporary_files_test() {
  let #(base, s) = fresh()
  support.write_bytes(base <> "/ws/w1/.kozo-tmp-abc", <<"partial">>)
  let assert Ok(Nil) = s.write_atomic("a.md", <<"1">>)
  let assert Ok([Entry("a.md", False, 1, _)]) = s.list("")
}

pub fn rejects_escaping_paths_test() {
  let #(_, s) = fresh()
  list.each(
    [
      "../x",
      "a/../../x",
      "/etc/passwd",
      "a//b",
      "./a",
      "a/.",
      "a\u{0}b",
      "a\\b",
    ],
    fn(p) {
      let assert Error(InvalidPath(_)) = s.read_all(p) as p
      let assert Error(InvalidPath(_)) = s.write_atomic(p, <<"x">>) as p
      let assert Error(InvalidPath(_)) = s.list(p) as p
    },
  )
  let assert Error(InvalidPath(_)) = s.delete("")
  let assert Error(InvalidPath(_)) = s.read_all("")
}

pub fn symlinks_cannot_escape_the_jail_test() {
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  support.write_bytes(base <> "/secret.txt", <<"top secret">>)
  let assert Ok(Nil) = simplifile.create_directory(base <> "/ws/w2")
  support.write_bytes(base <> "/ws/w2/other.md", <<"other tenant">>)
  // Absolute and relative links out of the root, to a file and a directory.
  support.symlink(base <> "/secret.txt", root <> "/abs.txt")
  support.symlink("../../secret.txt", root <> "/rel.txt")
  support.symlink("../w2", root <> "/neighbour")
  list.each(["abs.txt", "rel.txt", "neighbour/other.md"], fn(p) {
    let assert Error(InvalidPath(_)) = s.read_all(p) as p
    let assert Error(InvalidPath(_)) = s.read_range(p, 0, 3) as p
    let assert Error(InvalidPath(_)) = s.write_atomic(p, <<"pwned">>) as p
  })
  let assert Error(InvalidPath(_)) = s.list("neighbour")
  // Nothing outside changed, and escaping links are not listed.
  assert support.read_bytes(base <> "/secret.txt") == <<"top secret">>
  assert support.read_bytes(base <> "/ws/w2/other.md") == <<"other tenant">>
  assert s.list("") == Ok([])
  // Deleting a link removes the link only.
  let assert Ok(Nil) = s.delete("abs.txt")
  assert support.read_bytes(base <> "/secret.txt") == <<"top secret">>
}

pub fn symlinks_inside_the_jail_are_followed_test() {
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  let assert Ok(Nil) = s.mkdir_p("real")
  let assert Ok(Nil) = s.write_atomic("real/a.md", <<"inside">>)
  support.symlink("real", root <> "/alias")
  support.symlink(root <> "/real/a.md", root <> "/abs-alias.md")
  assert s.read_all("alias/a.md") == Ok(<<"inside">>)
  assert s.read_all("abs-alias.md") == Ok(<<"inside">>)
  let assert Ok(Nil) = s.write_atomic("alias/a.md", <<"via link">>)
  assert s.read_all("real/a.md") == Ok(<<"via link">>)
}

pub fn instance_storage_jails_workspace_links_test() {
  let assert Ok(base) = real_root(support.tmp_dir())
  let assert Ok(instance) = local_fs.open(base)
  let left = port.scoped(instance, "workspaces/ws_left")
  let right = port.scoped(instance, "workspaces/ws_right")
  let assert Ok(Nil) = left.mkdir_p("notes")
  let assert Ok(Nil) = right.mkdir_p("")
  let assert Ok(Nil) = left.write_atomic("home.md", <<"left">>)
  let assert Ok(Nil) = right.write_atomic("record.md", <<"right">>)
  let left_dir = base <> "/workspaces/ws_left"
  let right_dir = base <> "/workspaces/ws_right"
  support.write_bytes(base <> "/outside.md", <<"instance">>)

  support.symlink("../home.md", left_dir <> "/notes/relative.md")
  support.symlink(left_dir <> "/home.md", left_dir <> "/absolute.md")
  support.symlink(right_dir, left_dir <> "/other")
  support.symlink("../../outside.md", left_dir <> "/outside.md")
  support.symlink("ws_right", base <> "/workspaces/ws_alias")
  assert left.read_all("notes/relative.md") == Ok(<<"left">>)
  assert left.read_all("absolute.md") == Ok(<<"left">>)
  let assert Ok(Nil) = left.write_atomic("notes/relative.md", <<"updated">>)
  assert left.read_all("home.md") == Ok(<<"updated">>)
  let assert Ok(entries) = left.list("")
  assert list.map(entries, fn(entry) { entry.path })
    == ["absolute.md", "home.md", "notes"]

  let assert Error(InvalidPath(_)) = left.list("other")
  let assert Error(InvalidPath(_)) = left.stat("outside.md")
  let assert Error(InvalidPath(_)) = left.read_all("other/record.md")
  let assert Error(InvalidPath(_)) = left.read_range("other/record.md", 0, 3)
  let assert Error(InvalidPath(_)) =
    left.write_atomic("other/record.md", <<"different">>)
  let assert Error(InvalidPath(_)) = left.read_head("other/record.md")
  let assert Error(InvalidPath(_)) =
    left.publish("other/new.md", port.Absent, <<"different">>)
  let assert Error(InvalidPath(_)) = left.delete("other/record.md")
  let assert Error(InvalidPath(_)) = left.mkdir_p("other/subdir")
  let assert Error(InvalidPath(_)) = left.open_temp_write("other")
  let assert Ok(up) = left.open_temp_write("notes")
  let assert Ok(Nil) = up.write(<<"different">>)
  let assert Error(InvalidPath(_)) = up.commit("other/new.md")
  let assert Error(InvalidPath(_)) =
    instance.read_all("workspaces/ws_alias/record.md")
  let assert Ok(Nil) = left.delete("other")
  assert right.read_all("record.md") == Ok(<<"right">>)
  assert right.stat("subdir") == Error(NotFound)
  assert right.stat("new.md") == Error(NotFound)
  assert instance.read_all("outside.md") == Ok(<<"instance">>)
}

pub fn private_paths_reject_aliases_at_every_level_test() {
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  let active = "workspaces/w1/.kozo/sync/active"
  let retired = "workspaces/w1/.kozo/sync/retired"
  let assert Ok(Nil) = s.mkdir_p(active)
  let assert Ok(Nil) = s.write_atomic(active <> "/payload", <<"keep">>)
  support.symlink("active", root <> "/" <> retired)
  support.symlink("w1", root <> "/workspaces/alias")
  support.symlink(active, root <> "/user-alias")

  let retired_payload = retired <> "/payload"
  let assert Error(InvalidPath(_)) = s.list(retired)
  let assert Error(InvalidPath(_)) = s.stat(retired_payload)
  let assert Error(InvalidPath(_)) = s.read_all(retired_payload)
  let assert Error(InvalidPath(_)) =
    s.write_atomic(retired_payload, <<"replace">>)
  let assert Error(InvalidPath(_)) = s.delete(retired_payload)
  let assert Error(InvalidPath(_)) = s.open_temp_write(retired)
  let assert Error(InvalidPath(_)) = s.read_head(retired_payload)
  let assert Error(InvalidPath(_)) =
    s.publish(retired <> "/new", port.Absent, <<"replace">>)
  let assert Error(InvalidPath(_)) = s.mkdir_p(retired <> "/new")
  let assert Error(InvalidPath(_)) =
    s.stat("workspaces/alias/.kozo/sync/active")
  let assert Error(InvalidPath(_)) = s.read_all("user-alias/payload")
  assert s.read_all(active <> "/payload") == Ok(<<"keep">>)
  assert s.stat(active <> "/new") == Error(NotFound)
}

pub fn delete_and_mkdir_test() {
  let #(_, s) = fresh()
  let assert Ok(Nil) = s.mkdir_p("a/b/c")
  let assert Ok(Nil) = s.mkdir_p("a/b/c")
  let assert Ok(Nil) = s.write_atomic("a/b/c/x.md", <<"x">>)
  let assert Error(AlreadyExists) = s.mkdir_p("a/b/c/x.md")
  let assert Error(IoError(_)) = s.delete("a/b/c")
  let assert Ok(Nil) = s.delete("a/b/c/x.md")
  let assert Ok(Nil) = s.delete("a/b/c")
  assert s.delete("a/b/c") == Error(NotFound)
  assert s.test_connection() == Ok("local")
}

pub fn streamed_writes_test() {
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  let assert Ok(h) = s.open_temp_write("uploads")
  list.each(support.seq(1, 64), fn(_) {
    let assert Ok(Nil) = h.write(<<0:size(8192)-unit(8)>>)
  })
  // In flight: invisible.
  assert s.list("uploads") == Ok([])
  let assert Ok(Nil) = h.commit("assets/ab/abcdef.bin")
  let assert Ok(Stat(size: 524_288, ..)) = s.stat("assets/ab/abcdef.bin")
  let assert Ok([]) = simplifile.read_directory(root <> "/uploads")
  // Abort, a refused target and a dead opener leave nothing behind.
  let assert Ok(h) = s.open_temp_write("uploads")
  let assert Ok(Nil) = h.write(<<"x">>)
  h.abort()
  let assert Ok(h) = s.open_temp_write("uploads")
  let assert Error(InvalidPath(_)) = h.commit(".kozo-tmp-x")
  let assert Ok(h) = s.open_temp_write("")
  let assert Error(InvalidPath(_)) = h.commit("../outside")
  let _ =
    process.spawn_unlinked(fn() {
      let assert Ok(h) = s.open_temp_write("uploads")
      let assert Ok(Nil) = h.write(<<"orphan">>)
      Nil
    })
  support.sleep(200)
  let assert Ok([]) = simplifile.read_directory(root <> "/uploads")
  let assert Ok(names) = simplifile.read_directory(root)
  assert list.sort(names, string.compare) == ["assets", "uploads"]
  let assert Error(InvalidPath(_)) = s.open_temp_write("../x")
}

pub fn scoped_storage_test() {
  let #(base, root) = fresh()
  let ws = port.scoped(root, "workspaces/ws_1")
  let assert Ok(Nil) = ws.mkdir_p("")
  let assert Ok(Nil) = ws.mkdir_p("notes")
  let assert Ok(Nil) = ws.write_atomic("notes/a.md", <<"a">>)
  assert root.read_all("workspaces/ws_1/notes/a.md") == Ok(<<"a">>)
  // Entries are relative to the scope.
  let assert Ok([Entry(path: "notes", is_dir: True, ..)]) = ws.list("")
  let assert Ok([Entry(path: "notes/a.md", ..)]) = ws.list("notes")
  // Nothing outside the scope can be named.
  list.each(
    ["../ws_2/a.md", "/etc/passwd", "notes/../../x", "a//b", "./a"],
    fn(p) {
      let assert Error(InvalidPath(_)) = ws.read_all(p) as p
      let assert Error(InvalidPath(_)) = ws.write_atomic(p, <<>>) as p
    },
  )
  let assert Ok(Nil) = root.write_atomic(".secret", <<"s">>)
  let assert Error(InvalidPath(_)) = ws.read_all("../../.secret")
  // Streamed writes land inside the scope too.
  let assert Ok(h) = ws.open_temp_write("tmp")
  let assert Ok(Nil) = h.write(<<"v">>)
  let assert Ok(Nil) = h.commit("assets/v.bin")
  assert root.read_all("workspaces/ws_1/assets/v.bin") == Ok(<<"v">>)
  let assert Ok(h) = ws.open_temp_write("tmp")
  let assert Error(InvalidPath(_)) = h.commit("../../escape")
  // A bad prefix names nothing.
  list.each(["", "../x", "workspaces/../.kozo", "/abs"], fn(prefix) {
    let bad = port.scoped(root, prefix)
    let assert Error(InvalidPath(_)) = bad.list("") as prefix
    let assert Error(InvalidPath(_)) = bad.read_all("signing_key.json")
      as prefix
  })
  let _ = base
}

@external(erlang, "kozo_storage_test_ffi", "prepare")
fn prepare_publication() -> Nil

@external(erlang, "kozo_storage_test_ffi", "private_directory")
fn private_directory(path: String) -> String

@external(erlang, "kozo_storage_test_ffi", "permissions")
fn permissions(path: String) -> Int

@external(erlang, "kozo_storage_test_ffi", "same_inode")
fn same_inode(left: String, right: String) -> Bool

pub fn maintenance_locks_share_and_exclude_without_blocking_publication_test() {
  prepare_publication()
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  let busy = Error("another Kozo maintenance command is running")
  let run = fn() { Ok(Nil) }
  let assert Ok(Nil) =
    local_fs.with_maintenance(root, False, fn() {
      let assert Ok(Nil) = local_fs.with_maintenance(root, False, run)
      assert local_fs.with_maintenance(root, True, run) == busy
      Ok(Nil)
    })
  let assert Ok(Nil) =
    local_fs.with_maintenance(root, True, fn() {
      assert local_fs.with_maintenance(root, False, run) == busy
      assert local_fs.with_maintenance(root, True, run) == busy
      assert s.list("") == Ok([])
      let assert Ok(Nil) = s.publish("head", port.Absent, <<"published">>)
      Ok(Nil)
    })
  let assert Ok(Nil) = local_fs.with_maintenance(root, False, run)
  let assert Error(_) = local_fs.with_maintenance(base <> "/missing", True, run)
  let assert Error(_) = simplifile.read_directory(base <> "/missing")
}

pub fn snapshot_staging_is_private_atomic_and_never_overwrites_test() {
  prepare_publication()
  let base = private_directory(support.tmp_dir())
  let target = base <> "/archive"
  let existing = base <> "/already-there"
  let dangling = base <> "/dangling"
  let assert Ok(Nil) = simplifile.create_directory(existing)
  support.symlink("missing", dangling)
  list.each([existing, dangling], fn(path) {
    let assert Error(why) = local_fs.with_snapshot(path, fn(_) { Ok(Nil) })
    assert string.contains(why, "eexist")
  })

  // Both builders can stage for the same name. The one that publishes
  // first survives, and the other removes only its own staging directory.
  let assert Error(conflict) =
    local_fs.with_snapshot(target, fn(first) {
      assert permissions(first) == 0o700
      let assert Error(_) = simplifile.read_directory(target)
      support.write_bytes(first <> "/backup.json", <<"first">>)
      let assert Ok(Nil) =
        local_fs.with_snapshot(target, fn(second) {
          assert first != second
          let assert Error(_) = simplifile.read_directory(target)
          support.write_bytes(second <> "/backup.json", <<"second">>)
          Ok(Nil)
        })
      Ok(Nil)
    })
  assert string.contains(conflict, "cannot publish snapshot")
  assert permissions(target) == 0o700
  assert support.read_bytes(target <> "/backup.json") == <<"second">>

  let failure =
    local_fs.with_snapshot(base <> "/failed", fn(staging) {
      support.symlink("../archive", staging <> "/alias")
      Error("validation failed")
    })
  assert failure == Error("validation failed")
  let exception =
    local_fs.with_snapshot(base <> "/exception", fn(_) {
      panic as "private exception payload"
    })
  assert exception == Error("snapshot construction raised an exception")
  assert support.read_bytes(target <> "/backup.json") == <<"second">>
  let assert Ok(names) = simplifile.read_directory(base)
  assert list.sort(names, string.compare)
    == ["already-there", "archive", "dangling"]
}

pub fn snapshot_hard_links_share_only_verified_regular_inodes_test() {
  let #(base, s) = fresh()
  let source = base <> "/ws/w1"
  let target = base <> "/archive-data"
  let assert Ok(archive) = local_fs.open(target)
  let assert Ok(Nil) = s.mkdir_p("objects")
  let assert Ok(Nil) = archive.mkdir_p("objects")
  let path = "objects/a"
  let assert Ok(Nil) = s.write_atomic(path, <<"immutable">>)
  let source_file = source <> "/" <> path
  let target_file = target <> "/" <> path
  let mode = permissions(source_file)
  assert local_fs.link_immutable(source, target, path) == Ok(True)
  assert same_inode(source_file, target_file)
  assert permissions(source_file) == mode
  let assert Error(_) = local_fs.link_immutable(source, target, path)
  let assert Error(_) =
    local_fs.link_immutable(source, target, "objects/missing")
  let assert Error(_) = local_fs.link_immutable(source, target, "objects")
  let assert Error(_) = local_fs.link_immutable(source, target, "../outside")
  support.symlink("a", source <> "/objects/alias")
  let assert Error(_) = local_fs.link_immutable(source, target, "objects/alias")
  assert archive.stat("objects/alias") == Error(NotFound)
  assert archive.read_all(path) == Ok(<<"immutable">>)
}

@external(erlang, "kozo_storage_test_ffi", "race")
fn race(root: String) -> #(String, String)

pub fn conditional_head_competes_across_os_processes_test() {
  prepare_publication()
  let #(base, s) = fresh()
  let assert Ok(Nil) = s.publish("head", port.Absent, <<"initial">>)
  let assert Ok(initial) = s.read_head("head")
  let outcome = race(base <> "/ws/w1")
  let assert Ok(winner) = s.read_head("head")
  let expected = case outcome {
    #("won", "lost") -> <<"candidate-a">>
    #("lost", "won") -> <<"candidate-b">>
    _ -> panic as "a single contender should win"
  }
  assert winner.bytes == expected
  // The losing process cannot make progress using the original version.
  assert s.publish("head", port.Matching(initial.version), <<"retry">>)
    == Error(port.PreconditionFailed)
}

@external(erlang, "kozo_storage_test_ffi", "abandon")
fn abandon(root: String) -> Nil

pub fn publisher_recovers_after_lock_holder_exits_test() {
  prepare_publication()
  let #(base, s) = fresh()
  abandon(base <> "/ws/w1")
  assert s.read_head("head") == Error(NotFound)
  let assert Ok(Nil) = s.publish("head", port.Absent, <<"after restart">>)
  let assert Ok(record) = s.read_head("head")
  assert record.bytes == <<"after restart">>
}

pub fn conditional_reader_finishes_interrupted_rename_test() {
  prepare_publication()
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  let assert Ok(Nil) = s.publish("head", port.Absent, <<"previous">>)
  // Model the two possible visible states when the writer exits before
  // confirming the directory sync.
  support.write_bytes(root <> "/.kozo-publish-pending", <<>>)
  support.write_bytes(root <> "/.kozo-publish-next", <<"candidate">>)
  let assert Ok(before) = s.read_head("head")
  assert before.bytes == <<"previous">>
  let assert Ok(["head"]) = simplifile.read_directory(root)

  support.write_bytes(root <> "/.kozo-publish-pending", <<>>)
  support.write_bytes(root <> "/head", <<"published">>)
  let assert Ok(after_rename) = s.read_head("head")
  assert after_rename.bytes == <<"published">>
  let assert Ok(["head"]) = simplifile.read_directory(root)
  assert s.publish("head", port.Matching(before.version), <<"obsolete">>)
    == Error(port.PreconditionFailed)
}

pub fn publication_probe_leaves_workspace_untouched_test() {
  prepare_publication()
  let #(_, s) = fresh()
  let assert Ok(Nil) = port.verify_publication(s, ".kozo/probes/fresh")
  assert s.read_head(".kozo/probes/fresh/record") == Error(NotFound)
  let scoped = port.scoped(s, ".kozo")
  let assert Error(InvalidPath(_)) = scoped.publish("", port.Absent, <<"x">>)
  let assert Error(InvalidPath(_)) = scoped.read_head("../head")
}

pub fn listing_rejects_broken_links_and_ancestor_cycles_test() {
  let #(base, s) = fresh()
  let root = base <> "/ws/w1"
  let assert Ok(Nil) = s.mkdir_p("a")
  let assert Ok(Nil) = s.mkdir_p("b")
  support.symlink("../b", root <> "/a/link")
  support.symlink("../a", root <> "/b/link")
  let assert Ok([Entry("a/link", True, 0, _)]) = s.list("a")
  let assert Error(InvalidPath(_)) = s.list("a/link")

  support.symlink("missing", root <> "/broken")
  let assert Error(IoError(_)) = s.list("")
}

pub fn instance_storage_urls_test() {
  let local = support.tmp_dir()
  let assert Ok(spec) = instance.parse("local://" <> local)
  let assert Ok(storage) = instance.open(spec, s3.no_settings)
  let assert Ok(Nil) = storage.write_atomic("note.md", <<"local">>)
  assert storage.read_all("note.md") == Ok(<<"local">>)
  assert instance.parse("s3://bucket/name") == Ok(instance.S3("bucket", "name"))
  let assert Error(_) = instance.parse("local://")
  let assert Error(_) = instance.parse("s3://")
  assert instance.parse("ssh://user:example@host/private/path")
    == Error("KOZO_STORAGE must be local:///path or s3://bucket[/prefix]")
  let assert Error(_) = instance.parse("https://host/path")
}

pub fn new_control_records_and_streams_are_private_test() {
  let #(base, storage) = fresh()
  let root = base <> "/ws/w1"
  let assert Ok(Nil) = storage.mkdir_p(".kozo")
  let assert Ok(Nil) = storage.write_atomic(".kozo/password", <<"fixture">>)
  let assert Ok(_) =
    storage.publish(".kozo/signing_key.json", port.Absent, <<"fixture">>)
  let assert Ok(writer) = storage.open_temp_write(".kozo")
  let assert Ok(Nil) = writer.write(<<"fixture">>)
  let assert Ok(Nil) = writer.commit(".kozo/stream")
  assert permissions(root) == 448
  assert permissions(root <> "/.kozo") == 448
  list.each(["password", "signing_key.json", "stream"], fn(name) {
    assert permissions(root <> "/.kozo/" <> name) == 384
  })
}
