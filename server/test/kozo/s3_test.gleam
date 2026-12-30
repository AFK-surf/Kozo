//// `S3` against the loopback S3 (`kozo/storage/s3_loopback`, which checks
//// every SigV4 signature itself): the same 9-primitive contract as
//// `LocalFs` and `OtpSsh` (ranges, listing with paging, the jail, deletes),
//// streamed writes in one `PUT` and as a multipart upload (commit, abort,
//// a dying opener), retries, credentials and session tokens, and the
//// control plane and documents (Chinese paths, moves, trash, media) on it.

import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/auth/context
import kozo/doc/service.{Workspace}
import kozo/media/asset
import kozo/sshd
import kozo/storage/instance
import kozo/storage/port.{Entry, InvalidPath, IoError, NotFound, Stat}
import kozo/storage/s3
import kozo/storage/s3_loopback.{type Loopback}
import kozo/storage/s3_sigv4
import kozo/support
import kozo/workspace/workspace

const small_part = 16_384

fn fresh(prefix: String) -> #(Loopback, port.Storage) {
  let lb = s3_loopback.start(prefix, 2, small_part)
  #(lb, s3.storage(lb.cfg))
}

fn paths(r) {
  case r {
    Ok(entries) -> Ok(list.map(entries, fn(e: port.Entry) { e.path }))
    Error(e) -> Error(e)
  }
}

pub fn write_read_and_ranges_test() {
  let #(lb, s) = fresh("kozo/prod")
  assert s.test_connection() == Ok("s3://kozo-test/kozo/prod")
  let assert Ok(Nil) = s.mkdir_p("notes/2026")
  let assert Ok(Nil) = s.write_atomic("notes/2026/a.md", <<"hello, world">>)
  assert s.read_all("notes/2026/a.md") == Ok(<<"hello, world">>)
  assert s.read_range("notes/2026/a.md", 7, 5) == Ok(<<"world">>)
  assert s.read_range("notes/2026/a.md", 7, 100) == Ok(<<"world">>)
  assert s.read_range("notes/2026/a.md", 100, 5) == Ok(<<>>)
  assert s.read_range("notes/2026/a.md", 3, 0) == Ok(<<>>)
  assert s.read_range("notes/missing.md", 0, 0) == Error(NotFound)
  assert s.read_range("notes/missing.md", 0, 5) == Error(NotFound)
  let assert Error(InvalidPath(_)) = s.read_range("notes/2026/a.md", -1, 5)
  let assert Ok(Nil) = s.write_atomic("notes/2026/a.md", <<"replaced">>)
  assert s.read_all("notes/2026/a.md") == Ok(<<"replaced">>)
  let assert Ok(Stat(size: 8, is_dir: False, mtime_ms: m)) =
    s.stat("notes/2026/a.md")
  assert m > 1_700_000_000_000
  let assert Ok(Stat(is_dir: True, ..)) = s.stat("notes")
  let assert Ok(Stat(is_dir: True, ..)) = s.stat("")
  let assert Ok([Entry("notes/2026", True, 0, _)]) = s.list("notes")
  let assert Ok([Entry("notes", True, _, _)]) = s.list("")
  let assert Ok([Entry("notes/2026/a.md", False, 8, lm)]) = s.list("notes/2026")
  assert lm / 1000 == m / 1000
  assert s.read_all("notes/missing.md") == Error(NotFound)
  assert s.stat("notes/missing.md") == Error(NotFound)
  assert s.list("nothing/here") == Error(NotFound)
  // Every key is under the prefix; nothing else was written.
  assert s3_loopback.keys(lb.server) == ["kozo/prod/notes/2026/a.md"]
  assert s3_loopback.stats(lb.server).bad_signatures == 0
  s3_loopback.stop(lb.server)
}

