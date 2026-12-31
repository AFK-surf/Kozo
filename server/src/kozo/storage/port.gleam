//// Workspace file I/O and conditional record publication through one storage.
////
//// Paths are relative to the workspace root, `/`-separated, without `..`,
//// empty or `.` segments, NUL bytes or a leading `/` (`InvalidPath`
//// otherwise).  `""` names the root itself (for `list`, `stat`, `mkdir_p`).

import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/string

pub type Entry {
  Entry(
    /// Relative to the workspace root (not to the listed directory).
    path: String,
    is_dir: Bool,
    size: Int,
    mtime_ms: Int,
  )
}

pub type Stat {
  Stat(size: Int, mtime_ms: Int, is_dir: Bool)
}

pub type StorageError {
  NotFound
  PermissionDenied
  InvalidPath(String)
  AlreadyExists
  ConnectionFailed(String)
  IoError(String)
  UnsupportedPublication
  PreconditionFailed
  OutcomeUnknown(String)
}

pub type Publication {
  ConditionalHead
  AppendOnly
  PublicationUnsupported
}

/// A backend token obtained with the record's bytes, valid for the same path.
pub opaque type Version {
  Version(String)
}

pub fn version(token: String) -> Version {
  Version(token)
}

pub fn version_token(version: Version) -> String {
  let Version(token) = version
  token
}

pub type Versioned {
  Versioned(bytes: BitArray, version: Version)
}

pub type Expected {
  Absent
  Matching(Version)
}

/// A file being written piece by piece (`open_temp_write`), invisible until
/// `commit`: memory stays constant however large the upload.  Use it from
/// one process at a time; a handle neither committed nor aborted is cleaned
/// up when the process that opened it exits.
pub type WriteHandle {
  WriteHandle(
    /// Append bytes.
    write: fn(BitArray) -> Result(Nil, StorageError),
    /// Make the bytes written so far the file at this path, atomically
    /// replacing any file there; missing parent directories are created.
    /// The handle is finished afterwards, whatever the outcome.
    commit: fn(String) -> Result(Nil, StorageError),
    /// Drop the bytes; the handle is finished.
    abort: fn() -> Nil,
  )
}

pub type Storage {
  Storage(
    /// The direct children of a directory (not recursive), sorted by path.
    /// Internal temporary files of in-flight atomic writes are hidden.
    list: fn(String) -> Result(List(Entry), StorageError),
    stat: fn(String) -> Result(Stat, StorageError),
    /// `read_range(path, offset, length)`: at most `length` bytes from
    /// `offset`; fewer at the end of the file, empty past it.
    read_range: fn(String, Int, Int) -> Result(BitArray, StorageError),
    read_all: fn(String) -> Result(BitArray, StorageError),
    /// Replace the file's contents all at once: readers see the old or the
    /// new bytes, never a mix.  The parent directory must exist.
    write_atomic: fn(String, BitArray) -> Result(Nil, StorageError),
    /// Delete a file or an empty directory.
    delete: fn(String) -> Result(Nil, StorageError),
    /// Create a directory and any missing parents; fine if it exists.
    mkdir_p: fn(String) -> Result(Nil, StorageError),
    /// Check that the storage is reachable and return its description.
    test_connection: fn() -> Result(String, StorageError),
    /// Start a streamed write in directory `prefix` (`""` for the root; it
    /// is created if missing), e.g. to hash an upload while it arrives and
    /// `commit` it to its content address.
    open_temp_write: fn(String) -> Result(WriteHandle, StorageError),
    /// The deployment's supported publication format for a new workspace.
    publication: Publication,
    /// Read both the bytes and the version of a single publication record.
    read_head: fn(String) -> Result(Versioned, StorageError),
    /// Succeed only if the given condition still holds. Publication paths
    /// must be written exclusively through this operation. Record bytes must
    /// identify a unique version on every update to prevent stale matches.
    /// PreconditionFailed means the condition definitively failed. Return
    /// OutcomeUnknown if a write could have arrived without a reliable reply.
    /// Resolve uncertain delivery by reading the authoritative record.
    publish: fn(String, Expected, BitArray) -> Result(Nil, StorageError),
  )
}

