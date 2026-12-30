//// Personal access tokens for agents (`Authorization: Bearer`): only
//// `sha256(secret)` and a short prefix are stored, in
//// `.kozo/tokens/<hash>.json`; the secret is shown once, when issued.  The
//// user's record indexes their tokens.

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
) -> Result(#(User, Token), Problem) {
  let unknown = problem.Unauthenticated("unknown, expired or revoked token")
  let hash = id.sha256_hex(secret)
  use found <- result.try(
    control.read(ctx.store, model.token_path(hash), model.token_decoder())
    |> result.map_error(problem.storage_problem),
  )
  case found {
    Some(t) if !t.revoked ->
      case t.expires_at == 0 || t.expires_at > id.now_ms() {
        True ->
          users.current(ctx.store, t.user_id) |> result.map(fn(u) { #(u, t) })
        False -> Error(unknown)
      }
    _ -> Error(unknown)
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
  use user <- result.try(context.require_user(ctx))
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
  // Index first: a crash in between leaves an index entry that is skipped,
  // never a working token the user cannot see or revoke.
  use _ <- result.try(
    users.update(ctx.store, user.id, fn(u) {
      Ok(model.User(..u, token_hashes: [hash, ..u.token_hashes]))
    }),
  )
  use _ <- result.map(
    control.write(ctx.store, model.token_path(hash), model.token_to_json(token))
    |> result.map_error(problem.storage_problem),
  )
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
  Issued(token:, secret:)
}

/// `token.list`: the caller's tokens, newest first, without secrets.
pub fn list_mine(ctx: AuthContext) -> Result(List(Token), Problem) {
  use user <- result.try(context.require_user(ctx))
  use user <- result.try(users.current(ctx.store, user.id))
  use found <- result.map(
    list.try_map(user.token_hashes, fn(hash) {
      control.read(ctx.store, model.token_path(hash), model.token_decoder())
      |> result.map_error(problem.storage_problem)
    }),
  )
  option.values(found)
  |> list.filter(fn(t) { !t.revoked })
  |> list.sort(fn(a, b) { int.compare(b.created_at, a.created_at) })
}

/// `token.revoke`: revoke one of the caller's own tokens at once.
pub fn revoke(ctx: AuthContext, token_id: String) -> Result(Nil, Problem) {
  use user <- result.try(context.require_user(ctx))
  use user <- result.try(users.current(ctx.store, user.id))
  use hash <- result.try(
    list.find(user.token_hashes, fn(h) { model.token_id(h) == token_id })
    |> result.replace_error(Missing("no such token")),
  )
  use _ <- result.try(
    control.update(
      ctx.store,
      model.token_path(hash),
      model.token_decoder(),
      model.token_to_json,
      problem.storage_problem,
      fn(found) {
        case found {
          Some(t) -> Ok(#(Put(Token(..t, revoked: True)), Nil))
          None -> Ok(#(Keep, Nil))
        }
      },
    ),
  )
  use _ <- result.map(
    users.update(ctx.store, user.id, fn(u) {
      Ok(
        model.User(
          ..u,
          token_hashes: list.filter(u.token_hashes, fn(h) { h != hash }),
        ),
      )
    }),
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