pub fn chinese_and_special_paths_test() {
  let #(lb, s) = fresh("")
  let names = ["笔记/纸与墨.md", "a b/c+d=e&f.md", "x/it's (1) ~ 100%.md", "ሴ/ü.md"]
  list.each(names, fn(p) {
    let assert Ok(Nil) = s.write_atomic(p, <<p:utf8>>) as p
    assert s.read_all(p) == Ok(<<p:utf8>>) as p
    let assert Ok(Stat(is_dir: False, ..)) = s.stat(p) as p
  })
  assert paths(s.list("笔记")) == Ok(["笔记/纸与墨.md"])
  assert paths(s.list("")) == Ok(["a b", "x", "ሴ", "笔记"])
  assert s3_loopback.stats(lb.server).bad_signatures == 0
  s3_loopback.stop(lb.server)
}

pub fn listing_pages_through_continuation_tokens_test() {
  // The server answers at most 2 keys per page.
  let #(lb, s) = fresh("p")
  list.each(support.seq(1, 7), fn(i) {
    let assert Ok(Nil) =
      s.write_atomic("d/f" <> int.to_string(i) <> ".md", <<"x">>)
  })
  list.each(["s1", "s2", "s3"], fn(sub) {
    let assert Ok(Nil) = s.write_atomic("d/" <> sub <> "/x.md", <<"y">>)
  })
  // Internal names are hidden, as on the other storages.
  let assert Error(InvalidPath(_)) = s.write_atomic("d/.kozo-tmp-x", <<>>)
  let assert Ok(entries) = s.list("d")
  assert list.map(entries, fn(e) { #(e.path, e.is_dir) })
    == [
      #("d/f1.md", False),
      #("d/f2.md", False),
      #("d/f3.md", False),
      #("d/f4.md", False),
      #("d/f5.md", False),
      #("d/f6.md", False),
      #("d/f7.md", False),
      #("d/s1", True),
      #("d/s2", True),
      #("d/s3", True),
    ]
  s3_loopback.stop(lb.server)
}

pub fn rejects_escaping_paths_test() {
  let #(lb, s) = fresh("p")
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
      let assert Error(InvalidPath(_)) = s.stat(p) as p
      let assert Error(InvalidPath(_)) = s.mkdir_p(p) as p
      let assert Error(InvalidPath(_)) = s.open_temp_write(p) as p
    },
  )
  let assert Error(InvalidPath(_)) = s.delete("")
  let assert Error(InvalidPath(_)) = s.read_all("")
  assert s3_loopback.stats(lb.server).requests == 0
  s3_loopback.stop(lb.server)
}

pub fn delete_and_mkdir_test() {
  let #(lb, s) = fresh("p")
  let assert Ok(Nil) = s.mkdir_p("a/b/c")
  let assert Ok(Nil) = s.mkdir_p("a/b/c")
  let assert Ok(Nil) = s.write_atomic("a/b/c/x.md", <<"x">>)
  let assert Error(IoError(_)) = s.delete("a/b/c")
  let assert Ok(Nil) = s.delete("a/b/c/x.md")
  assert s.delete("a/b/c/x.md") == Error(NotFound)
  // An empty directory is not there.
  assert s.delete("a/b/c") == Error(NotFound)
  assert s.stat("a") == Error(NotFound)
  assert s3_loopback.keys(lb.server) == []
  s3_loopback.stop(lb.server)
}

pub fn small_streamed_write_is_one_put_test() {
  let #(lb, s) = fresh("p")
  let before = s3_loopback.stats(lb.server).requests
  let assert Ok(h) = s.open_temp_write("uploads")
  let assert Ok(Nil) = h.write(<<"tiny ">>)
  let assert Ok(Nil) = h.write(<<"upload">>)
  let assert Ok(Nil) = h.commit("assets/ab/tiny.bin")
  assert s.read_all("assets/ab/tiny.bin") == Ok(<<"tiny upload">>)
  // Buffered, then one PUT to the target (and the read above).
  assert s3_loopback.stats(lb.server).requests == before + 2
  assert s3_loopback.keys(lb.server) == ["p/assets/ab/tiny.bin"]
  s3_loopback.stop(lb.server)
}

fn pattern(i: Int) -> BitArray {
  <<i:size(8), 0:size(8191)-unit(8)>>
}