/// The part of `root` below `prefix` (a checked relative path such as
/// `workspaces/ws_01J...`), as a `Storage` of its own: paths are relative to
/// the prefix, `list` entries too, and nothing outside it can be named
/// (the path rules forbid `..`, absolute paths and empty segments).
/// `mkdir_p("")` creates the prefix itself.
pub fn scoped(root: Storage, prefix: String) -> Storage {
  // A scoped operation must capture only its delegate. Sending a closure
  // between processes can copy every reference to a captured Storage.
  let Storage(
    list: root_list,
    stat: root_stat,
    read_range: root_read_range,
    read_all: root_read_all,
    write_atomic: root_write_atomic,
    delete: root_delete,
    mkdir_p: root_mkdir_p,
    test_connection:,
    open_temp_write: root_open_temp_write,
    publication:,
    read_head: root_read_head,
    publish: root_publish,
  ) = root
  let under = fn(p: String) {
    case p {
      "" -> prefix
      _ -> prefix <> "/" <> p
    }
  }
  // A bad prefix (say, an unchecked id with `..`) names nothing at all.
  let prefix_ok = prefix != "" && valid(prefix)
  let checked = fn(p: String, next: fn(String) -> Result(a, StorageError)) {
    case prefix_ok, valid(p) {
      False, _ -> Error(InvalidPath("invalid storage prefix: " <> prefix))
      True, True -> next(under(p))
      True, False -> Error(InvalidPath("invalid path: " <> p))
    }
  }
  let record = fn(p: String, next: fn(String) -> Result(a, StorageError)) {
    case p {
      "" -> Error(InvalidPath("the workspace root itself"))
      _ -> checked(p, next)
    }
  }
  let cut = string.length(prefix) + 1
  Storage(
    list: fn(p) {
      use full <- checked(p)
      case root_list(full) {
        Ok(entries) ->
          Ok(
            list.map(entries, fn(e: Entry) {
              Entry(..e, path: string.drop_start(e.path, cut))
            }),
          )
        Error(e) -> Error(e)
      }
    },
    stat: fn(p) { checked(p, root_stat) },
    read_range: fn(p, offset, length) {
      use full <- checked(p)
      root_read_range(full, offset, length)
    },
    read_all: fn(p) { checked(p, root_read_all) },
    write_atomic: fn(p, data) {
      use full <- checked(p)
      root_write_atomic(full, data)
    },
    delete: fn(p) { checked(p, root_delete) },
    mkdir_p: fn(p) { checked(p, root_mkdir_p) },
    test_connection:,
    publication:,
    read_head: fn(p) { record(p, root_read_head) },
    publish: fn(p, expected, data) {
      use full <- record(p)
      root_publish(full, expected, data)
    },
    open_temp_write: fn(p) {
      use full <- checked(p)
      case root_open_temp_write(full) {
        Ok(h) ->
          Ok(
            WriteHandle(..h, commit: fn(target) {
              case valid(target) && target != "" {
                True -> h.commit(under(target))
                False -> {
                  h.abort()
                  Error(InvalidPath("invalid path: " <> target))
                }
              }
            }),
          )
        Error(e) -> Error(e)
      }
    },
  )
}

/// Before enabling strong sync, exercise the deployment against isolated
/// records. The caller supplies a fresh prefix unique to this probe.
pub fn verify_publication(
  root: Storage,
  fresh_prefix: String,
) -> Result(Nil, StorageError) {
  use _ <- result.try(case root.publication {
    PublicationUnsupported -> Error(UnsupportedPublication)
    ConditionalHead | AppendOnly -> Ok(Nil)
  })
  let probe = scoped(root, fresh_prefix)
  use _ <- result.try(probe.mkdir_p(""))
  use _ <- result.try(probe.publish("record", Absent, <<"original">>))
  let result = verify_record(probe)
  let _ = probe.delete("record")
  let _ = probe.delete("")
  result
}

fn verify_record(probe: Storage) -> Result(Nil, StorageError) {
  use old <- result.try(probe.read_head("record"))
  use _ <- result.try(probe_bytes(old, <<"original">>))
  use _ <- result.try(
    probe_rejected(probe_write(probe, Absent, <<"duplicate">>)),
  )
  use _ <- result.try(probe_write(probe, Matching(old.version), <<"updated">>))
  use updated <- result.try(probe.read_head("record"))
  use _ <- result.try(probe_bytes(updated, <<"updated">>))
  use _ <- result.try(
    probe_rejected(probe_write(probe, Matching(old.version), <<"stale">>)),
  )
  use settled <- result.try(probe.read_head("record"))
  case settled == updated {
    True -> Ok(Nil)
    False -> Error(IoError("publication probe did not read a stable record"))
  }
}

fn probe_bytes(
  record: Versioned,
  expected: BitArray,
) -> Result(Nil, StorageError) {
  case record.bytes == expected {
    True -> Ok(Nil)
    False -> Error(IoError("publication probe returned unexpected bytes"))
  }
}

fn probe_write(
  probe: Storage,
  expected: Expected,
  data: BitArray,
) -> Result(Nil, StorageError) {
  case probe.publish("record", expected, data) {
    Error(OutcomeUnknown(_)) if probe.publication == AppendOnly -> {
      // R2 can throttle consecutive requests to the same key in one second.
      // Only the isolated probe writes these bytes. A retry may still reject
      // an uncertain success, in which case the probe fails for this attempt.
      process.sleep(1100)
      probe.publish("record", expected, data)
    }
    outcome -> outcome
  }
}

fn probe_rejected(
  result: Result(Nil, StorageError),
) -> Result(Nil, StorageError) {
  case result {
    Error(PreconditionFailed) -> Ok(Nil)
    Ok(_) -> Error(IoError("storage accepted a write with a false condition"))
    Error(e) -> Error(e)
  }
}

/// The path rules of this module's header, for `scoped` (`kozo/storage/path`
/// has the full checker; this one only gates prefixing).
fn valid(p: String) -> Bool {
  case p {
    "" -> True
    "/" <> _ -> False
    _ ->
      !string.contains(p, "\u{0}")
      && !string.contains(p, "\\")
      && all_segments_ok(string.split(p, "/"))
  }
}

fn all_segments_ok(segments: List(String)) -> Bool {
  case segments {
    [] -> True
    ["", ..] | [".", ..] | ["..", ..] -> False
    [_, ..rest] -> all_segments_ok(rest)
  }
}
