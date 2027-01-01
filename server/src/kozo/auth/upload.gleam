//// A short-lived authorization to supply one missing operation argument.
//// Any replica can redeem it. Only the original credential reference travels.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import kozo/auth/context.{type AuthContext, type Services, AuthContext}
import kozo/auth/problem.{type Problem, Invalid, Unauthenticated}
import kozo/auth/signing
import kozo/auth/tokens
import kozo/auth/users
import kozo/store/id

pub const path = "/api/v1/mcp/upload"

/// Leave time for a local transfer and retry, capped by the signing credential.
const lifetime_ms = 300_000

/// Keep the whole URL within the interoperable HTTP URI length (RFC 9110 §4.1).
const max_url_bytes = 8000

const invalid = Unauthenticated("Invalid or expired upload URL.")

pub opaque type Ticket {
  Ticket(
    expires: Int,
    user_id: String,
    credential: String,
    operation: String,
    args: Dict(String, Dynamic),
  )
}

// The input is a map decoded by OTP json:decode (gleam_json). Encode that
// same JSON subtree without changing nulls, integer revisions or Unicode.
@external(erlang, "json", "encode")
fn metadata(args: Dict(String, Dynamic)) -> Json

pub fn issue(
  ctx: AuthContext,
  operation: String,
  args: Dict(String, Dynamic),
) -> Result(Json, Problem) {
  use user <- result.try(context.require_user(ctx))
  use credential <- result.try(case ctx.via {
    context.PersonalToken(token) -> Ok("pat:" <> token.hash)
    context.WebSession(sid, _) -> Ok("session:" <> sid)
    context.Anonymous -> Error(invalid)
  })
  use _ <- result.try(case uri.parse(ctx.services.public_url) {
    Ok(uri.Uri(
      scheme: Some(scheme),
      host: Some(host),
      userinfo: None,
      fragment: None,
      query: None,
      ..,
    ))
      if host != "" && { scheme == "http" || scheme == "https" }
    -> Ok(Nil)
    _ ->
      Error(problem.Unavailable(
        "Set KOZO_PUBLIC_URL to the public HTTP(S) origin.",
      ))
  })
  let now = id.now_ms()
  let expires = context.credential_deadline(ctx, now + lifetime_ms)
  let claims =
    json.object([
      #("expires", json.int(expires)),
      #("user", json.string(user.id)),
      #("credential", json.string(credential)),
      #("operation", json.string(operation)),
      #("args", metadata(args)),
    ])
  // A distinct prefix outside JSON keeps this separate from access, OAuth
  // and paging tokens even if a decoder ignores unknown fields.
  let ticket =
    signing.sign(ctx.services.keys, "mcp-upload-v1:" <> json.to_string(claims))
  let url = ctx.services.public_url <> path <> "?ticket=" <> ticket
  case expires <= now, string.code_unit_size(url) > max_url_bytes {
    True, _ -> Error(invalid)
    _, True -> Error(Invalid("Upload metadata is too large for an HTTP URL."))
    _, _ ->
      Ok(
        json.object([
          #("url", json.string(url)),
          #("method", json.string("PUT")),
          #("expires_at_ms", json.int(expires)),
        ]),
      )
  }
}

pub fn verify(services: Services, ticket: String) -> Result(Ticket, Problem) {
  let claims = {
    use expires <- decode.field("expires", decode.int)
    use uid <- decode.field("user", decode.string)
    use ref <- decode.field("credential", decode.string)
    use op <- decode.field("operation", decode.string)
    use args <- decode.field("args", decode.dict(decode.string, decode.dynamic))
    decode.success(Ticket(expires, uid, ref, op, args))
  }
  case signing.verify(services.keys, ticket) {
    Ok("mcp-upload-v1:" <> payload) -> {
      let now = id.now_ms()
      case json.parse(payload, claims) {
        Ok(t) if t.expires > now -> Ok(t)
        _ -> Error(invalid)
      }
    }
    _ -> Error(invalid)
  }
}

pub fn current(ticket: Ticket) -> Result(Nil, Problem) {
  case ticket.expires > id.now_ms() {
    True -> Ok(Nil)
    False -> Error(invalid)
  }
}

/// The operation revalidates this credential and workspace membership
/// at the same points as a REST write.
pub fn redeem(
  services: Services,
  ticket: Ticket,
) -> Result(#(AuthContext, String, Dict(String, Dynamic)), Problem) {
  let ctx = context.anonymous(services)
  use current <- result.map(case ticket.credential {
    "pat:" <> hash -> {
      use #(user, token) <- result.try(tokens.by_hash(ctx, hash))
      case user.id == ticket.user_id {
        True ->
          Ok(
            AuthContext(
              ..ctx,
              user: Some(user),
              via: context.PersonalToken(token),
              token_scopes: token.scopes,
            ),
          )
        False -> Error(invalid)
      }
    }
    "session:" <> sid -> {
      use user <- result.try(users.current(ctx.store, ticket.user_id))
      let current =
        AuthContext(
          ..ctx,
          user: Some(user),
          via: context.WebSession(sid, ticket.expires),
          token_scopes: context.all_scopes,
        )
      use _ <- result.map(context.revalidate(current))
      current
    }
    _ -> Error(invalid)
  })
  #(current, ticket.operation, ticket.args)
}
