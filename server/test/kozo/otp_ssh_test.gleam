//// `OtpSsh` against a real in-process OTP `ssh:daemon` serving `ssh_sftpd`:
//// key login, host-key pinning and mismatch, the 9 primitives (OTP's
//// sftpd has no posix-rename, so overwrites take the rename fallback),
//// crash recovery of that fallback, streamed writes and the channel
//// semaphore; and `KOZO_STORAGE` parsing.

import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import kozo/sshd
import kozo/storage/instance.{Local, Ssh}
import kozo/storage/otp_ssh
import kozo/storage/port.{
  ConnectionFailed, Entry, HostKeyMismatch, NotFound, Stat,
}
import kozo/storage/s3
import kozo/support
import simplifile

fn paths(r) {
  case r {
    Ok(entries) -> Ok(list.map(entries, fn(e: port.Entry) { e.path }))
    Error(e) -> Error(e)
  }
}

pub fn private_keys_test() {
  let #(text, _) = sshd.keypair()
  let assert Ok(_) = otp_ssh.decode_private_key(text)
  let assert Error(_) = otp_ssh.decode_private_key("not a key")
  let assert Error(_) =
    otp_ssh.decode_private_key(
      "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n",
    )
}

pub fn pinned_host_key_and_primitives_test() {
  let s = sshd.start()
  // Unpinned: ordinary operations refuse; the probe reports the host key.
  let unpinned = otp_ssh.storage("t1", sshd.config(s, None))
  let assert Error(ConnectionFailed(_)) = unpinned.list("")
  assert otp_ssh.probe(sshd.config(s, None)) == Ok(s.host_fp)
  let assert Ok(True) = simplifile.is_directory(s.root <> "/data/kozo")

  let st = sshd.storage(s)
  assert st.test_connection() == Ok(s.host_fp)
  let assert Ok(Nil) = st.mkdir_p("notes/2026")
  let assert Ok(Nil) = st.write_atomic("notes/2026/a.md", <<"hello, world">>)
  assert st.read_all("notes/2026/a.md") == Ok(<<"hello, world">>)
  assert st.read_range("notes/2026/a.md", 7, 5) == Ok(<<"world">>)
  assert st.read_range("notes/2026/a.md", 7, 500) == Ok(<<"world">>)
  assert st.read_range("notes/2026/a.md", 100, 5) == Ok(<<>>)
  // Overwrite: OTP's sftpd refuses rename over a file, so this is the
  // `.kozo-ready-` fallback; nothing temporary is left behind.
  let assert Ok(Nil) = st.write_atomic("notes/2026/a.md", <<"v2">>)
  assert st.read_all("notes/2026/a.md") == Ok(<<"v2">>)
  let assert Ok(names) =
    simplifile.read_directory(s.root <> "/data/kozo/notes/2026")
  assert names == ["a.md"]
  let assert Ok(Stat(size: 2, is_dir: False, mtime_ms: m)) =
    st.stat("notes/2026/a.md")
  assert m > 0
  let assert Ok([Entry(path: "notes", is_dir: True, ..)]) = st.list("")
  let assert Ok([Entry(path: "notes/2026/a.md", is_dir: False, size: 2, ..)]) =
    st.list("notes/2026")
  assert st.read_all("missing.md") == Error(NotFound)
  let assert Error(port.InvalidPath(_)) = st.read_all("../escape")
  let assert Error(port.InvalidPath(_)) = st.write_atomic(".kozo-ready-x", <<>>)
  let assert Ok(Nil) = st.delete("notes/2026/a.md")
  assert st.stat("notes/2026/a.md") == Error(NotFound)
  let assert Ok(Nil) = st.delete("notes/2026")
  assert paths(st.list("")) == Ok(["notes"])
  sshd.stop(s)
}