pub fn large_streamed_write_is_multipart_test() {
  let #(lb, s) = fresh("p")
  let assert Ok(h) = s.open_temp_write("uploads")
  list.each(support.seq(1, 64), fn(i) {
    let assert Ok(Nil) = h.write(pattern(i))
  })
  // In flight: parts were sent, nothing is visible.
  assert s3_loopback.stats(lb.server).uploads == 1
  assert s3_loopback.keys(lb.server) == []
  let assert Ok(Nil) = h.write(<<"tail">>)
  let assert Ok(Nil) = h.commit("assets/ab/大文件.bin")
  let want =
    bit_array.concat(
      list.append(list.map(support.seq(1, 64), pattern), [<<"tail">>]),
    )
  assert s.read_all("assets/ab/大文件.bin") == Ok(want)
  let assert Ok(Stat(size: 524_292, ..)) = s.stat("assets/ab/大文件.bin")
  assert s.read_range("assets/ab/大文件.bin", 8192 * 5, 2) == Ok(<<6, 0>>)
  // The staging object is gone; no upload is left open.
  assert s3_loopback.keys(lb.server) == ["p/assets/ab/大文件.bin"]
  assert s3_loopback.stats(lb.server).uploads == 0
  // The handle is finished.
  let assert Error(_) = h.write(<<"more">>)
  // Commit replaces an existing file.
  let assert Ok(h) = s.open_temp_write("uploads")
  let assert Ok(Nil) = h.write(<<"small">>)
  let assert Ok(Nil) = h.commit("assets/ab/大文件.bin")
  assert s.read_all("assets/ab/大文件.bin") == Ok(<<"small">>)
  assert s3_loopback.stats(lb.server).bad_signatures == 0
  s3_loopback.stop(lb.server)
}

pub fn aborted_and_orphaned_uploads_are_cleaned_up_test() {
  let #(lb, s) = fresh("p")
  // Abort after parts were sent.
  let assert Ok(h) = s.open_temp_write("uploads")
  list.each(support.seq(1, 5), fn(i) {
    let assert Ok(Nil) = h.write(pattern(i))
  })
  assert s3_loopback.stats(lb.server).uploads == 1
  h.abort()
  assert s3_loopback.stats(lb.server).uploads == 0
  // A refused target drops the bytes and the upload.
  let assert Ok(h) = s.open_temp_write("uploads")
  list.each(support.seq(1, 5), fn(i) {
    let assert Ok(Nil) = h.write(pattern(i))
  })
  let assert Error(InvalidPath(_)) = h.commit("../x")
  let assert Ok(h2) = s.open_temp_write("uploads")
  let assert Error(InvalidPath(_)) = h2.commit(".kozo-tmp-x")
  assert s3_loopback.stats(lb.server).uploads == 0
  // The opener dies mid-upload.
  sshd.spawn_holder(fn() {
    let assert Ok(h) = s.open_temp_write("uploads")
    list.each(support.seq(1, 5), fn(i) {
      let assert Ok(Nil) = h.write(pattern(i))
    })
    Nil
  })
  support.sleep(300)
  assert s3_loopback.stats(lb.server).uploads == 0
  assert s3_loopback.keys(lb.server) == []
  s3_loopback.stop(lb.server)
}

pub fn transient_failures_are_retried_test() {
  let #(lb, s) = fresh("p")
  s3_loopback.fail_next(lb.server, 2)
  let assert Ok(Nil) = s.write_atomic("a.md", <<"a">>)
  s3_loopback.fail_next(lb.server, 2)
  assert s.read_all("a.md") == Ok(<<"a">>)
  // A part upload is retried too.
  let assert Ok(h) = s.open_temp_write("")
  let assert Ok(Nil) = h.write(pattern(1))
  s3_loopback.fail_next(lb.server, 1)
  let assert Ok(Nil) = h.write(pattern(2))
  let assert Ok(Nil) = h.commit("b.bin")
  assert s.read_all("b.bin") == Ok(bit_array.concat([pattern(1), pattern(2)]))
  // More failures than retries: the error comes through.
  s3_loopback.fail_next(lb.server, 10)
  let assert Error(IoError(reason)) = s.read_all("a.md")
  assert string.contains(reason, "503 SlowDown")
  s3_loopback.fail_next(lb.server, 0)
  s3_loopback.stop(lb.server)
}

