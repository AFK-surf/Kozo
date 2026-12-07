//// `LocalFs`: the workspace jail (`..`, absolute paths, NUL bytes and
//// symbolic links leading outside), atomic writes and ranged reads.

import gleam/list
import gleam/string
import kozo/sshd
import kozo/storage/local_fs
import kozo/storage/port.{
  AlreadyExists, Entry, InvalidPath, IoError, NotFound, Stat,
}
import kozo/support
import simplifile

fn fresh() -> #(String, port.Storage) {
  let base = support.tmp_dir()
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
  sshd.spawn_holder(fn() {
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
