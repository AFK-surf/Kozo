//// The stateless control plane: entities live only in the instance
//// storage, so a fresh server (nothing but the storage) sees everything,
//// on `LocalFs` and on `OtpSsh`; read-modify-write cycles of this node are
//// serialized.

import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/sshd
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/control.{Keep, Put, Remove}
import kozo/store/model
import kozo/support
import kozo/workspace/workspace

fn counter_decoder() {
  decode.at(["n"], decode.int)
}

fn counter_json(n: Int) {
  json.object([#("n", json.int(n))])
}

fn exercise(storage: Storage) -> Nil {
  let c = control.new(storage)
  assert control.read(c, ".kozo/things/a.json", counter_decoder()) == Ok(None)
  let assert Ok(Nil) = control.write(c, ".kozo/things/a.json", counter_json(1))
  let assert Ok(Nil) = control.write(c, ".kozo/things/b.json", counter_json(2))
  assert control.read(c, ".kozo/things/a.json", counter_decoder())
    == Ok(Some(1))
  let assert Ok(names) = control.names(c, ".kozo/things")
  assert list.sort(names, fn(a, b) { string_compare(a, b) }) == ["a", "b"]
  assert control.names(c, ".kozo/none") == Ok([])

  // A second instance on the same storage (a restart, or a replica) sees
  // every write at once: nothing is cached.
  let other = control.new(storage)
  assert control.read(other, ".kozo/things/b.json", counter_decoder())
    == Ok(Some(2))
  let assert Ok(Nil) =
    control.write(other, ".kozo/things/b.json", counter_json(3))
  assert control.read(c, ".kozo/things/b.json", counter_decoder())
    == Ok(Some(3))

  // Concurrent updates of one entity in this node are serialized: 20
  // writers at once, each reporting back when its update has returned, and
  // no increment is lost. The count is read only once all of them answered
  // (no polling of the storage beside the writers: the lock's retries can
  // take seconds on a slow runner).
  let done = process.new_subject()
  list.each(support.seq(1, 20), fn(_) {
    sshd.spawn_holder(fn() { process.send(done, bump(c)) })
  })
  list.each(support.seq(1, 20), fn(_) {
    assert process.receive(done, 30_000) == Ok(Ok(Nil))
  })
  assert control.read(c, ".kozo/things/a.json", counter_decoder())
    == Ok(Some(21))

  // `update` decisions: keep, remove; errors pass through untouched.
  assert update(c, fn(_) { Ok(#(Keep, "kept")) }) == Ok("kept")
  assert update(c, fn(_) { Error("no") }) == Error("no")
  assert update(c, fn(_) { Ok(#(Remove, "gone")) }) == Ok("gone")
  assert control.read(c, ".kozo/things/a.json", counter_decoder()) == Ok(None)
  let assert Ok(Nil) = control.remove(c, ".kozo/things/a.json")

  // Corrupt files are errors, not silently empty.
  let assert Ok(Nil) = storage.write_atomic(".kozo/things/b.json", <<"{">>)
  let assert Error(port.IoError(_)) =
    control.read(c, ".kozo/things/b.json", counter_decoder())
  Nil
}

fn bump(c) {
  control.update(
    c,
    ".kozo/things/a.json",
    counter_decoder(),
    counter_json,
    fn(_) { "storage" },
    fn(found) {
      case found {
        Some(n) -> Ok(#(Put(n + 1), Nil))
        None -> Error("missing")
      }
    },
  )
}

fn update(c, decide) {
  control.update(
    c,
    ".kozo/things/a.json",
    counter_decoder(),
    counter_json,
    fn(_) { "storage" },
    decide,
  )
}

fn string_compare(a: String, b: String) {
  string.compare(a, b)
}

pub fn entities_on_local_fs_test() {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  exercise(storage)
}

pub fn entities_on_otp_ssh_test() {
  let s = sshd.start()
  exercise(sshd.storage(s))
  sshd.stop(s)
}

/// The whole control plane over SFTP: sign in, workspaces, invites, then a
/// fresh server on the same storage serves all of it.
pub fn control_plane_restarts_from_ssh_storage_test() {
  let s = sshd.start()
  let storage = sshd.storage(s)
  let services = support.services_on(storage, "http://127.0.0.1:9")
  let pair = support.sign_in(services, 1, "lin")
  let lin = support.ctx(services, pair)
  let assert Ok(ws) = workspace.create(lin, "Remote")
  let kai_pair = support.sign_in(services, 2, "kai")
  let assert Ok(#(_, secret)) =
    workspace.create_invite(lin, ws.id, model.Member, 600)
  let assert Ok(_) =
    workspace.accept_invite(support.ctx(services, kai_pair), secret)

  let restarted = support.services_on(storage, "http://127.0.0.1:9")
  let kai = support.ctx(restarted, kai_pair)
  let assert Ok(#(again, _)) = workspace.get(kai, ws.id)
  assert again.name == "Remote"
  assert list.length(again.members) == 2
  sshd.stop(s)
}
