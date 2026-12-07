//// `OtpSsh`: a `Storage` on an SFTP server through OTP `:ssh` and
//// `:ssh_sftp` only, never a remote shell, so it also works on hosts such as
//// rsync.net (DESIGN.md D8–D11).  See `kozo_ssh_ffi.erl` for the connection
//// process: one SSH connection per workspace, a bounded set of SFTP
//// channels lent to callers (the rest queue), keepalive and reconnection.
////
//// Every connection authenticates with the configured private key only and
//// requires the server's host key to match the pinned fingerprint
//// (`HostKeyMismatch` otherwise).  Ordinary operations refuse to connect
//// without a pinned fingerprint; `probe` without one reports the server's
//// (`kozo ssh-fingerprint`).

import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/storage/path
import kozo/storage/port.{type Entry, type Stat, type Storage, type StorageError}

/// A private key as OTP `public_key` holds it (Ed25519, ECDSA or RSA).
pub type PrivateKey

/// Read an unencrypted private key as `ssh-keygen` writes it (OpenSSH or
/// PEM format).
@external(erlang, "kozo_ssh_ffi", "decode_private_key")
pub fn decode_private_key(text: String) -> Result(PrivateKey, String)

pub type Config {
  Config(
    host: String,
    port: Int,
    user: String,
    /// The workspace directory on the server: absolute, or relative to the
    /// login directory.
    base_path: String,
    pinned_fingerprint: Option(String),
    private_key: PrivateKey,
    /// Concurrent SFTP channels on the one connection.
    max_channels: Int,
    /// `False` forces the rename fallback for servers without
    /// `posix-rename@openssh.com` (tests exercise it this way).
    posix_rename: Bool,
  )
}

pub fn config(
  host host: String,
  port port: Int,
  user user: String,
  base_path base_path: String,
  pinned_fingerprint pinned_fingerprint: Option(String),
  private_key private_key: PrivateKey,
) -> Config {
  Config(
    host:,
    port:,
    user:,
    base_path:,
    pinned_fingerprint:,
    private_key:,
    max_channels: 4,
    posix_rename: True,
  )
}

/// The storage of workspace `workspace_id`.  Connections are opened on first
/// use and shared by every `Storage` built for the same workspace; a changed
/// configuration (pin, key) replaces the connection.
pub fn storage(workspace_id: String, cfg: Config) -> Storage {
  ensure_started()
  let c = cfg_map(cfg)
  port.Storage(
    list: fn(p) {
      use p <- result.try(path.check(p))
      on(workspace_id, c, p, sftp_list)
    },
    stat: fn(p) {
      use p <- result.try(path.check(p))
      on(workspace_id, c, p, sftp_stat)
    },
    read_range: fn(p, offset, length) {
      use p <- result.try(path.check_child(p))
      case offset < 0 || length < 0 {
        True -> Error(port.InvalidPath("negative offset or length"))
        False ->
          on(workspace_id, c, p, fn(ch, target) {
            sftp_read_range(ch, target, offset, length)
          })
      }
    },
    read_all: fn(p) {
      use p <- result.try(path.check_child(p))
      on(workspace_id, c, p, sftp_read_all)
    },
    write_atomic: fn(p, data) {
      use p <- result.try(path.check_child(p))
      case is_reserved(p) {
        True -> Error(port.InvalidPath("reserved file name: " <> p))
        False ->
          on(workspace_id, c, p, fn(ch, target) {
            sftp_write_atomic(ch, target, data, c)
          })
      }
    },
    delete: fn(p) {
      use p <- result.try(path.check_child(p))
      on(workspace_id, c, p, sftp_delete)
    },
    mkdir_p: fn(p) {
      use p <- result.try(path.check(p))
      on(workspace_id, c, p, sftp_mkdir_p)
    },
    test_connection: fn() { probe(cfg) },
    open_temp_write: fn(dir) {
      use dir <- result.try(path.check(dir))
      use h <- result.map(open_temp_write(workspace_id, c, dir))
      port.WriteHandle(
        write: fn(data) { temp_write(h, data) },
        commit: fn(target) {
          let checked = {
            use target <- result.try(path.check_child(target))
            case is_reserved(target) {
              True -> Error(port.InvalidPath("reserved file name: " <> target))
              False -> Ok(target)
            }
          }
          case checked {
            Ok(target) -> temp_commit(h, target)
            Error(e) -> {
              temp_abort(h)
              Error(e)
            }
          }
        },
        abort: fn() { temp_abort(h) },
      )
    },
  )
}

type TempFile

@external(erlang, "kozo_ssh_ffi", "open_temp_write")
fn open_temp_write(
  workspace_id: String,
  cfg: CfgMap,
  dir: String,
) -> Result(TempFile, StorageError)

@external(erlang, "kozo_ssh_ffi", "temp_write")
fn temp_write(h: TempFile, data: BitArray) -> Result(Nil, StorageError)