pub fn credentials_and_session_tokens_test() {
  let lb = s3_loopback.start_with("p", 1000, small_part, Some("sts-token/x+y"))
  // The right token is signed and accepted.
  let s = s3.storage(lb.cfg)
  let assert Ok(_) = s.test_connection()
  let assert Ok(Nil) = s.write_atomic("a.md", <<"a">>)
  // Without it, or with a wrong secret, the server refuses.
  let no_token =
    s3.storage(
      s3.Config(
        ..lb.cfg,
        credentials: s3_sigv4_creds(
          s3_loopback.access_key,
          s3_loopback.secret_key,
        ),
      ),
    )
  let assert Error(_) = no_token.test_connection()
  let wrong =
    s3.storage(
      s3.Config(
        ..lb.cfg,
        credentials: s3_sigv4.Credentials(
          s3_loopback.access_key,
          "wrong",
          Some("sts-token/x+y"),
        ),
      ),
    )
  let assert Error(port.ConnectionFailed(reason)) = wrong.test_connection()
  assert string.contains(reason, "SignatureDoesNotMatch")
  assert s3_loopback.stats(lb.server).bad_signatures == 2
  // The wrong bucket.
  let other = s3.storage(s3.Config(..lb.cfg, bucket: "nope"))
  let assert Error(port.ConnectionFailed(_)) = other.test_connection()
  s3_loopback.stop(lb.server)
}

fn s3_sigv4_creds(key: String, secret: String) -> s3_sigv4.Credentials {
  s3_sigv4.Credentials(key, secret, None)
}

pub fn instance_open_tests_the_connection_test() {
  let lb = s3_loopback.start("p", 1000, small_part)
  let assert Ok(spec) = instance.parse("s3://kozo-test/kozo/prod")
  let settings =
    s3.Settings(
      ..s3.no_settings,
      endpoint: Some(lb.cfg.endpoint),
      access_key_id: Some(s3_loopback.access_key),
      secret_access_key: Some(s3_loopback.secret_key),
    )
  let assert Ok(st) = instance.open(spec, None, None, settings)
  let assert Ok(Nil) = st.write_atomic("x.md", <<"x">>)
  assert s3_loopback.keys(lb.server) == ["kozo/prod/x.md"]
  let assert Error(reason) =
    instance.open(
      spec,
      None,
      None,
      s3.Settings(..settings, secret_access_key: Some("wrong")),
    )
  assert string.contains(reason, "cannot reach s3://kozo-test/kozo/prod")
  let assert Error(_) =
    instance.open(
      spec,
      None,
      None,
      s3.Settings(..settings, access_key_id: None),
    )
  let assert Ok(bad_bucket) = instance.parse("s3://other-bucket")
  let assert Error(_) = instance.open(bad_bucket, None, None, settings)
  s3_loopback.stop(lb.server)
}

