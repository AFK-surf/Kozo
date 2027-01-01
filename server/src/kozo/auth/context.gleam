//// Who is calling and what the server offers them: the `AuthContext` every
//// operation runs with.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/password.{type Password}
import kozo/auth/problem.{type Problem, Forbidden, Unauthenticated}
import kozo/auth/provider.{type AuthProvider}
import kozo/auth/session
import kozo/auth/signing.{type Keyring}
import kozo/events/hubs.{type Hubs}
import kozo/index/index.{type Index}
import kozo/storage/port.{type Storage}
import kozo/store/control.{type Control}
import kozo/store/id
import kozo/store/model.{type Scope, type Token, type User}
import kozo/sync/model as sync

/// Process-wide services, built once at start.  None of them is local
/// state: everything persistent is in `storage`.
pub type Services {
  Services(
    /// The instance storage: `.kozo/` control plane, `workspaces/<id>/`.
    storage: Storage,
    control: Control,
    /// Signs web access tokens and OAuth state; kept in the storage.
    keys: Keyring,
    /// The enabled sign-in providers (`/auth/{id}`), in the order the
    /// sign-in page offers them.  Adding a way to sign in is adding one.
    providers: List(AuthProvider),
    /// The instance password (`POST /auth/password`), when that way to
    /// sign in is enabled (`kozo/auth/password`).
    password: Option(Password),
    /// Lifetime of web access tokens (`kozo_access`), default 15 minutes.
    access_ttl_ms: Int,
    /// Lifetime of web refresh tokens (`kozo_refresh`), default 30 days.
    refresh_ttl_ms: Int,
    /// Where browsers reach this server, without a trailing slash.
    public_url: String,
    /// The event hubs of this process, one per workspace with listeners.
    events: Hubs,
    /// The optional derived index in Redis (`KOZO_REDIS_URL`).
    index: Option(Index),
    /// The largest request body an operation reads (`KOZO_MAX_OP_BODY_BYTES`).
    max_op_body_bytes: Int,
    /// The largest media upload (`KOZO_MAX_ASSET_BYTES`).
    max_asset_bytes: Int,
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
  )
}

/// How the caller authenticated.
pub type Credential {
  Anonymous
  /// A web access token of refresh-token session `sid`.
  WebSession(sid: String, expires_at: Int)
  /// A personal access token.
  PersonalToken(Token)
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

/// Re-read the credential that named this account before continuing an
/// operation across a publication retry or a byte-stream read.
pub fn revalidate(ctx: AuthContext) -> Result(Nil, Problem) {
  use user <- result.try(require_user(ctx))
  use current <- result.try(
    case ctx.via {
      Anonymous -> Ok(False)
      WebSession(sid, _) -> session.revalidate(ctx.store, user.id, sid)
      PersonalToken(original) ->
        control.read(
          ctx.store,
          model.token_path(original.hash),
          model.token_decoder(),
        )
        |> result.map(fn(found) {
          case found {
            Some(token) ->
              token == original
              && token.user_id == user.id
              && !token.revoked
              && { token.expires_at == 0 || token.expires_at > id.now_ms() }
            None -> False
          }
        })
    }
    |> result.map_error(problem.storage_problem),
  )
  case current {
    True -> Ok(Nil)
    False -> Error(Unauthenticated("the credential is no longer current"))
  }
}

pub fn sync_actor(ctx: AuthContext) -> Result(sync.Actor, Problem) {
  use user <- result.map(require_user(ctx))
  sync.Actor(user.id, ctx.token_scopes, fn() { revalidate(ctx) })
}

pub fn anonymous(services: Services) -> AuthContext {
  AuthContext(
    user: None,
    via: Anonymous,
    token_scopes: [],
    store: services.control,
    services:,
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

/// Deadline for a notification connection. The next connection checks current
/// credentials and membership again. An expiring PAT can end the lease sooner.
pub fn event_stream_expires_at(ctx: AuthContext) -> Int {
  case ctx.via {
    WebSession(_, expires_at) -> expires_at
    _ -> credential_deadline(ctx, id.now_ms() + 900_000)
  }
}

/// A delegated request must end no later than the originating credential.
pub fn credential_deadline(ctx: AuthContext, renewal: Int) -> Int {
  case ctx.via {
    WebSession(_, expires_at) -> int.min(renewal, expires_at)
    PersonalToken(token) if token.expires_at > 0 ->
      int.min(renewal, token.expires_at)
    PersonalToken(_) -> renewal
    Anonymous -> id.now_ms()
  }
}
