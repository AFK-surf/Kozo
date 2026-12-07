//// Control-plane entities and their JSON files under `.kozo/` of the
//// instance storage.  Every file carries `"v": schema_version`; changing a
//// field's meaning means bumping it and migrating on read.

import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option}
import gleam/string

pub const schema_version = 1

// ---------------------------------------------------------------- users

pub type User {
  User(
    /// `gh_<github id>`.
    id: String,
    github_id: Int,
    login: String,
    name: String,
    email: String,
    avatar_url: String,
    created_at: Int,
    /// Index of the workspaces the user may belong to.  The workspace's
    /// member list decides; stale entries are skipped.
    workspace_ids: List(String),
    /// Index of the user's personal access tokens (their hashes).
    token_hashes: List(String),
  )
}

pub fn user_id(github_id: Int) -> String {
  "gh_" <> int.to_string(github_id)
}

/// The file of a user id, or `Error` if it is not one.
pub fn user_path(user_id: String) -> Result(String, Nil) {
  case user_id {
    "gh_" <> digits ->
      case int.parse(digits) {
        Ok(n) if n > 0 -> Ok(".kozo/users/" <> int.to_string(n) <> ".json")
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

pub fn user_to_json(u: User) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("id", json.string(u.id)),
    #("github_id", json.int(u.github_id)),
    #("login", json.string(u.login)),
    #("name", json.string(u.name)),
    #("email", json.string(u.email)),
    #("avatar_url", json.string(u.avatar_url)),
    #("created_at", json.int(u.created_at)),
    #("workspace_ids", json.array(u.workspace_ids, json.string)),
    #("token_hashes", json.array(u.token_hashes, json.string)),
  ])
}

pub fn user_decoder() -> Decoder(User) {
  use id <- decode.field("id", decode.string)
  use github_id <- decode.field("github_id", decode.int)
  use login <- decode.field("login", decode.string)
  use name <- decode.field("name", decode.string)
  use email <- decode.field("email", decode.string)
  use avatar_url <- decode.field("avatar_url", decode.string)
  use created_at <- decode.field("created_at", decode.int)
  use workspace_ids <- decode.field("workspace_ids", decode.list(decode.string))
  use token_hashes <- decode.field("token_hashes", decode.list(decode.string))
  decode.success(User(
    id:,
    github_id:,
    login:,
    name:,
    email:,
    avatar_url:,
    created_at:,
    workspace_ids:,
    token_hashes:,
  ))
}

// ---------------------------------------------------------------- tokens

pub type Scope {
  ScopeRead
  ScopeWrite
  ScopeShare
  ScopeAdmin
}

pub const all_scopes = [ScopeRead, ScopeWrite, ScopeShare, ScopeAdmin]

pub fn scope_name(scope: Scope) -> String {
  case scope {
    ScopeRead -> "read"
    ScopeWrite -> "write"
    ScopeShare -> "share"
    ScopeAdmin -> "admin"
  }
}

pub fn parse_scope(name: String) -> Result(Scope, Nil) {
  list.find(all_scopes, fn(s) { scope_name(s) == name })
}

/// A personal access token, `.kozo/tokens/<sha256 hex of the secret>.json`.
/// The secret itself is never stored.
pub type Token {
  Token(
    /// `tok_` and the first 16 hex digits of the hash.
    id: String,
    hash: String,
    /// The first characters of the secret, to recognize it in lists.
    prefix: String,
    user_id: String,
    name: String,
    scopes: List(Scope),
    created_at: Int,
    /// Unix milliseconds, or 0 for never.
    expires_at: Int,
    revoked: Bool,
  )
}

pub fn token_path(hash: String) -> String {
  ".kozo/tokens/" <> hash <> ".json"
}

pub fn token_id(hash: String) -> String {
  "tok_" <> string.slice(hash, 0, 16)
}

pub fn token_to_json(t: Token) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("id", json.string(t.id)),
    #("hash", json.string(t.hash)),
    #("prefix", json.string(t.prefix)),
    #("user_id", json.string(t.user_id)),
    #("name", json.string(t.name)),
    #("scopes", json.array(t.scopes, fn(s) { json.string(scope_name(s)) })),
    #("created_at", json.int(t.created_at)),
    #("expires_at", json.int(t.expires_at)),
    #("revoked", json.bool(t.revoked)),
  ])
}

