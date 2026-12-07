//// Why an operation did not happen: the `Problem`s operations and sign-in
//// providers answer with, apart from `context` so that providers can name
//// them without depending on the services that hold them.

import kozo/storage/port.{type StorageError}

pub type Problem {
  /// 400
  Invalid(message: String)
  /// 401: no or an unknown, expired or revoked credential.
  Unauthenticated(message: String)
  /// 403: known caller, not allowed (role or token scope).
  Forbidden(message: String)
  /// 404, also for workspaces the caller cannot see.
  Missing(message: String)
  /// 409
  Conflict(message: String)
  /// 502/503: a dependency (a sign-in provider, an SSH server) failed.
  Unavailable(message: String)
}

pub fn storage_problem(e: StorageError) -> Problem {
  case e {
    port.NotFound -> Missing("not found")
    port.PermissionDenied -> Forbidden("the storage refused access")
    port.InvalidPath(m) -> Invalid(m)
    port.AlreadyExists -> Conflict("already exists")
    port.ConnectionFailed(m) -> Unavailable(m)
    port.HostKeyMismatch(expected:, actual:) ->
      Unavailable(
        "host key mismatch: pinned "
        <> expected
        <> ", server offered "
        <> actual,
      )
    port.IoError(m) -> Unavailable(m)
  }
}