/// Sign-in, workspaces, documents with Chinese paths, a move, the trash and
/// a streamed image upload over S3, as the server runs them.
pub fn control_plane_and_documents_test() {
  let #(lb, root) = fresh("kozo")
  let services = support.services_on(root, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 7, "Lin")
  let ctx = support.ctx(services, pair)
  let assert Ok(ws_record) = workspace.create(ctx, "S3")
  let ws =
    Workspace(
      key: "s3-" <> ws_record.id,
      storage: context.workspace_storage(root, ws_record.id),
      notify: fn(_) { Nil },
      moved: fn(_) { Ok(Nil) },
      now_ms: fn() { 1_796_627_045_123 },
      index: service.no_index,
    )
  let assert Ok(doc) =
    service.create(
      ws,
      folder: "笔记",
      title: "纸与墨",
      body: "# 纸与墨\n\n晨间写作。\n",
      font: None,
      tags: [],
      actor: "t",
    )
  let assert Ok(edited) =
    service.edit(
      ws,
      path: doc.path,
      edits: [service.Edit("晨间写作", "夜间写作")],
      base_rev: Some(doc.rev),
      actor: "t",
    )
  let assert Ok(service.Hit(count: 1, ..)) = service.match(edited, "夜间")
  // A move (S3 has no rename: copy, then delete) into a Chinese folder.
  let assert Ok(moved) = service.move(ws, from: doc.path, to: "归档/", actor: "t")
  assert moved.to == "归档/" <> string.drop_start(doc.path, string.length("笔记/"))
  let assert Ok(got) = service.get(ws, moved.to)
  assert got.rev == edited.rev
  let assert Error(_) = service.get(ws, doc.path)
  // Deleted to the trash and back.
  let assert Ok(trashed) = service.delete(ws, moved.to, "t")
  let assert Ok([listed]) = service.trash_list(ws)
  assert listed.name == trashed.name
  let assert Ok(_) = service.trash_restore(ws, trashed.name, "t")
  let assert Ok(_) = service.get(ws, moved.to)
  // A streamed image larger than a part, read back by range.
  let image =
    bit_array.concat([
      <<
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48,
        0x44, 0x52, 0, 0, 0, 3, 0, 0, 0, 2, 8, 6, 0, 0, 0,
      >>,
      ..list.map(support.seq(1, 6), pattern)
    ])
  let assert Ok(up) = asset.begin(ws.storage, 10_000_000)
  let assert <<a:bytes-size(20_000), b:bits>> = image
  let assert Ok(up) = asset.feed(up, a)
  let assert Ok(up) = asset.feed(up, b)
  let assert Ok(stored) = asset.finish(up)
  assert stored.width == Some(3)
  let assert Ok(bytes) =
    ws.storage.read_range(asset.path_of(stored.hash, stored.ext), 8, 8)
  assert bytes == <<0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52>>
  // A restarted server sees the same user and workspace.
  let again = support.services_on(root, "http://127.0.0.1:9")
  let assert Ok([_, _]) =
    workspace.list_mine(
      context.AuthContext(..ctx, store: again.control, services: again),
    )
  assert s3_loopback.stats(lb.server).uploads == 0
  assert s3_loopback.stats(lb.server).bad_signatures == 0
  s3_loopback.stop(lb.server)
}