fn scope_decoder() -> Decoder(Scope) {
  use name <- decode.then(decode.string)
  case parse_scope(name) {
    Ok(s) -> decode.success(s)
    Error(_) -> decode.failure(ScopeRead, "Scope")
  }
}

pub fn token_decoder() -> Decoder(Token) {
  use id <- decode.field("id", decode.string)
  use hash <- decode.field("hash", decode.string)
  use prefix <- decode.field("prefix", decode.string)
  use user_id <- decode.field("user_id", decode.string)
  use name <- decode.field("name", decode.string)
  use scopes <- decode.field("scopes", decode.list(scope_decoder()))
  use created_at <- decode.field("created_at", decode.int)
  use expires_at <- decode.field("expires_at", decode.int)
  use revoked <- decode.field("revoked", decode.bool)
  decode.success(Token(
    id:,
    hash:,
    prefix:,
    user_id:,
    name:,
    scopes:,
    created_at:,
    expires_at:,
    revoked:,
  ))
}

// ---------------------------------------------------------------- sessions

/// A web refresh token, `.kozo/sessions/<sha256 hex of the secret>.json`.
/// Each refresh replaces it (`replaced_by`); presenting a replaced one again
/// means it was stolen, and revokes its whole family.
pub type Session {
  Session(
    sid: String,
    family_id: String,
    user_id: String,
    created_at: Int,
    expires_at: Int,
    revoked: Bool,
    replaced_by: Option(String),
    /// When it was rotated (Unix ms), 0 before.
    rotated_at: Int,
  )
}

pub fn session_path(hash: String) -> String {
  ".kozo/sessions/" <> hash <> ".json"
}

pub fn session_to_json(s: Session) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("sid", json.string(s.sid)),
    #("family_id", json.string(s.family_id)),
    #("user_id", json.string(s.user_id)),
    #("created_at", json.int(s.created_at)),
    #("expires_at", json.int(s.expires_at)),
    #("revoked", json.bool(s.revoked)),
    #("replaced_by", json.nullable(s.replaced_by, json.string)),
    #("rotated_at", json.int(s.rotated_at)),
  ])
}

pub fn session_decoder() -> Decoder(Session) {
  use sid <- decode.field("sid", decode.string)
  use family_id <- decode.field("family_id", decode.string)
  use user_id <- decode.field("user_id", decode.string)
  use created_at <- decode.field("created_at", decode.int)
  use expires_at <- decode.field("expires_at", decode.int)
  use revoked <- decode.field("revoked", decode.bool)
  use replaced_by <- decode.field("replaced_by", decode.optional(decode.string))
  use rotated_at <- decode.optional_field("rotated_at", 0, decode.int)
  decode.success(Session(
    sid:,
    family_id:,
    user_id:,
    created_at:,
    expires_at:,
    revoked:,
    replaced_by:,
    rotated_at:,
  ))
}

/// A sign-in lineage, `.kozo/session_families/<family_id>.json`: revoked on
/// sign-out or on refresh-token reuse, which ends every refresh token
/// descended from that sign-in.
pub type Family {
  Family(family_id: String, user_id: String, revoked: Bool)
}

pub fn family_path(family_id: String) -> String {
  ".kozo/session_families/" <> family_id <> ".json"
}

pub fn family_to_json(f: Family) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("family_id", json.string(f.family_id)),
    #("user_id", json.string(f.user_id)),
    #("revoked", json.bool(f.revoked)),
  ])
}

pub fn family_decoder() -> Decoder(Family) {
  use family_id <- decode.field("family_id", decode.string)
  use user_id <- decode.field("user_id", decode.string)
  use revoked <- decode.field("revoked", decode.bool)
  decode.success(Family(family_id:, user_id:, revoked:))
}

// ---------------------------------------------------------------- workspaces

pub type Role {
  Member
  Admin
  Owner
}

pub fn role_name(role: Role) -> String {
  case role {
    Member -> "member"
    Admin -> "admin"
    Owner -> "owner"
  }
}

pub fn parse_role(name: String) -> Result(Role, Nil) {
  case name {
    "member" -> Ok(Member)
    "admin" -> Ok(Admin)
    "owner" -> Ok(Owner)
    _ -> Error(Nil)
  }
}

fn role_decoder() -> Decoder(Role) {
  use name <- decode.then(decode.string)
  case parse_role(name) {
    Ok(r) -> decode.success(r)
    Error(_) -> decode.failure(Member, "Role")
  }
}

pub type Membership {
  Membership(user_id: String, role: Role, joined_at: Int)
}

