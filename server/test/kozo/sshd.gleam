//// An in-process OTP SSH/SFTP server for tests, and `OtpSsh` storages on it.

import gleam/int
import gleam/option.{type Option, Some}
import kozo/storage/otp_ssh
import kozo/storage/port.{type Storage}
import kozo/support

pub type Daemon

pub type Server {
  Server(
    daemon: Daemon,
    /// The server's file system root on this machine.
    root: String,
    port: Int,
    host_fp: String,
    /// The authorized client key, OpenSSH format.
    key_text: String,
  )
}

@external(erlang, "kozo_ssh_test_ffi", "start")
fn start_daemon(root: String, public: BitArray) -> #(Daemon, Int, String)

@external(erlang, "kozo_ssh_test_ffi", "stop")
pub fn stop_daemon(d: Daemon) -> Nil

@external(erlang, "kozo_ssh_test_ffi", "authorize")
pub fn authorize(d: Daemon, public: BitArray) -> Nil

/// `#(OpenSSH private key text, raw public key)`.
@external(erlang, "kozo_ssh_test_ffi", "keypair")
pub fn keypair() -> #(String, BitArray)

@external(erlang, "kozo_ssh_test_ffi", "spawn_holder")
pub fn spawn_holder(f: fn() -> Nil) -> Nil

pub fn start() -> Server {
  let root = support.tmp_dir()
  let #(text, public) = keypair()
  let #(daemon, port, fp) = start_daemon(root, public)
  Server(daemon:, root:, port:, host_fp: fp, key_text: text)
}

pub fn stop(s: Server) -> Nil {
  otp_ssh.stop_all()
  stop_daemon(s.daemon)
}

pub fn config(s: Server, pinned: Option(String)) -> otp_ssh.Config {
  let assert Ok(key) = otp_ssh.decode_private_key(s.key_text)
  otp_ssh.config(
    host: "127.0.0.1",
    port: s.port,
    user: "kozo",
    base_path: "/data/kozo",
    pinned_fingerprint: pinned,
    private_key: key,
  )
}

/// The pinned storage at `/data/kozo` of the server, created.
pub fn storage(s: Server) -> Storage {
  let storage =
    otp_ssh.storage(
      "instance-" <> int.to_string(s.port),
      config(s, Some(s.host_fp)),
    )
  let assert Ok(_) = storage.test_connection()
  storage
}