/// Folders on S3, where a directory is only a key prefix: an empty folder is
/// its marker, a page of one folder is one `delimiter=/` listing whatever
/// lies below it, and a folder moves and goes as on disk.
pub fn folders_test() {
  let #(lb, root) = fresh("kozo")
  let ws =
    Workspace(
      key: "s3-folders-" <> int.to_string(unique_int()),
      storage: port.scoped(root, "workspaces/ws_folders"),
      notify: fn(_) { Nil },
      moved: fn(_) { Ok(Nil) },
      now_ms: fn() { 1_796_627_045_123 },
      index: service.no_index,
    )
  let assert Ok(_) = ws.storage.mkdir_p("")
  let assert Ok(service.Folder("inbox", "inbox")) =
    service.create_folder(ws, at: "Inbox", actor: "t")
  // 3 folders of 10 documents each, 2 documents at the top.
  list.each(support.seq(1, 3), fn(f) {
    list.each(support.seq(1, 10), fn(d) {
      let assert Ok(_) =
        ws.storage.write_atomic(
          "f" <> int.to_string(f) <> "/d" <> int.to_string(d) <> ".md",
          <<"# d\n">>,
        )
    })
  })
  let assert Ok(_) = ws.storage.write_atomic("a.md", <<"# a\n">>)
  let assert Ok(_) = ws.storage.write_atomic("b.md", <<"# b\n">>)
  let before = s3_loopback.stats(lb.server).requests
  let assert Ok(page) =
    service.list_page(ws, folder: "", limit: Some(500), cursor: None)
  // 6 entries at 2 keys a listing page: 3 requests, not one per document.
  assert s3_loopback.stats(lb.server).requests - before == 3
  assert list.map(page.folders, fn(f) { f.path }) == ["f1", "f2", "f3", "inbox"]
  assert list.map(page.docs, fn(e) { e.path }) == ["a.md", "b.md"]
  let assert Ok(service.FolderMoved("f1", "archive/f1", 10)) =
    service.move_folder(ws, from: "f1", to: "archive/f1", actor: "t")
  let assert Ok(service.Page([], moved, None, False)) =
    service.list_page(ws, folder: "archive/f1", limit: None, cursor: None)
  assert list.length(moved) == 10
  let assert Error(port.NotFound) = ws.storage.stat("f1")
  let assert Ok(#(_, 0)) =
    service.delete_folder(ws, at: "inbox", recursive: False, actor: "t")
  let assert Ok(#(_, 10)) =
    service.delete_folder(ws, at: "archive", recursive: True, actor: "t")
  let assert Ok(after) =
    service.list_page(ws, folder: "", limit: None, cursor: None)
  assert list.map(after.folders, fn(f) { f.path }) == ["f2", "f3"]
  assert s3_loopback.stats(lb.server).bad_signatures == 0
  s3_loopback.stop(lb.server)
}

@external(erlang, "erlang", "unique_integer")
fn unique_int() -> Int

pub fn conditional_put_wins_once_and_recovers_lost_reply_test() {
  let #(lb, storage) = fresh("conditional")
  let other = s3.storage(lb.cfg)
  let assert Ok(Nil) = storage.publish("head", port.Absent, <<"parent">>)
  let assert Ok(first) = storage.read_head("head")
  let assert Ok(second) = other.read_head("head")
  assert second == first

  let results = process.new_subject()
  let start = fn(storage: port.Storage, bytes: BitArray) {
    let go = process.new_subject()
    process.send(results, Ok(#(go, bytes)))
    let assert Ok(Nil) = process.receive(go, 1000)
    process.send(
      results,
      Error(storage.publish("head", port.Matching(first.version), bytes)),
    )
  }
  let _ = process.spawn(fn() { start(storage, <<"a">>) })
  let _ = process.spawn(fn() { start(other, <<"b">>) })
  let assert Ok(Ok(#(a, _))) = process.receive(results, 1000)
  let assert Ok(Ok(#(b, _))) = process.receive(results, 1000)
  process.send(a, Nil)
  process.send(b, Nil)
  let assert Ok(Error(one)) = process.receive(results, 1000)
  let assert Ok(Error(two)) = process.receive(results, 1000)
  case one, two {
    Ok(Nil), Error(port.PreconditionFailed) -> Nil
    Error(port.PreconditionFailed), Ok(Nil) -> Nil
    _, _ -> panic as "exactly one conditional PUT must win"
  }

  let assert Ok(current) = other.read_head("head")
  s3_loopback.fail_next(lb.server, 1)
  let assert Error(port.OutcomeUnknown(_)) =
    storage.publish("head", port.Matching(current.version), <<"throttled">>)
  assert other.read_head("head") == Ok(current)

  s3_loopback.drop_next_put(lb.server)
  let requests_before = s3_loopback.stats(lb.server).requests
  let assert Error(port.OutcomeUnknown(_)) =
    storage.publish("head", port.Matching(current.version), <<
      "durable receipt",
    >>)
  assert s3_loopback.stats(lb.server).requests == requests_before + 1
  let assert Ok(recovered) = other.read_head("head")
  assert recovered.bytes == <<"durable receipt">>
  assert storage.publish("head", port.Matching(current.version), <<
      "durable receipt",
    >>)
    == Error(port.PreconditionFailed)
  assert s3_loopback.stats(lb.server).bad_signatures == 0
  s3_loopback.stop(lb.server)
}

pub fn s3_publication_probe_detects_ignored_conditions_test() {
  let #(lb, storage) = fresh("probe")
  let assert Ok(Nil) = port.verify_publication(storage, ".kozo/probes/good")
  s3_loopback.ignore_conditions(lb.server)
  let assert Error(port.IoError(_)) =
    port.verify_publication(storage, ".kozo/probes/invalid")
  assert s3_loopback.keys(lb.server) == []
  s3_loopback.stop(lb.server)
}