pub type Invite {
  Invite(
    id: String,
    /// sha256 hex of the invite secret.
    hash: String,
    role: Role,
    created_by: String,
    created_at: Int,
    expires_at: Int,
  )
}

/// `.kozo/workspaces/<id>.json`; its files live in `workspaces/<id>/`.
pub type Workspace {
  Workspace(
    id: String,
    name: String,
    created_by: String,
    created_at: Int,
    members: List(Membership),
    invites: List(Invite),
  )
}

pub fn workspace_path(id: String) -> String {
  ".kozo/workspaces/" <> id <> ".json"
}

/// Where a workspace's documents and assets live in the instance storage.
pub fn workspace_files(id: String) -> String {
  "workspaces/" <> id
}

pub fn workspace_to_json(w: Workspace) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("id", json.string(w.id)),
    #("name", json.string(w.name)),
    #("created_by", json.string(w.created_by)),
    #("created_at", json.int(w.created_at)),
    #(
      "members",
      json.array(w.members, fn(m) {
        json.object([
          #("user_id", json.string(m.user_id)),
          #("role", json.string(role_name(m.role))),
          #("joined_at", json.int(m.joined_at)),
        ])
      }),
    ),
    #(
      "invites",
      json.array(w.invites, fn(i) {
        json.object([
          #("id", json.string(i.id)),
          #("hash", json.string(i.hash)),
          #("role", json.string(role_name(i.role))),
          #("created_by", json.string(i.created_by)),
          #("created_at", json.int(i.created_at)),
          #("expires_at", json.int(i.expires_at)),
        ])
      }),
    ),
  ])
}

pub fn workspace_decoder() -> Decoder(Workspace) {
  let member = {
    use user_id <- decode.field("user_id", decode.string)
    use role <- decode.field("role", role_decoder())
    use joined_at <- decode.field("joined_at", decode.int)
    decode.success(Membership(user_id:, role:, joined_at:))
  }
  let invite = {
    use id <- decode.field("id", decode.string)
    use hash <- decode.field("hash", decode.string)
    use role <- decode.field("role", role_decoder())
    use created_by <- decode.field("created_by", decode.string)
    use created_at <- decode.field("created_at", decode.int)
    use expires_at <- decode.field("expires_at", decode.int)
    decode.success(Invite(
      id:,
      hash:,
      role:,
      created_by:,
      created_at:,
      expires_at:,
    ))
  }
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use created_by <- decode.field("created_by", decode.string)
  use created_at <- decode.field("created_at", decode.int)
  use members <- decode.field("members", decode.list(member))
  use invites <- decode.field("invites", decode.list(invite))
  decode.success(Workspace(
    id:,
    name:,
    created_by:,
    created_at:,
    members:,
    invites:,
  ))
}

// ---------------------------------------------------------------- shares

/// A public link to one document, `.kozo/shares/<token>.json`.  A document
/// is named by its path in the workspace; a move rewrites the record.
pub type Share {
  Share(
    token: String,
    workspace_id: String,
    path: String,
    created_by: String,
    created_at: Int,
  )
}

pub fn share_path(token: String) -> String {
  ".kozo/shares/" <> token <> ".json"
}

/// The shares of one workspace, `.kozo/workspace_shares/<ws_id>.json`: what
/// makes listing them, and following a moved document, one read.
pub fn workspace_shares_path(workspace_id: String) -> String {
  ".kozo/workspace_shares/" <> workspace_id <> ".json"
}

pub fn share_to_json(s: Share) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("token", json.string(s.token)),
    #("workspace_id", json.string(s.workspace_id)),
    #("path", json.string(s.path)),
    #("created_by", json.string(s.created_by)),
    #("created_at", json.int(s.created_at)),
  ])
}

pub fn share_decoder() -> Decoder(Share) {
  use token <- decode.field("token", decode.string)
  use workspace_id <- decode.field("workspace_id", decode.string)
  use path <- decode.field("path", decode.string)
  use created_by <- decode.field("created_by", decode.string)
  use created_at <- decode.field("created_at", decode.int)
  decode.success(Share(token:, workspace_id:, path:, created_by:, created_at:))
}

pub fn shares_to_json(shares: List(Share)) -> Json {
  json.object([
    #("v", json.int(schema_version)),
    #("shares", json.array(shares, share_to_json)),
  ])
}

pub fn shares_decoder() -> Decoder(List(Share)) {
  decode.at(["shares"], decode.list(share_decoder()))
}