pub fn sftp_keeps_ordinary_files_and_refuses_publication_test() {
  let server = sshd.start()
  let storage = sshd.storage(server)
  assert storage.publication == port.PublicationUnsupported
  assert storage.publish("record", port.Absent, <<"x">>)
    == Error(port.UnsupportedPublication)
  assert storage.read_head("record") == Error(port.UnsupportedPublication)
  assert port.verify_publication(storage, "probe")
    == Error(port.UnsupportedPublication)
  assert storage.read_all("record") == Error(NotFound)
  let assert Ok(Nil) = storage.write_atomic("record", <<"ordinary">>)
  assert storage.read_all("record") == Ok(<<"ordinary">>)
  sshd.stop(server)
}

pub fn host_key_mismatch_is_refused_test() {
  let s = sshd.start()
  let wrong = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
  let st = otp_ssh.storage("t2", sshd.config(s, Some(wrong)))
  assert st.list("")
    == Error(HostKeyMismatch(expected: wrong, actual: s.host_fp))
  assert st.test_connection()
    == Error(HostKeyMismatch(expected: wrong, actual: s.host_fp))
  sshd.stop(s)
}

pub fn unknown_client_key_is_refused_test() {
  let s = sshd.start()
  let #(other, _) = sshd.keypair()
  let assert Ok(key) = otp_ssh.decode_private_key(other)
  let cfg = otp_ssh.Config(..sshd.config(s, Some(s.host_fp)), private_key: key)
  let assert Error(ConnectionFailed(_)) = otp_ssh.probe(cfg)
  sshd.stop(s)
}

pub fn interrupted_fallback_write_is_completed_test() {
  let s = sshd.start()
  let st = sshd.storage(s)
  let assert Ok(Nil) = st.mkdir_p("d")
  // A crash after `delete old` and before `rename ready -> target`.
  let assert Ok(Nil) =
    simplifile.write_bits(s.root <> "/data/kozo/d/.kozo-ready-n.md", <<"new">>)
  assert st.read_all("d/n.md") == Ok(<<"new">>)
  let assert Ok(names) = simplifile.read_directory(s.root <> "/data/kozo/d")
  assert names == ["n.md"]
  // The same through `list`.
  let assert Ok(Nil) =
    simplifile.write_bits(s.root <> "/data/kozo/d/.kozo-ready-m.md", <<"m">>)
  assert paths(st.list("d")) == Ok(["d/m.md", "d/n.md"])
  sshd.stop(s)
}

pub fn streamed_writes_test() {
  let s = sshd.start()
  let st = sshd.storage(s)
  let assert Ok(h) = st.open_temp_write("uploads")
  list.each(support.seq(1, 64), fn(_) {
    let assert Ok(Nil) = h.write(<<0:size(8192)-unit(8)>>)
  })
  // In flight: invisible.
  assert paths(st.list("uploads")) == Ok([])
  let assert Ok(Nil) = h.commit("assets/ab/abcdef.bin")
  let assert Ok(Stat(size: 524_288, ..)) = st.stat("assets/ab/abcdef.bin")
  let assert Ok(names) =
    simplifile.read_directory(s.root <> "/data/kozo/uploads")
  assert names == []
  // Commit replaces an existing file.
  let assert Ok(h) = st.open_temp_write("uploads")
  let assert Ok(Nil) = h.write(<<"tiny">>)
  let assert Ok(Nil) = h.commit("assets/ab/abcdef.bin")
  assert st.read_all("assets/ab/abcdef.bin") == Ok(<<"tiny">>)
  // Abort leaves nothing.
  let assert Ok(h) = st.open_temp_write("uploads")
  let assert Ok(Nil) = h.write(<<"x">>)
  h.abort()
  let assert Ok([]) = simplifile.read_directory(s.root <> "/data/kozo/uploads")
  // Reserved and escaping targets are refused (and the bytes dropped).
  let assert Ok(h) = st.open_temp_write("uploads")
  let assert Error(port.InvalidPath(_)) = h.commit("../x")
  let assert Ok([]) = simplifile.read_directory(s.root <> "/data/kozo/uploads")
  // The opener dies mid-upload: the temporary file is removed.
  sshd.spawn_holder(fn() {
    let assert Ok(h) = st.open_temp_write("uploads")
    let assert Ok(Nil) = h.write(<<"orphan">>)
    Nil
  })
  support.sleep(500)
  let assert Ok([]) = simplifile.read_directory(s.root <> "/data/kozo/uploads")
  // The channel came back to the pool.
  assert st.read_all("assets/ab/abcdef.bin") == Ok(<<"tiny">>)
  let _ = bit_array.byte_size(<<>>)
  sshd.stop(s)
}

