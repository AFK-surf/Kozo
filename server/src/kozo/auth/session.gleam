//// Web sign-in state: a short-lived stateless access token plus a
//// long-lived refresh token kept (hashed) in the instance storage.
////
//// - `kozo_access` (15 min): `{uid, sid, exp}` signed by the instance key;
////   its signature and expiry are checked before revalidating its family.
//// - `kozo_refresh` (30 days, `Path=/auth`): only its sha256 is stored,
////   in `.kozo/sessions/<hash>.json`.  `POST /auth/refresh` rotates it:
////   the old one is marked revoked and `replaced_by` the new one.  A
////   replaced token presented again means it leaked, so its whole sign-in
////   family is revoked (`.kozo/session_families/<id>.json`).
//// - Sign-out revokes the family.

import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/signing.{type Keyring}
import kozo/storage/port.{type StorageError}
import kozo/store/control.{type Control, Keep, Put}
import kozo/store/id
import kozo/store/model.{Family, Session}

pub const access_cookie = "kozo_access"

pub const refresh_cookie = "kozo_refresh"

/// A rotated refresh token presented again this soon after rotation is a
/// concurrent refresh (two tabs), not a stolen token.
pub const reuse_grace_ms = 10_000

pub type Pair {
  Pair(access: String, refresh: String, sid: String)
}

pub type Access {
  Access(user_id: String, sid: String, expires_at: Int)
}

/// The claims of a current access token.
pub fn check_access(ring: Keyring, token: String) -> Result(Access, Nil) {
  use payload <- result.try(signing.verify(ring, token))
  let decoder = {
    use _ <- decode.field(
      "t",
      decode.string
        |> decode.then(fn(t) {
          case t {
            "access" -> decode.success(Nil)
            _ -> decode.failure(Nil, "access token")
          }
        }),
    )
    use uid <- decode.field("uid", decode.string)
    use sid <- decode.field("sid", decode.string)
    use exp <- decode.field("exp", decode.int)
    decode.success(Access(uid, sid, exp))
  }
  use access <- result.try(
    json.parse(payload, decoder) |> result.replace_error(Nil),
  )
  case access.expires_at > id.now_ms() {
    True -> Ok(access)
    False -> Error(Nil)
  }
}

fn access_token(
  ring: Keyring,
  user_id: String,
  sid: String,
  expires_at: Int,
) -> String {
  signing.sign(
    ring,
    json.to_string(
      json.object([
        #("t", json.string("access")),
        #("uid", json.string(user_id)),
        #("sid", json.string(sid)),
        #("exp", json.int(expires_at)),
      ]),
    ),
  )
}

/// The signed session id includes the family and expiry to let an in-flight
/// operation or SSE stream recheck the credential before another read or
/// publication. Access cookies issued before this format can refresh.
pub fn revalidate(
  c: Control,
  user_id: String,
  sid: String,
) -> Result(Bool, StorageError) {
  case string.split(sid, ".") {
    ["fam_" <> _ as family_id, "sid_" <> _, expiry] -> {
      case int.parse(expiry) {
        Ok(expiry) -> {
          case expiry > id.now_ms() {
            False -> Ok(False)
            True ->
              control.read(
                c,
                model.family_path(family_id),
                model.family_decoder(),
              )
              |> result.map(fn(found) {
                case found {
                  Some(Family(user_id: owner, revoked: False, ..)) ->
                    owner == user_id
                  _ -> False
                }
              })
          }
        }
        Error(_) -> Ok(False)
      }
    }
    _ -> Ok(False)
  }
}

pub type Lifetimes {
  Lifetimes(access_ms: Int, refresh_ms: Int)
}

/// A new sign-in: a new family and its first pair.
pub fn start(
  c: Control,
  ring: Keyring,
  user_id: String,
  ttl: Lifetimes,
) -> Result(Pair, StorageError) {
  let family_id = id.new("fam")
  use _ <- result.try(control.create(
    c,
    model.family_path(family_id),
    model.family_decoder(),
    model.family_to_json,
    Family(family_id:, user_id:, revoked: False),
  ))
  issue(c, ring, user_id, family_id, ttl)
}

