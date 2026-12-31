import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/string
import gleeunit/should
import kozo/maintenance/backup
import kozo/maintenance/tree
import kozo/mem_storage
import kozo/storage/local_fs
import kozo/storage/port
import kozo/support

pub fn backup_round_trip_and_resume_restore_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(archive_tree, archive) = mem_storage.new()
  let #(_, target) = mem_storage.new()
  mem_storage.plant(
    source_tree,
    ".kozo/workspaces/ws_test.json",
    "{\"members\":[]}",
  )
  mem_storage.plant(
    source_tree,
    "workspaces/ws_test/.sync/receipts/1",
    "accepted",
  )
  mem_storage.plant(
    source_tree,
    "workspaces/ws_test/.sync/history/1",
    "historical",
  )
  let body =
    bit_array.from_string("Raw\r\n\r\n<details> unchanged </details>\r\n")
  let assert Ok(_) = source.mkdir_p("workspaces/ws_test/.trash")
  let assert Ok(_) =
    source.write_atomic("workspaces/ws_test/.trash/old.md", body)
  let assert Ok(_) = source.mkdir_p("workspaces/ws_test/assets")
  let bytes = bit_array.from_string(string.repeat("a", 2_200_000))
  let assert Ok(_) =
    source.write_atomic("workspaces/ws_test/assets/asset.bin", bytes)

  let assert Ok(backup.Created(created)) = backup.create(source, archive)
  backup.verify(archive) |> should.equal(Ok(created))
  mem_storage.largest_chunk(archive_tree) |> should.equal(1_048_576)
  backup.restore(archive, target, fn(_, _) { Error("interrupted finalizer") })
  |> should.equal(Error("interrupted finalizer"))
  backup.ensure_ready(target) |> should.be_error
  let assert Ok(first_state) = target.read_all(".kozo_restore.json")
  backup.restore(archive, target, fn(restored, operation) {
    restored.read_all("workspaces/ws_test/.sync/receipts/1")
    |> should.equal(Ok(<<"accepted">>))
    restored.read_all("workspaces/ws_test/.sync/history/1")
    |> should.equal(Ok(<<"historical">>))
    restored.read_all("workspaces/ws_test/.trash/old.md")
    |> should.equal(Ok(body))
    restored.read_all("workspaces/ws_test/assets/asset.bin")
    |> should.equal(Ok(bytes))
    bit_array.to_string(first_state)
    |> should.be_ok
    |> string.contains(operation)
    |> should.be_true
    Ok(Nil)
  })
  |> should.equal(Ok(created))
  backup.ensure_ready(target) |> should.equal(Ok(Nil))
  backup.restore(archive, target, fn(_, _) { panic as "finalizer replay" })
  |> should.equal(Ok(created))
}

pub fn corrupt_backup_cannot_reserve_destination_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(archive_tree, archive) = mem_storage.new()
  let #(target_tree, target) = mem_storage.new()
  mem_storage.plant(source_tree, "workspaces/ws_test/a.md", "old")
  let assert Ok(_) = backup.create(source, archive)
  mem_storage.plant(archive_tree, "data/workspaces/ws_test/a.md", "new")
  backup.restore(archive, target, fn(_, _) {
    panic as "corrupt backup finalized"
  })
  |> should.be_error
  mem_storage.writes(target_tree) |> should.equal(0)
}

pub fn interrupted_backup_keeps_verified_files_until_retry_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(archive_tree, archive) = mem_storage.new()
  mem_storage.plant(source_tree, "workspaces/ws_test/a.md", "kept")
  let failing =
    port.Storage(..archive, publish: fn(at, expected, bytes) {
      case at, expected {
        "backup.json", port.Matching(_) ->
          Error(port.IoError("interrupted completion write"))
        _, _ -> archive.publish(at, expected, bytes)
      }
    })
  backup.create(source, failing) |> should.be_error
  backup.verify(archive) |> should.be_error
  let first = mem_storage.writes(archive_tree)
  let assert Ok(backup.Created(snapshot)) = backup.create(source, archive)
  backup.verify(archive) |> should.equal(Ok(snapshot))
  mem_storage.writes(archive_tree) |> should.equal(first + 1)
}

pub fn completed_backup_rejects_a_changed_source_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(_, archive) = mem_storage.new()
  mem_storage.plant(source_tree, "workspaces/ws_test/a.md", "old")
  let assert Ok(backup.Created(before)) = backup.create(source, archive)
  backup.create(source, archive)
  |> should.equal(Ok(backup.AlreadyComplete(before)))
  mem_storage.plant(source_tree, "workspaces/ws_test/a.md", "new")
  backup.create(source, archive) |> should.be_error
  backup.verify(archive) |> should.equal(Ok(before))
}