@external(erlang, "kozo_ssh_ffi", "temp_commit")
fn temp_commit(h: TempFile, target: String) -> Result(Nil, StorageError)

@external(erlang, "kozo_ssh_ffi", "temp_abort")
fn temp_abort(h: TempFile) -> Nil

fn on(
  workspace_id: String,
  c: CfgMap,
  rel: String,
  op: fn(Channel, Target) -> Result(a, StorageError),
) -> Result(a, StorageError) {
  run(workspace_id, c, fn(ch, base) { op(ch, #(base, rel)) })
}

/// Open a fresh connection, check (or, unpinned, learn) the host key, make
/// sure the base directory exists, and return the `SHA256:` fingerprint.
pub fn probe(cfg: Config) -> Result(String, StorageError) {
  ffi_probe(cfg_map(cfg))
}

pub type Stats {
  Stats(open_channels: Int, lent: Int, waiting: Int, connected: Bool)
}

/// The connection process of a workspace: channels open, lent and callers
/// queued for one.  `Error` when it has none.
@external(erlang, "kozo_ssh_ffi", "stats")
pub fn stats(workspace_id: String) -> Result(Stats, Nil)

/// Run `op` while holding one of the workspace's SFTP channels (tests use it
/// to observe the channel limit).
@internal
pub fn with_channel(workspace_id: String, cfg: Config, op: fn() -> a) -> a {
  ensure_started()
  run(workspace_id, cfg_map(cfg), fn(_, _) { Ok(op()) })
  |> result.lazy_unwrap(fn() { panic as "no SFTP channel" })
}

/// The supervisor of the connection processes, for the application tree.
@external(erlang, "kozo_ssh_ffi", "start_sup_link")
pub fn start_supervisor() -> Result(Pid, Dynamic)

/// Close the connection of one workspace, if it has one.
@external(erlang, "kozo_ssh_ffi", "disconnect")
pub fn disconnect(workspace_id: String) -> Nil

/// Close every workspace connection.
@external(erlang, "kozo_ssh_ffi", "stop_all")
pub fn stop_all() -> Nil

fn is_reserved(p: String) -> Bool {
  case base_name(p) {
    ".kozo-" <> _ -> True
    _ -> False
  }
}

@external(erlang, "filename", "basename")
fn base_name(p: String) -> String

type CfgMap

type Channel

type Target =
  #(String, String)

fn cfg_map(cfg: Config) -> CfgMap {
  make_map([
    #(atom("host"), coerce(cfg.host)),
    #(atom("port"), coerce(cfg.port)),
    #(atom("user"), coerce(cfg.user)),
    #(atom("base_path"), coerce(cfg.base_path)),
    #(atom("pinned"), case cfg.pinned_fingerprint {
      Some(fp) -> coerce(fp)
      None -> atom("undefined")
    }),
    #(atom("private_key"), coerce(cfg.private_key)),
    #(atom("max_channels"), coerce(cfg.max_channels)),
    #(atom("posix_rename"), coerce(cfg.posix_rename)),
  ])
}

@external(erlang, "maps", "from_list")
fn make_map(pairs: List(#(Dynamic, Dynamic))) -> CfgMap

@external(erlang, "erlang", "binary_to_atom")
fn atom(name: String) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(a: a) -> Dynamic

@external(erlang, "kozo_ssh_ffi", "ensure_started")
fn ensure_started() -> Nil

@external(erlang, "kozo_ssh_ffi", "run")
fn run(
  workspace_id: String,
  cfg: CfgMap,
  op: fn(Channel, String) -> Result(a, StorageError),
) -> Result(a, StorageError)

@external(erlang, "kozo_ssh_ffi", "probe")
fn ffi_probe(cfg: CfgMap) -> Result(String, StorageError)

@external(erlang, "kozo_ssh_ffi", "list")
fn sftp_list(ch: Channel, target: Target) -> Result(List(Entry), StorageError)

@external(erlang, "kozo_ssh_ffi", "stat")
fn sftp_stat(ch: Channel, target: Target) -> Result(Stat, StorageError)

@external(erlang, "kozo_ssh_ffi", "read_range")
fn sftp_read_range(
  ch: Channel,
  target: Target,
  offset: Int,
  length: Int,
) -> Result(BitArray, StorageError)

@external(erlang, "kozo_ssh_ffi", "read_all")
fn sftp_read_all(ch: Channel, target: Target) -> Result(BitArray, StorageError)

@external(erlang, "kozo_ssh_ffi", "write_atomic")
fn sftp_write_atomic(
  ch: Channel,
  target: Target,
  data: BitArray,
  cfg: CfgMap,
) -> Result(Nil, StorageError)

@external(erlang, "kozo_ssh_ffi", "delete")
fn sftp_delete(ch: Channel, target: Target) -> Result(Nil, StorageError)

@external(erlang, "kozo_ssh_ffi", "mkdir_p")
fn sftp_mkdir_p(ch: Channel, target: Target) -> Result(Nil, StorageError)