fn issue(
  c: Control,
  ring: Keyring,
  user_id: String,
  family_id: String,
  ttl: Lifetimes,
) -> Result(Pair, StorageError) {
  let secret = id.secret("kozo_rt")
  let now = id.now_ms()
  let s =
    Session(
      sid: id.new("sid"),
      family_id:,
      user_id:,
      created_at: now,
      expires_at: now + ttl.refresh_ms,
      revoked: False,
      replaced_by: None,
      rotated_at: 0,
    )
  use _ <- result.map(control.create(
    c,
    model.session_path(id.sha256_hex(secret)),
    model.session_decoder(),
    model.session_to_json,
    s,
  ))
  let expires_at = now + ttl.access_ms
  let sid = family_id <> "." <> s.sid <> "." <> int.to_string(expires_at)
  Pair(
    access: access_token(ring, user_id, sid, expires_at),
    refresh: secret,
    sid:,
  )
}

pub type RefreshError {
  /// Unknown, expired, revoked: sign in again.
  Rejected(reason: String)
  /// Rotated moments ago by a concurrent refresh: the browser already
  /// holds the new pair.
  Superseded
  /// A replaced token came back: the family is now revoked.
  Reused
  StorageFailed(StorageError)
}

/// Rotate a refresh token into a new pair.
pub fn refresh(
  c: Control,
  ring: Keyring,
  secret: String,
  ttl: Lifetimes,
) -> Result(Pair, RefreshError) {
  let hash = id.sha256_hex(secret)
  let path = model.session_path(hash)
  let now = id.now_ms()
  let outcome =
    control.update(
      c,
      path,
      model.session_decoder(),
      model.session_to_json,
      StorageFailed,
      fn(found) {
        case found {
          None -> Error(Rejected("unknown refresh token"))
          // Two tabs refreshing at once present the same token twice: a
          // replay within the grace period is refused, not treated as theft.
          Some(Session(replaced_by: Some(_), ..) as s)
            if now - s.rotated_at < reuse_grace_ms
          -> Error(Superseded)
          Some(Session(replaced_by: Some(_), ..) as s) -> Ok(#(Keep, Error(s)))
          Some(Session(revoked: True, ..)) -> Error(Rejected("revoked"))
          Some(s) if s.expires_at <= now -> Error(Rejected("expired"))
          Some(s) -> {
            use family <- result.try(
              control.read(
                c,
                model.family_path(s.family_id),
                model.family_decoder(),
              )
              |> result.map_error(StorageFailed),
            )
            case family {
              Some(Family(user_id:, revoked: False, ..))
                if user_id == s.user_id
              -> {
                use pair <- result.map(
                  issue(c, ring, s.user_id, s.family_id, ttl)
                  |> result.map_error(StorageFailed),
                )
                #(
                  Put(
                    Session(
                      ..s,
                      revoked: True,
                      replaced_by: Some(pair.sid),
                      rotated_at: now,
                    ),
                  ),
                  Ok(pair),
                )
              }
              _ -> Error(Rejected("signed out"))
            }
          }
        }
      },
    )
  case outcome {
    Ok(Ok(pair)) -> Ok(pair)
    Ok(Error(reused)) -> {
      use _ <- result.try(
        revoke_family(c, reused.family_id) |> result.map_error(StorageFailed),
      )
      Error(Reused)
    }
    Error(e) -> Error(e)
  }
}

/// Sign out the refresh token's whole family (unknown tokens are fine).
pub fn sign_out(
  c: Control,
  secret: String,
) -> Result(Option(String), StorageError) {
  let path = model.session_path(id.sha256_hex(secret))
  use found <- result.try(control.read(c, path, model.session_decoder()))
  case found {
    None -> Ok(None)
    Some(s) -> {
      use _ <- result.try(revoke_family(c, s.family_id))
      use _ <- result.map(
        control.update(
          c,
          path,
          model.session_decoder(),
          model.session_to_json,
          fn(e) { e },
          fn(cur) {
            case cur {
              Some(cur) -> Ok(#(Put(Session(..cur, revoked: True)), Nil))
              None -> Ok(#(Keep, Nil))
            }
          },
        ),
      )
      Some(s.user_id)
    }
  }
}

fn revoke_family(c: Control, family_id: String) -> Result(Nil, StorageError) {
  control.update(
    c,
    model.family_path(family_id),
    model.family_decoder(),
    model.family_to_json,
    fn(e) { e },
    fn(found) {
      case found {
        Some(f) -> Ok(#(Put(Family(..f, revoked: True)), Nil))
        None -> Ok(#(Keep, Nil))
      }
    },
  )
}

pub fn max_age_s(ms: Int) -> String {
  int.to_string(ms / 1000)
}