pub fn small_files_are_hashed_and_copied_with_one_bounded_read_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(_, target) = mem_storage.new()
  mem_storage.plant(source_tree, "notes/body.md", "raw\r\n")
  mem_storage.plant(source_tree, "notes/empty.md", "")
  let reads = process.new_subject()
  let counted =
    port.Storage(
      ..source,
      read_all: fn(_) { panic as "small file read without a bound" },
      stat: fn(_) { panic as "small file already had listing metadata" },
      read_range: fn(at, offset, length) {
        process.send(reads, #(at, offset, length))
        source.read_range(at, offset, length)
      },
    )
  let atomic =
    port.Storage(..target, open_temp_write: fn(_) {
      panic as "small file opened a stream"
    })
  let check_reads = fn() {
    assert process.receive(reads, 0) == Ok(#("notes/body.md", 0, 6))
    assert process.receive(reads, 0) == Ok(#("notes/empty.md", 0, 1))
    let assert Error(_) = process.receive(reads, 0)
    Nil
  }
  let assert Ok(manifest) = tree.snapshot(counted, fn(_) { False })
  check_reads()
  assert manifest.files == 2
  assert manifest.bytes == 5
  assert tree.copy(counted, atomic, fn(_) { False }) == Ok(manifest)
  check_reads()
  assert target.read_all("notes/body.md") == Ok(<<"raw\r\n">>)
  assert target.read_all("notes/empty.md") == Ok(<<>>)
}

pub fn small_file_length_drift_fails_before_copying_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(target_tree, target) = mem_storage.new()
  mem_storage.plant(source_tree, "note.md", "old")
  let assert Ok(entries) = source.list("")
  list.each(["ol", "old!"], fn(body) {
    mem_storage.plant(source_tree, "note.md", body)
    let stale = port.Storage(..source, list: fn(_) { Ok(entries) })
    let expected =
      Error(tree.error("note.md", port.IoError("unexpected file size: note.md")))
    assert tree.snapshot(stale, fn(_) { False }) == expected
    assert tree.copy(stale, target, fn(_) { False }) == expected
  })
  assert mem_storage.writes(target_tree) == 0
}

pub fn source_same_length_change_during_copy_prevents_completion_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(_, archive) = mem_storage.new()
  mem_storage.plant(source_tree, "note.md", "old")
  let changed =
    port.Storage(..archive, write_atomic: fn(at, bytes) {
      case at {
        "data/note.md" -> mem_storage.plant(source_tree, "note.md", "new")
        _ -> Nil
      }
      archive.write_atomic(at, bytes)
    })
  assert backup.create(source, changed)
    == Error("tree differs from the approved backup manifest")
  assert archive.read_all("data/note.md") == Ok(<<"old">>)
  backup.verify(archive) |> should.be_error
}

pub fn small_file_copy_preserves_a_foreign_destination_test() {
  let #(source_tree, source) = mem_storage.new()
  let #(target_tree, target) = mem_storage.new()
  mem_storage.plant(source_tree, "note.md", "old")
  mem_storage.plant(target_tree, "note.md", "new")
  assert tree.copy(source, target, fn(_) { False })
    == Error("SHA-256 mismatch: note.md")
  assert target.read_all("note.md") == Ok(<<"new">>)
}

pub fn local_backup_rejects_aliases_and_nested_storage_test() {
  let base = support.tmp_dir()
  let source = base <> "/source"
  let alias = base <> "/alias"
  let archive = base <> "/archive"
  let assert Ok(root) = local_fs.open(source)
  let assert Ok(_) = root.write_atomic("a.md", <<"original">>)
  support.symlink(source, alias)
  disjoint_local(source, alias) |> should.be_error
  disjoint_local(source, alias <> "/new-backup") |> should.be_error
  disjoint_local(source, base) |> should.be_error
  disjoint_local(source, archive) |> should.equal(Ok(Nil))
  root.stat("new-backup") |> should.equal(Error(port.NotFound))
  let assert Ok(Nil) = archive_directory(archive, True)
  let assert Ok(snapshot) = local_fs.open(archive)
  let assert Ok(backup.Created(manifest)) = backup.create(root, snapshot)
  let assert Ok(restored) = local_fs.open(base <> "/restored")
  backup.restore(snapshot, restored, fn(_, _) { Ok(Nil) })
  |> should.equal(Ok(manifest))
  restored.read_all("a.md") |> should.equal(Ok(<<"original">>))
}

@external(erlang, "kozo_maintenance_ffi", "disjoint_local")
fn disjoint_local(a: String, b: String) -> Result(Nil, String)

@external(erlang, "kozo_maintenance_ffi", "archive_directory")
fn archive_directory(path: String, create: Bool) -> Result(Nil, String)
