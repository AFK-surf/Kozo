//// Personal access tokens for agents (`Authorization: Bearer`): only
//// `sha256(secret)` and a short prefix are stored, in
//// `.kozo/tokens/<hash>.json`; the secret is shown once, when issued.  The
//// user's record indexes their tokens.

import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{type AuthContext, PersonalToken, WebSession}
import kozo/auth/problem.{type Problem, Forbidden, Invalid, Missing}
import kozo/auth/users
import kozo/store/control.{Keep, Put}
import kozo/store/id
import kozo/store/model.{type Scope, type Token, type User, Token}

/// A token and the one-time secret that authenticates as it.
pub type Issued {
  Issued(token: Token, secret: String)
}

/// The user and token a presented secret stands for, if it is current.
pub fn authenticate(
  ctx: AuthContext,
  secret: String,
) -> Result(#(User, Token), Nil) {
  authenticate_current(ctx, secret) |> result.replace_error(Nil)
}

pub fn authenticate_current(
  ctx: AuthContext,
  secret: String,
) -> Result(#(User, Token), Problem) {
  let unauthorized =
    problem.Unauthenticated("unknown, expired or revoked token")
  use found <- result.try(
    control.read(
      ctx.store,
      model.token_path(id.sha256_hex(secret)),
      model.token_decoder(),
    )
    |> result.map_error(problem.storage_problem),
  )
  case found {
    Some(t) if !t.revoked -> {
      case t.expires_at == 0 || t.expires_at > id.now_ms() {
        True -> {
          use owner <- result.try(users.read(ctx.store, t.user_id))
          use user <- result.map(option.to_result(owner, unauthorized))
          #(user, t)
        }
        False -> Error(unauthorized)
      }
    }
    _ -> Error(unauthorized)
  }
}

/// `token.create`: a new PAT.  Only from a web session, or from a PAT with
/// the `admin` scope, and never with scopes the caller lacks.
pub fn create(
  ctx: AuthContext,
  name: String,
  scopes: List(Scope),
  expires_in_days: Option(Int),
) -> Result(Issued, Problem) {
  issue(ctx, name, scopes, expires_in_days, None)
}

/// Issuance with an operation ID is resumable. Only the request holding
/// the original secret can return it.
pub fn create_once(
  ctx: AuthContext,
  name: String,
  scopes: List(Scope),
  expires_in_days: Option(Int),
  op_id: String,
) -> Result(Issued, Problem) {
  case op_id {
    "" -> Error(Invalid("operation_id must not be empty"))
    _ -> issue(ctx, name, scopes, expires_in_days, Some(op_id))
  }
}

fn issue(
  ctx: AuthContext,
  name: String,
  scopes: List(Scope),
  expires_in_days: Option(Int),
  op_id: Option(String),
) -> Result(Issued, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use _ <- result.try(case ctx.via {
    WebSession(_) -> Ok(Nil)
    PersonalToken(_) ->
      case list.contains(ctx.token_scopes, model.ScopeAdmin) {
        True -> Ok(Nil)
        False ->
          Error(Forbidden(
            "personal access tokens are created from a web session, or with an `admin` token",
          ))
      }
    context.Anonymous -> Error(problem.Unauthenticated("sign in first"))
  })
  let name = string.trim(name)
  use _ <- result.try(case name, scopes {
    "", _ -> Error(Invalid("a token needs a name"))
    _, [] -> Error(Invalid("a token needs at least one scope"))
    _, _ -> Ok(Nil)
  })
  use _ <- result.try(
    case list.all(scopes, list.contains(ctx.token_scopes, _)) {
      True -> Ok(Nil)
      False -> Error(Forbidden("a token cannot grant scopes its creator lacks"))
    },
  )
  use expires_at <- result.try(case expires_in_days {
    None -> Ok(0)
    Some(d) if d > 0 && d <= 3650 -> Ok(id.now_ms() + d * 86_400_000)
    Some(_) -> Error(Invalid("expires_in_days must be between 1 and 3650"))
  })
  let secret = id.secret("kozo_pat")
  let hash = id.sha256_hex(secret)
  let token =
    Token(
      id: model.token_id(hash),
      hash:,
      prefix: string.slice(secret, 0, 14),
      user_id: user.id,
      name:,
      scopes: list.unique(scopes),
      created_at: id.now_ms(),
      expires_at:,
      revoked: False,
    )
  let digest =
    json.array(
      [
        json.string(name),
        json.array(
          list.sort(list.map(token.scopes, model.scope_name), string.compare),
          json.string,
        ),
        json.nullable(expires_in_days, json.int),
      ],
      fn(value) { value },
    )
    |> json.to_string
    |> id.sha256_hex
  use reserved <- result.try(case op_id {
    None -> Ok(token)
    Some(op_id) -> reserve(ctx, user.id, op_id, digest, token)
  })
  use issued <- result.try(publish(ctx, user.id, reserved))
  case issued.hash == hash && !issued.revoked {
    True -> {
      control.audit(
        ctx.store,
        event("token.create", user.id, [
          #("token_id", json.string(token.id)),
          #("name", json.string(name)),
          #(
            "scopes",
            json.array(token.scopes, fn(s) { json.string(model.scope_name(s)) }),
          ),
        ]),
      )
      Ok(Issued(token: issued, secret:))
    }
    False ->
      Error(problem.Conflict(
        "the secret can only be returned once; look up the token, then revoke and replace it",
      ))
  }
}

type Reservation {
  Reservation(digest: String, token: Token)
}

fn reservation_decoder() -> decode.Decoder(Reservation) {
  use digest <- decode.field("digest", decode.string)
  use token <- decode.field("token", model.token_decoder())
  decode.success(Reservation(digest, token))
}