pub fn channels_are_bounded_test() {
  let s = sshd.start()
  let c = otp_ssh.Config(..sshd.config(s, Some(s.host_fp)), max_channels: 2)
  let gate = s.root <> "/release"
  let hold = fn() {
    otp_ssh.with_channel("t3", c, fn() { wait_for(gate, 400) })
  }
  list.each(support.seq(1, 4), fn(_) { sshd.spawn_holder(hold) })
  support.sleep(500)
  // One connection, two channels in use, two callers queued.
  assert otp_ssh.stats("t3")
    == Ok(otp_ssh.Stats(open_channels: 2, lent: 2, waiting: 2, connected: True))
  let assert Ok(Nil) = simplifile.write(gate, "")
  support.sleep(300)
  assert otp_ssh.stats("t3")
    == Ok(otp_ssh.Stats(open_channels: 2, lent: 0, waiting: 0, connected: True))
  sshd.stop(s)
}

fn wait_for(file: String, tries: Int) -> Nil {
  case simplifile.is_file(file), tries {
    Ok(True), _ | _, 0 -> Nil
    _, _ -> {
      support.sleep(10)
      wait_for(file, tries - 1)
    }
  }
}

pub fn instance_storage_urls_test() {
  assert instance.parse("local:///var/lib/kozo") == Ok(Local("/var/lib/kozo"))
  assert instance.parse("ssh://kozo@example.com/srv/kozo")
    == Ok(Ssh("kozo", "example.com", 22, "/srv/kozo"))
  assert instance.parse("ssh://u1@de1.rsync.net:2222/~/kozo")
    == Ok(Ssh("u1", "de1.rsync.net", 2222, "kozo"))
  assert instance.parse("ssh://u@[2001:db8::1]:22/data")
    == Ok(Ssh("u", "2001:db8::1", 22, "/data"))
  let assert Error(_) = instance.parse("ssh://example.com/x")
  let assert Error(_) = instance.parse("ssh://u@h:99999/x")
  let assert Error(_) = instance.parse("ssh://u@h")
  let assert Error(_) = instance.parse("local://")
}

pub fn instance_ssh_storage_test() {
  let s = sshd.start()
  let assert Ok(spec) =
    instance.parse("ssh://kozo@127.0.0.1:" <> int_text(s.port) <> "/srv/kozo")
  // The fingerprint and the key are required; a wrong pin stops the start.
  let assert Error(_) =
    instance.open(spec, Some(s.key_text), None, s3.no_settings)
  let assert Error(_) =
    instance.open(spec, None, Some(s.host_fp), s3.no_settings)
  let assert Error(_) =
    instance.open(
      spec,
      Some(s.key_text),
      Some("SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"),
      s3.no_settings,
    )
  let assert Ok(st) =
    instance.open(spec, Some(s.key_text), Some(s.host_fp), s3.no_settings)
  let assert Ok(Nil) = st.write_atomic("x.md", <<"x">>)
  let assert Ok(<<"x">>) = simplifile.read_bits(s.root <> "/srv/kozo/x.md")
  sshd.stop(s)
}

@external(erlang, "erlang", "integer_to_binary")
fn int_text(i: Int) -> String
