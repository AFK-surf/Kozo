//// Who is calling and what the server offers them: the `AuthContext` every
//// operation runs with, and the `Problem`s operations answer with.

import gleam/list
import gleam/option.{type Option, None, Some}
import kozo/auth/signing.{type Keyring}
import kozo/events/hubs.{type Hubs}
import kozo/storage/port.{type Storage, type StorageError}
import kozo/store/control.{type Control}
import kozo/store/model.{type Scope, type Token, type User}

/// Process-wide services, built once at start.  None of them is local
/// state: everything persistent is in `storage`.
pub type Services {
  Services(
    /// The instance storage: `.kozo/` control plane, `workspaces/<id>/`.
    storage: Storage,
    control: Control,
    /// Signs web access tokens and OAuth state; kept in the storage.
    keys: Keyring,
    github: GitHub,
    /// Lifetime of web access tokens (`kozo_access`), default 15 minutes.
    access_ttl_ms: Int,
    /// Lifetime of web refresh tokens (`kozo_refresh`), default 30 days.
    refresh_ttl_ms: Int,
    /// Where browsers reach this server, without a trailing slash.
    public_url: String,
    /// The event hubs of this process, one per workspace with listeners.
    events: Hubs,
  )
}

pub type GitHub {
  GitHub(
    client_id: String,
    client_secret: String,
    /// Where GitHub sends the browser back: `<public url>/auth/github/callback`.
    redirect_uri: String,
    authorize_url: String,
    token_url: String,
    api_url: String,
  )
}

pub fn github_defaults(
  client_id: String,
  client_secret: String,
  public_url: String,
) -> GitHub {
  GitHub(
    client_id:,
    client_secret:,
    redirect_uri: public_url <> "/auth/github/callback",
    authorize_url: "https://github.com/login/oauth/authorize",
    token_url: "https://github.com/login/oauth/access_token",
    api_url: "https://api.github.com",
  )
}

pub type AuthContext {
  AuthContext(
    /// `None` for anonymous requests.
    user: Option(User),
    via: Credential,
    /// What the credential allows: every scope for web sessions.
    token_scopes: List(Scope),
    store: Control,
    services: Services,
    /// The storage of a workspace (`workspaces/<id>/` of the instance
    /// storage), by id.  It does not check access: operations use
    /// `kozo/workspace/access.storage`.
    storage_resolver: fn(String) -> Storage,
  )
}

/// How the caller authenticated.
pub type Credential {
  Anonymous
  /// A web access token of refresh-token session `sid`.
  WebSession(sid: String)
  /// A personal access token.
  PersonalToken(Token)
}

/// Why an operation did not happen.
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
  /// 502/503: a dependency (GitHub, an SSH server) failed.
  Unavailable(message: String)
}

/// How an operation is guarded before it runs.
pub type AuthPolicy {
  /// Anyone, signed in or not.
  Public
  /// A signed-in caller whose token carries `scope`.
  Authenticated(scope: Scope)
}

pub fn check(ctx: AuthContext, policy: AuthPolicy) -> Result(User, Problem) {
  case policy, ctx.user {
    _, Some(user) ->
      case policy {
        Public -> Ok(user)
        Authenticated(scope) ->
          case list.contains(ctx.token_scopes, scope) {
            True -> Ok(user)
            False ->
              Error(Forbidden(
                "this token lacks the `" <> scope_name(scope) <> "` scope",
              ))
          }
      }
    _, None -> Error(Unauthenticated("sign in or send a bearer token"))
  }
}

/// The signed-in user, for operations that already passed `check`.
pub fn require_user(ctx: AuthContext) -> Result(User, Problem) {
  case ctx.user {
    Some(u) -> Ok(u)
    None -> Error(Unauthenticated("sign in or send a bearer token"))
  }
}

pub fn anonymous(services: Services) -> AuthContext {
  AuthContext(
    user: None,
    via: Anonymous,
    token_scopes: [],
    store: services.control,
    services:,
    storage_resolver: workspace_storage(services.storage, _),
  )
}

/// `workspaces/<id>/` of the instance storage.
pub fn workspace_storage(root: Storage, workspace_id: String) -> Storage {
  port.scoped(root, model.workspace_files(workspace_id))
}

pub const all_scopes = model.all_scopes

pub fn scope_name(scope: Scope) -> String {
  model.scope_name(scope)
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