fn reservation_json(reservation: Reservation) -> json.Json {
  json.object([
    #("v", json.int(1)),
    #("digest", json.string(reservation.digest)),
    #("token", model.token_to_json(reservation.token)),
  ])
}

fn reserve(
  ctx: AuthContext,
  user_id: String,
  op_id: String,
  digest: String,
  token: Token,
) -> Result(Token, Problem) {
  control.update(
    ctx.store,
    model.operation_path(user_id, "token_create", op_id),
    reservation_decoder(),
    reservation_json,
    problem.storage_problem,
    fn(found) {
      case found {
        None -> Ok(#(Put(Reservation(digest, token)), token))
        Some(r) if r.digest == digest && r.token.user_id == user_id ->
          Ok(#(Keep, r.token))
        Some(_) ->
          Error(problem.Conflict(
            "operation_id was already used for different parameters",
          ))
      }
    },
  )
}

fn publish(
  ctx: AuthContext,
  user_id: String,
  token: Token,
) -> Result(Token, Problem) {
  // The index is durable before the token can authenticate. A replay
  // resumes the same token hash and cannot undo revocation.
  use _ <- result.try(
    users.update(ctx.store, user_id, fn(u) {
      case list.contains(u.token_hashes, token.hash) {
        True -> Ok(u)
        False ->
          Ok(model.User(..u, token_hashes: [token.hash, ..u.token_hashes]))
      }
    }),
  )
  use _ <- result.try(context.revalidate(ctx))
  control.update(
    ctx.store,
    model.token_path(token.hash),
    model.token_decoder(),
    model.token_to_json,
    problem.storage_problem,
    fn(found) {
      case found {
        None -> Ok(#(Put(token), token))
        Some(current)
          if current.hash == token.hash && current.user_id == user_id
        -> Ok(#(Keep, current))
        Some(_) -> Error(problem.Unavailable("invalid token record"))
      }
    },
  )
}

/// Find a previously issued token without exposing its secret.
pub fn status(ctx: AuthContext, op_id: String) -> Result(Token, Problem) {
  use user <- result.try(context.require_user(ctx))
  use _ <- result.try(context.revalidate(ctx))
  use reservation <- result.try(
    control.read(
      ctx.store,
      model.operation_path(user.id, "token_create", op_id),
      reservation_decoder(),
    )
    |> result.map_error(problem.storage_problem),
  )
  use reservation <- result.try(option.to_result(
    reservation,
    Missing("no such issuance"),
  ))
  use token <- result.try(
    control.read(
      ctx.store,
      model.token_path(reservation.token.hash),
      model.token_decoder(),
    )
    |> result.map_error(problem.storage_problem),
  )
  option.to_result(
    token,
    problem.OutcomeUnknown("issuance reserved; retry the original operation"),
  )
}

/// `token.list`: the caller's tokens, newest first, without secrets.
pub fn list_mine(ctx: AuthContext) -> Result(List(Token), Problem) {
  use user <- result.try(context.require_user(ctx))
  use user <- result.try(read_user(ctx, user.id))
  list.try_fold(user.token_hashes, [], fn(found, hash) {
    use token <- result.map(
      control.read(ctx.store, model.token_path(hash), model.token_decoder())
      |> result.map_error(problem.storage_problem),
    )
    case token {
      Some(t) if !t.revoked && t.user_id == user.id -> [t, ..found]
      _ -> found
    }
  })
  |> result.map(
    list.sort(_, fn(a, b) { int.compare(b.created_at, a.created_at) }),
  )
}

fn read_user(ctx: AuthContext, user_id: String) -> Result(User, Problem) {
  use found <- result.try(users.read(ctx.store, user_id))
  option.to_result(found, problem.Unauthenticated("no such user"))
}

/// `token.revoke`: revoke one of the caller's own tokens at once.
pub fn revoke(ctx: AuthContext, token_id: String) -> Result(Nil, Problem) {
  use user <- result.try(context.require_user(ctx))
  use user <- result.try(read_user(ctx, user.id))
  use hash <- result.try(
    list.find(user.token_hashes, fn(h) { model.token_id(h) == token_id })
    |> result.replace_error(Missing("no such token")),
  )
  use _ <- result.map(
    control.update(
      ctx.store,
      model.token_path(hash),
      model.token_decoder(),
      model.token_to_json,
      problem.storage_problem,
      fn(found) {
        use _ <- result.try(context.revalidate(ctx))
        case found {
          Some(t) if t.user_id == user.id && t.revoked -> Ok(#(Keep, Nil))
          Some(t) if t.user_id == user.id ->
            Ok(#(Put(Token(..t, revoked: True)), Nil))
          _ -> Error(Missing("no such token"))
        }
      },
    ),
  )
  control.audit(
    ctx.store,
    event("token.revoke", user.id, [#("token_id", json.string(token_id))]),
  )
}

/// The scopes a credential carries (web sessions carry all).
pub fn scopes(token: Token) -> List(Scope) {
  token.scopes
}

pub fn to_json(t: Token) -> json.Json {
  json.object([
    #("id", json.string(t.id)),
    #("name", json.string(t.name)),
    #("prefix", json.string(t.prefix)),
    #(
      "scopes",
      json.array(t.scopes, fn(s) { json.string(model.scope_name(s)) }),
    ),
    #("created_at", json.int(t.created_at)),
    #("expires_at", json.int(t.expires_at)),
    #("revoked", json.bool(t.revoked)),
  ])
}

/// One audit event.
pub fn event(
  kind: String,
  actor: String,
  fields: List(#(String, json.Json)),
) -> json.Json {
  json.object([
    #("at", json.int(id.now_ms())),
    #("event", json.string(kind)),
    #("actor", json.string(actor)),
    ..fields
  ])
}
