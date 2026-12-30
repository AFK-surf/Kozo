//// Every user-facing capability, declared once (AGENTS.md §1.4).
////
//// REST routing, the OpenAPI 3.1 document and the MCP tools are all
//// projections of `all()`, and each of them executes the operation's own
//// `run`.  Adding a capability means adding one entry here.

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http.{type Method, Delete, Get, Patch, Post, Put}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{
  type AuthContext, type AuthPolicy, Authenticated, Public,
}
import kozo/auth/password
import kozo/auth/problem.{type Problem}
import kozo/auth/provider
import kozo/auth/tokens
import kozo/auth/users
import kozo/doc/markdown
import kozo/doc/service
import kozo/events/hubs
import kozo/index/index
import kozo/index/reconcile
import kozo/media/asset
import kozo/media/http as media_http
import kozo/media/transfer
import kozo/media/zip
import kozo/share/share
import kozo/share/store as share_store
import kozo/store/model
import kozo/version
import kozo/workspace/access
import kozo/workspace/workspace

pub type Type {
  Str
  Int
  Bool
  StrList
  /// Any other shape, as its JSON Schema.
  Schema(Json)
}

pub type Location {
  /// A `{name}` segment of `Op.path`.
  Path
  Query
  Body
}

pub type Param {
  Param(
    name: String,
    location: Location,
    schema: Type,
    required: Bool,
    description: String,
  )
}

pub type Failure {
  InvalidArgument(message: String)
  Unauthenticated(message: String)
  Forbidden(message: String)
  NotFound(message: String)
  Conflict(message: String)
  Unavailable(message: String)
  /// Any other refusal, with what the caller needs to act on it (the
  /// current file on a stale write, the edit that did not match).
  Rejected(status: Int, code: String, message: String, details: Json)
}

pub fn from_problem(p: Problem) -> Failure {
  case p {
    problem.Invalid(m) -> InvalidArgument(m)
    problem.Unauthenticated(m) -> Unauthenticated(m)
    problem.Forbidden(m) -> Forbidden(m)
    problem.Missing(m) -> NotFound(m)
    problem.Conflict(m) -> Conflict(m)
    problem.Unavailable(m) -> Unavailable(m)
  }
}

/// HTTP status and stable error code of a failure.
pub fn failure_status(f: Failure) -> #(Int, String, String) {
  case f {
    InvalidArgument(m) -> #(400, "invalid_argument", m)
    Unauthenticated(m) -> #(401, "unauthenticated", m)
    Forbidden(m) -> #(403, "forbidden", m)
    NotFound(m) -> #(404, "not_found", m)
    Conflict(m) -> #(409, "conflict", m)
    Unavailable(m) -> #(503, "unavailable", m)
    Rejected(status:, code:, message:, ..) -> #(status, code, message)
  }
}

/// What a failure carries besides its message, as the `details` of the
/// error body.
pub fn failure_details(f: Failure) -> Option(Json) {
  case f {
    Rejected(details:, ..) -> Some(details)
    _ -> None
  }
}

/// Decoded arguments by parameter name, whichever transport they came from.
pub type Args =
  Dict(String, Dynamic)

pub type Op {
  Op(
    /// Stable dotted name, the OpenAPI `operationId`.
    name: String,
    method: Method,
    /// Under `/api/v1/`, with `{name}` path parameters.
    path: String,
    summary: String,
    /// Checked by `execute` before `run`; workspace roles are checked by
    /// the operation itself.
    policy: AuthPolicy,
    params: List(Param),
    /// JSON Schema of a successful answer.
    returns: Json,
    run: fn(AuthContext, Args) -> Result(Json, Failure),
  )
}

/// The one way any transport runs an operation.
pub fn execute(op: Op, ctx: AuthContext, args: Args) -> Result(Json, Failure) {
  case op.policy {
    Public -> op.run(ctx, args)
    policy ->
      case context.check(ctx, policy) {
        Ok(_) -> op.run(ctx, args)
        Error(p) -> Error(from_problem(p))
      }
  }
}

pub fn all() -> List(Op) {
  [
    Op(
      name: "system.health",
      method: Get,
      path: "/api/v1/system/health",
      summary: "Report that the server is up, and its version.",
      policy: Public,
      params: [],
      returns: object_schema([
        #("status", type_schema(Str)),
        #("version", type_schema(Str)),
      ]),
      run: fn(_, _) {
        Ok(
          json.object([
            #("status", json.string("ok")),
            #("version", json.string(version.current())),
          ]),
        )
      },
    ),
    ..list.append(control_plane(), documents())
  ]
}

// ---------------------------------------------------------------- control plane

const ws_param =
  Param("workspace_id", Path, Str, True, "The workspace id (`ws_...`).")

fn ws_path(rest: String) -> String {
  "/api/v1/workspaces/{workspace_id}" <> rest
}

fn control_plane() -> List(Op) {
  let read = Authenticated(model.ScopeRead)
  let write = Authenticated(model.ScopeWrite)
  let admin = Authenticated(model.ScopeAdmin)
  [
    Op(
      name: "auth.providers",
      method: Get,
      path: "/api/v1/auth/providers",
      summary: "The ways to sign in to this server. `kind: oauth`: send the browser to its `login_url` (optionally with `?return_to=/path`). `kind: password`: POST `{\"password\": ...}` to its `login_url`.",
      policy: Public,
      params: [],
      returns: object_schema([
        #(
          "providers",
          array_schema(
            object_schema([
              #("id", type_schema(Str)),
              #("label", type_schema(Str)),
              #("kind", type_schema(Str)),
              #("login_url", type_schema(Str)),
            ]),
          ),
        ),
      ]),
      run: fn(ctx, _) {
        Ok(
          json.object([
            #(
              "providers",
              json.preprocessed_array(
                list.map(ctx.services.providers, provider.to_json)
                |> list.append(case ctx.services.password {
                  Some(_) -> [password.to_json()]
                  None -> []
                }),
              ),
            ),
          ]),
        )
      },
    ),
    Op(
      name: "auth.me",
      method: Get,
      path: "/api/v1/auth/me",
      summary: "The signed-in user and the scopes of the credential used.",
      policy: read,
      params: [],
      returns: object_schema([
        #("user", user_schema()),
        #("scopes", type_schema(StrList)),
        #("token_kind", type_schema(Str)),
      ]),
      run: fn(ctx, _) {
        use user <- with(context.require_user(ctx))
        Ok(
          json.object([
            #("user", users.user_json(user)),
            #(
              "scopes",
              json.array(ctx.token_scopes, fn(s) {
                json.string(context.scope_name(s))
              }),
            ),
            #(
              "token_kind",
              json.string(case ctx.via {
                context.WebSession(_) -> "session"
                context.PersonalToken(_) -> "pat"
                context.Anonymous -> "none"
              }),
            ),
          ]),
        )
      },
    ),
    Op(
      name: "token.create",
      method: Post,
      path: "/api/v1/tokens",
      summary: "Issue a personal access token for agents (Authorization: Bearer). The secret is returned only here. Needs a web session or an `admin` token; scopes cannot exceed the caller's.",
      policy: admin,
      params: [
        Param("name", Body, Str, True, "What the token is for."),
        Param(
          "scopes",
          Body,
          StrList,
          True,
          "Any of read, write, share, admin.",
        ),
        Param(
          "expires_in_days",
          Body,
          Int,
          False,
          "1 to 3650; never expires if omitted.",
        ),
      ],
      returns: object_schema([
        #("token", token_schema()),
        #("secret", type_schema(Str)),
      ]),
      run: fn(ctx, args) {
        use name <- arg(str(args, "name"))
        use names <- arg(str_list(args, "scopes"))
        use days <- arg(opt_int(args, "expires_in_days"))
        use scopes <- arg(
          list.try_map(names, fn(n) {
            model.parse_scope(n)
            |> result.replace_error(InvalidArgument("unknown scope: " <> n))
          }),
        )
        use issued <- with(tokens.create(ctx, name, scopes, days))
        Ok(
          json.object([
            #("token", tokens.to_json(issued.token)),
            #("secret", json.string(issued.secret)),
          ]),
        )
      },
    ),
    Op(
      name: "token.list",
      method: Get,
      path: "/api/v1/tokens",
      summary: "The caller's personal access tokens (never their secrets).",
      policy: read,
      params: [],
      returns: object_schema([#("tokens", array_schema(token_schema()))]),
      run: fn(ctx, _) {
        use ts <- with(tokens.list_mine(ctx))
        Ok(json.object([#("tokens", json.array(ts, tokens.to_json))]))
      },
    ),
    Op(
      name: "token.revoke",
      method: Delete,
      path: "/api/v1/tokens/{token_id}",
      summary: "Revoke one of the caller's personal access tokens at once.",
      policy: admin,
      params: [Param("token_id", Path, Str, True, "The token id (`tok_...`).")],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use token_id <- arg(str(args, "token_id"))
        use _ <- with(tokens.revoke(ctx, token_id))
        ok()
      },
    ),
    Op(
      name: "workspace.list",
      method: Get,
      path: "/api/v1/workspaces",
      summary: "The workspaces the caller belongs to, with their role.",
      policy: read,
      params: [],
      returns: object_schema([#("workspaces", array_schema(workspace_schema()))]),
      run: fn(ctx, _) {
        use all <- with(workspace.list_mine(ctx))
        Ok(
          json.object([
            #(
              "workspaces",
              json.array(all, fn(p) { workspace.to_json(p.0, p.1) }),
            ),
          ]),
        )
      },
    ),
    Op(
      name: "workspace.create",
      method: Post,
      path: "/api/v1/workspaces",
      summary: "Create a workspace; the caller becomes its owner.",
      policy: write,
      params: [Param("name", Body, Str, True, "Display name.")],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use name <- arg(str(args, "name"))
        use ws <- with(workspace.create(ctx, name))
        Ok(json.object([#("workspace", workspace.to_json(ws, model.Owner))]))
      },
    ),
    Op(
      name: "workspace.get",
      method: Get,
      path: ws_path(""),
      summary: "One workspace the caller belongs to.",
      policy: read,
      params: [ws_param],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use #(ws, role) <- with(workspace.get(ctx, ws_id))
        Ok(json.object([#("workspace", workspace.to_json(ws, role))]))
      },
    ),
    Op(
      name: "workspace.update",
      method: Patch,
      path: ws_path(""),
      summary: "Rename a workspace (admin).",
      policy: write,
      params: [ws_param, Param("name", Body, Str, True, "New display name.")],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use name <- arg(str(args, "name"))
        use #(ws, role) <- with(workspace.rename(ctx, ws_id, name))
        Ok(json.object([#("workspace", workspace.to_json(ws, role))]))
      },
    ),
    Op(
      name: "workspace.delete",
      method: Delete,
      path: ws_path(""),
      summary: "Delete a workspace (owner). Its files stay in the instance storage for the operator.",
      policy: admin,
      params: [ws_param],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use _ <- with(workspace.delete(ctx, ws_id))
        // Its documents' text leaves the index with it (the periodic
        // reconciliation retries if Redis is away now).
        case ctx.services.index {
          Some(idx) -> {
            let _ = index.purge(idx, ws_id)
            Nil
          }
          None -> Nil
        }
        ok()
      },
    ),
    Op(
      name: "workspace.members.list",
      method: Get,
      path: ws_path("/members"),
      summary: "The members of a workspace and their roles.",
      policy: read,
      params: [ws_param],
      returns: object_schema([#("members", array_schema(member_schema()))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use ms <- with(workspace.members(ctx, ws_id))
        Ok(
          json.object([
            #(
              "members",
              json.array(ms, fn(p) { workspace.member_json(p.0, p.1) }),
            ),
          ]),
        )
      },
    ),
    Op(
      name: "workspace.members.update_role",
      method: Patch,
      path: ws_path("/members/{user_id}"),
      summary: "Change a member's role (admin; only owners grant or change `owner`; the last owner stays).",
      policy: admin,
      params: [
        ws_param,
        Param("user_id", Path, Str, True, "The member's user id."),
        Param("role", Body, Str, True, "owner, admin or member."),
      ],
      returns: object_schema([#("role", type_schema(Str))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use user_id <- arg(str(args, "user_id"))
        use role_name <- arg(str(args, "role"))
        use role <- with(access.parse_role(role_name))
        use m <- with(workspace.update_role(ctx, ws_id, user_id, role))
        Ok(json.object([#("role", json.string(access.role_name(m.role)))]))
      },
    ),
    Op(
      name: "workspace.members.remove",
      method: Delete,
      path: ws_path("/members/{user_id}"),
      summary: "Remove a member, or leave (your own user id). The last owner cannot be removed.",
      policy: admin,
      params: [
        ws_param,
        Param("user_id", Path, Str, True, "The member's user id."),
      ],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use user_id <- arg(str(args, "user_id"))
        use _ <- with(workspace.remove_member(ctx, ws_id, user_id))
        ok()
      },
    ),
    Op(
      name: "workspace.invites.create",
      method: Post,
      path: ws_path("/invites"),
      summary: "Create a single-use invite (admin). The secret is returned only here.",
      policy: admin,
      params: [
        ws_param,
        Param("role", Body, Str, False, "Role on joining; default member."),
        Param(
          "ttl_seconds",
          Body,
          Int,
          False,
          "60 to 2592000; default 604800 (7 days).",
        ),
      ],
      returns: object_schema([
        #("invite", invite_schema()),
        #("secret", type_schema(Str)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use role_name <- arg(opt_str(args, "role"))
        use ttl <- arg(opt_int(args, "ttl_seconds"))
        use role <- with(access.parse_role(option.unwrap(role_name, "member")))
        use #(invite, secret) <- with(workspace.create_invite(
          ctx,
          ws_id,
          role,
          option.unwrap(ttl, 604_800),
        ))
        Ok(
          json.object([
            #("invite", workspace.invite_json(ws_id, invite)),
            #("secret", json.string(secret)),
          ]),
        )
      },
    ),
    Op(
      name: "workspace.invites.list",
      method: Get,
      path: ws_path("/invites"),
      summary: "The workspace's unexpired invites (admin), without secrets.",
      policy: admin,
      params: [ws_param],
      returns: object_schema([#("invites", array_schema(invite_schema()))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use is <- with(workspace.invites(ctx, ws_id))
        Ok(
          json.object([
            #("invites", json.array(is, workspace.invite_json(ws_id, _))),
          ]),
        )
      },
    ),
    Op(
      name: "workspace.invites.accept",
      method: Post,
      path: "/api/v1/invites/accept",
      summary: "Join a workspace with an invite secret.",
      policy: write,
      params: [Param("secret", Body, Str, True, "The invite secret.")],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use secret <- arg(str(args, "secret"))
        use #(ws, role) <- with(workspace.accept_invite(ctx, secret))
        Ok(json.object([#("workspace", workspace.to_json(ws, role))]))
      },
    ),
    Op(
      name: "workspace.invites.revoke",
      method: Delete,
      path: ws_path("/invites/{invite_id}"),
      summary: "Revoke an invite (admin).",
      policy: admin,
      params: [ws_param, Param("invite_id", Path, Str, True, "`inv_...`")],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use invite_id <- arg(str(args, "invite_id"))
        use _ <- with(workspace.revoke_invite(ctx, ws_id, invite_id))
        ok()
      },
    ),
  ]
}

// ---------------------------------------------------------------- documents

/// The documents of a workspace the caller is a member of.  Events go to
/// the workspace's listeners; a move takes the document's shares along.
fn workspace_docs(
  ctx: AuthContext,
  ws_id: String,
) -> Result(service.Workspace, Failure) {
  access.storage(ctx, ws_id, model.Member)
  |> result.map_error(from_problem)
  |> result.map(fn(storage) {
    let ws =
      service.workspace(
        ws_id,
        storage,
        hubs.publish(ctx.services.events, ws_id, _),
        share.follow_moves(share_store.shares(ctx.store), ws_id),
      )
    case ctx.services.index {
      Some(idx) -> service.Workspace(..ws, index: index.indexer(idx, ws_id))
      None -> ws
    }
  })
}

/// The index, or 503 `search_unavailable` without `KOZO_REDIS_URL`: the
/// storage is never scanned in its place.
fn the_index(ctx: AuthContext) -> Result(index.Index, Failure) {
  case ctx.services.index {
    Some(idx) -> Ok(idx)
    None ->
      Error(Rejected(
        503,
        "search_unavailable",
        "Full-text search requires KOZO_REDIS_URL",
        json.object([]),
      ))
  }
}

/// `the_index` for what is not a search, with its own message.
fn the_index_for(
  ctx: AuthContext,
  what: String,
) -> Result(index.Index, Failure) {
  case the_index(ctx) {
    Error(Rejected(status:, code:, details:, ..)) ->
      Error(Rejected(
        status:,
        code:,
        message: what <> " requires KOZO_REDIS_URL",
        details:,
      ))
    other -> other
  }
}

fn index_failure(error: index.IndexError) -> Failure {
  case error {
    index.Invalid(m) -> InvalidArgument(m)
    index.Building ->
      Rejected(
        503,
        "index_building",
        "the workspace's index is being built from its storage; try again in a moment",
        json.object([]),
      )
    index.Unavailable(why) ->
      Rejected(
        503,
        "search_unavailable",
        "the index (Redis) is unavailable: " <> why,
        json.object([]),
      )
  }
}

/// The workspace's ready index: a build starts in the background when it
/// is not (503 `index_building` meanwhile).
fn ready_index(
  ctx: AuthContext,
  ws: service.Workspace,
) -> Result(index.Index, Failure) {
  use idx <- result.try(the_index(ctx))
  case reconcile.ensure(idx, ws) {
    Ok(True) -> Ok(idx)
    Ok(False) -> Error(index_failure(index.Building))
    Error(e) -> Error(index_failure(e))
  }
}

fn indexed(
  r: Result(a, index.IndexError),
  next: fn(a) -> Result(Json, Failure),
) -> Result(Json, Failure) {
  case r {
    Ok(v) -> next(v)
    Error(e) -> Error(index_failure(e))
  }
}

fn actor(ctx: AuthContext) -> String {
  case ctx.user {
    Some(user) -> user.id
    None -> ""
  }
}

fn doc_failure(error: service.DocError) -> Failure {
  case error {
    service.NotFound -> NotFound("no such document")
    service.Invalid(message) -> InvalidArgument(message)
    service.Conflict(current_rev:, current_content:) ->
      Rejected(
        409,
        "conflict",
        "the document changed: `base_rev` is not its current `rev`",
        json.object([
          #("current_rev", json.string(current_rev)),
          #("current_content", json.string(current_content)),
        ]),
      )
    service.EditNoMatch(index:, old_text:) ->
      Rejected(
        422,
        "edit_no_match",
        "edit " <> int.to_string(index) <> ": `old_text` is not in the document",
        json.object([
          #("index", json.int(index)),
          #("old_text", json.string(old_text)),
        ]),
      )
    service.EditAmbiguous(index:, old_text:, matches:) ->
      Rejected(
        422,
        "edit_ambiguous",
        "edit "
          <> int.to_string(index)
          <> ": `old_text` occurs more than once; include more of the text around it",
        json.object([
          #("index", json.int(index)),
          #("old_text", json.string(old_text)),
          #("matches", json.int(matches)),
        ]),
      )
    service.EditEmpty(index:) ->
      Rejected(
        422,
        "edit_empty",
        "edit " <> int.to_string(index) <> ": `old_text` is empty",
        json.object([#("index", json.int(index))]),
      )
    service.NotText(path:) ->
      Rejected(
        422,
        "not_text",
        "not UTF-8 text, or larger than 16 MiB: " <> path,
        json.object([#("path", json.string(path))]),
      )
    service.Exists(path:) ->
      Rejected(
        409,
        "conflict",
        "a folder is already there: " <> path,
        json.object([#("path", json.string(path))]),
      )
    service.NotEmpty(path:, entries:) ->
      Rejected(
        409,
        "folder_not_empty",
        "the folder still holds "
          <> int.to_string(entries)
          <> " documents, folders or other files: "
          <> path,
        json.object([
          #("path", json.string(path)),
          #("entries", json.int(entries)),
        ]),
      )
    service.Storage(e) -> from_problem(problem.storage_problem(e))
  }
}

fn media_failure(error: asset.MediaError) -> Failure {
  case error {
    asset.NotFound -> NotFound("no such asset")
    asset.Storage(e) -> from_problem(problem.storage_problem(e))
    asset.Unsupported -> InvalidArgument("not a supported image or video")
    asset.Empty -> InvalidArgument("empty")
    asset.TooLarge(_) -> InvalidArgument("too large")
  }
}

fn docs(r: Result(a, service.DocError), next: fn(a) -> Result(Json, Failure)) {
  case r {
    Ok(v) -> next(v)
    Error(e) -> Error(doc_failure(e))
  }
}

fn folder_of(path: String) -> String {
  case list.reverse(string.split(path, "/")) {
    [_, ..folders] -> string.join(list.reverse(folders), "/")
    [] -> ""
  }
}

fn font_json(font: Option(markdown.Font)) -> Json {
  json.nullable(font, fn(f) { json.string(markdown.font_name(f)) })
}

fn doc_json(doc: service.Doc) -> Json {
  json.object([
    #("path", json.string(doc.path)),
    #("folder", json.string(folder_of(doc.path))),
    #("title", json.string(doc.title)),
    #("font", font_json(doc.font)),
    #("tags", json.array(doc.tags, json.string)),
    #("rev", json.string(doc.rev)),
    #("size", json.int(doc.size)),
    #("updated_at", json.int(doc.mtime_ms)),
    #(
      "assets",
      json.array(doc.assets, fn(a) { json.string(asset.path_of(a.0, a.1)) }),
    ),
    #("content", json.string(doc.content)),
  ])
}

fn doc_answer(doc: service.Doc) -> Result(Json, Failure) {
  Ok(json.object([#("doc", doc_json(doc))]))
}

fn doc_schema() -> Json {
  object_schema([
    #("path", type_schema(Str)),
    #("folder", type_schema(Str)),
    #("title", type_schema(Str)),
    #("font", nullable_schema(Str)),
    #("tags", type_schema(StrList)),
    #("rev", type_schema(Str)),
    #("size", type_schema(Int)),
    #("updated_at", type_schema(Int)),
    #("assets", type_schema(StrList)),
    #("content", type_schema(Str)),
  ])
}

fn nullable_schema(t: Type) -> Json {
  let name = case t {
    Int -> "integer"
    Bool -> "boolean"
    _ -> "string"
  }
  json.object([
    #("type", json.array([name, "null"], json.string)),
  ])
}

fn listed_schema() -> Json {
  object_schema([
    #("path", type_schema(Str)),
    #("folder", type_schema(Str)),
    #("title", type_schema(Str)),
    #("font", nullable_schema(Str)),
    #("tags", type_schema(StrList)),
    #("size", type_schema(Int)),
    #("updated_at", type_schema(Int)),
  ])
}

fn listed_json(summary: service.Summary) -> Json {
  json.object([
    #("path", json.string(summary.path)),
    #("folder", json.string(folder_of(summary.path))),
    #("title", json.string(summary.title)),
    #("font", font_json(summary.font)),
    #("tags", json.array(summary.tags, json.string)),
    #("size", json.int(summary.size)),
    #("updated_at", json.int(summary.mtime_ms)),
  ])
}

fn folder_schema() -> Json {
  object_schema([#("path", type_schema(Str)), #("name", type_schema(Str))])
}

fn folder_json(folder: service.Folder) -> Json {
  json.object([
    #("path", json.string(folder.path)),
    #("name", json.string(folder.name)),
  ])
}

fn trashed_schema() -> Json {
  object_schema([
    #("name", type_schema(Str)),
    #("original_path", nullable_schema(Str)),
    #("size", type_schema(Int)),
    #("deleted_at", type_schema(Int)),
  ])
}

fn trashed_json(t: service.Trashed) -> Json {
  json.object([
    #("name", json.string(t.name)),
    #("original_path", json.nullable(t.original_path, json.string)),
    #("size", json.int(t.size)),
    #("deleted_at", json.int(t.deleted_at_ms)),
  ])
}

fn share_schema() -> Json {
  object_schema([
    #("token", type_schema(Str)),
    #("path", type_schema(Str)),
    #("url", type_schema(Str)),
    #("markdown_url", type_schema(Str)),
    #("created_by", type_schema(Str)),
    #("created_at", type_schema(Int)),
  ])
}

fn share_json(ctx: AuthContext, s: model.Share) -> Json {
  let url = ctx.services.public_url <> "/s/" <> s.token
  json.object([
    #("token", json.string(s.token)),
    #("path", json.string(s.path)),
    #("url", json.string(url)),
    #("markdown_url", json.string(url <> ".md")),
    #("created_by", json.string(s.created_by)),
    #("created_at", json.int(s.created_at)),
  ])
}

fn file_schema() -> Json {
  object_schema([
    #("name", type_schema(Str)),
    #("content_type", type_schema(Str)),
    #("data_base64", type_schema(Str)),
  ])
}

fn file_answer(file: transfer.File) -> Result(Json, Failure) {
  Ok(
    json.object([
      #("name", json.string(file.name)),
      #("content_type", json.string(file.content_type)),
      #("data_base64", json.string(bit_array.base64_encode(file.bytes, True))),
    ]),
  )
}

fn imported_schema() -> Json {
  object_schema([
    #("docs", array_schema(type_schema(Str))),
    #("assets", type_schema(Int)),
    #("warnings", type_schema(StrList)),
  ])
}

fn imported_answer(
  outcome: Result(transfer.Imported, transfer.TransferError),
) -> Result(Json, Failure) {
  case outcome {
    Ok(done) ->
      Ok(
        json.object([
          #("docs", json.array(done.docs, json.string)),
          #("assets", json.int(done.assets)),
          #("warnings", json.array(done.warnings, json.string)),
        ]),
      )
    Error(transfer.Doc(e)) -> Error(doc_failure(e))
    Error(transfer.NotText(name)) ->
      Error(InvalidArgument("not UTF-8 text: " <> name))
    Error(transfer.NoDocuments) ->
      Error(InvalidArgument("the archive holds no .md file"))
    Error(transfer.Zip(zip.UnsafePath(name))) ->
      Error(InvalidArgument(
        "the archive names a path outside itself, nothing was imported: "
        <> name,
      ))
    Error(transfer.Zip(zip.TooLarge)) ->
      Error(InvalidArgument("the archive unpacks to too many files or bytes"))
    Error(transfer.Zip(zip.NotZip(reason))) ->
      Error(InvalidArgument("cannot read the archive: " <> reason))
    Error(transfer.Zip(zip.Damaged(name))) ->
      Error(InvalidArgument("the archive is damaged at " <> name))
  }
}

const doc_path_param =
  Param(
    "path",
    Query,
    Str,
    True,
    "The document's path in the workspace, e.g. `notes/paper-and-ink.md`.",
  )

fn edits_schema() -> Json {
  array_schema(
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #("old_text", type_schema(Str)),
          #("new_text", type_schema(Str)),
        ]),
      ),
      #("required", json.array(["old_text", "new_text"], json.string)),
      #("additionalProperties", json.bool(False)),
    ]),
  )
}

fn edits_arg(args: Args) -> Result(List(service.Edit), Failure) {
  let edit = {
    use old_text <- decode.field("old_text", decode.string)
    use new_text <- decode.field("new_text", decode.string)
    decode.success(service.Edit(old_text:, new_text:))
  }
  decode_arg(
    args,
    "edits",
    decode.list(edit),
    "a list of { old_text, new_text }",
  )
  |> required("edits")
}

fn opt_str_list(
  args: Args,
  name: String,
) -> Result(Option(List(String)), Failure) {
  decode_arg(args, name, decode.list(decode.string), "a list of strings")
}

fn opt_font(args: Args) -> Result(Option(markdown.Font), Failure) {
  use name <- result.try(opt_str(args, "font"))
  case name {
    None -> Ok(None)
    Some(name) ->
      markdown.font_from_name(name)
      |> result.map(Some)
      |> result.replace_error(InvalidArgument(
        "`font` must be sans, serif or mono",
      ))
  }
}

fn documents() -> List(Op) {
  let read = Authenticated(model.ScopeRead)
  let write = Authenticated(model.ScopeWrite)
  let sharing = Authenticated(model.ScopeShare)
  let body_path = Param(..doc_path_param, location: Body)
  let base_rev =
    Param(
      "base_rev",
      Body,
      Str,
      False,
      "The `rev` the caller last read; a mismatch answers 409 `conflict` with `details.current_rev` and `details.current_content`.",
    )
  [
    Op(
      name: "doc.list",
      method: Get,
      path: ws_path("/docs"),
      summary: "The documents (.md files) and folders of a workspace, or of one folder. A document is identified by its `path`. By default the whole tree below `folder`; `recursive=false` lists only the folder's own folders and documents. With `limit`, one page: folders first, then documents, each by path; pass `next_cursor` as `cursor` for the next page while `has_more`. With the Redis index (`KOZO_REDIS_URL`) ready, pages come from it (titles, fonts and tags included, nothing read from the storage); without it, `recursive=false` is one directory listing and `recursive=true` answers 503 `search_unavailable` (or `index_building` while the index is built): the whole tree is never walked for a request.",
      policy: read,
      params: [
        ws_param,
        Param(
          "folder",
          Query,
          Str,
          False,
          "Only this folder (and below, unless `recursive=false`). Default: the top.",
        ),
        Param(
          "recursive",
          Query,
          Bool,
          False,
          "Default true: every folder and document below `folder`. False: only its direct folders and documents.",
        ),
        Param(
          "limit",
          Query,
          Int,
          False,
          "1 to 500: at most this many folders and documents (together), then `next_cursor`. Default: all.",
        ),
        Param(
          "cursor",
          Query,
          Str,
          False,
          "The `next_cursor` of the page before.",
        ),
        Param(
          "detail",
          Query,
          Bool,
          False,
          "True reads the start of each document of the page for its title, font and tags. Default false: from the directory listing alone, titled by file name.",
        ),
      ],
      returns: object_schema([
        #("folders", array_schema(folder_schema())),
        #("docs", array_schema(listed_schema())),
        #("next_cursor", nullable_schema(Str)),
        #("has_more", type_schema(Bool)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use folder <- arg(opt_str(args, "folder"))
        use recursive <- arg(opt_bool(args, "recursive"))
        use limit <- arg(opt_int(args, "limit"))
        use cursor <- arg(opt_str(args, "cursor"))
        use detail <- arg(opt_bool(args, "detail"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        let folder = option.unwrap(folder, "")
        let recursive = option.unwrap(recursive, True)
        let from_index = case ctx.services.index, recursive {
          // The whole tree is the index's alone.
          _, True ->
            Some({
              use _ <- result.try(the_index_for(
                ctx,
                "Listing the whole tree (`recursive=true`)",
              ))
              ready_index(ctx, ws)
            })
          Some(idx), False ->
            case reconcile.ensure(idx, ws) {
              Ok(True) -> Some(Ok(idx))
              // Not built yet, or Redis away: one directory listing.
              _ -> None
            }
          None, False -> None
        }
        use #(page, listed) <- arg(case from_index {
          Some(Error(failure)) -> Error(failure)
          Some(Ok(idx)) ->
            index.list_page(idx, ws_id, folder:, recursive:, limit:, cursor:)
            |> result.map_error(index_failure)
          None ->
            service.list_page(ws, folder:, limit:, cursor:)
            |> result.map_error(doc_failure)
            |> result.map(fn(page) {
              // Only the page's own documents are read, and only on request.
              #(
                page,
                list.map(page.docs, fn(entry) {
                  case option.unwrap(detail, False) {
                    True -> service.summarize(ws, entry)
                    False -> service.unread(entry)
                  }
                }),
              )
            })
        })
        Ok(
          json.object([
            #("folders", json.array(page.folders, folder_json)),
            #("docs", json.array(listed, listed_json)),
            #("next_cursor", json.nullable(page.next_cursor, json.string)),
            #("has_more", json.bool(page.has_more)),
          ]),
        )
      },
    ),
    Op(
      name: "doc.get",
      method: Get,
      path: ws_path("/doc"),
      summary: "One document: its whole Markdown `content` and its `rev` (sha256 of the file).",
      policy: read,
      params: [ws_param, doc_path_param],
      returns: object_schema([#("doc", doc_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use doc <- docs(service.get(ws, path))
        doc_answer(doc)
      },
    ),
    Op(
      name: "doc.create",
      method: Post,
      path: ws_path("/docs"),
      summary: "Create a document named after its title (`<folder>/<slug>.md`, `-2`, `-3`... if taken). To write to an exact path use doc.write without `base_rev`.",
      policy: write,
      params: [
        ws_param,
        Param("folder", Body, Str, False, "Default: the workspace root."),
        Param("title", Body, Str, True, "Names the file."),
        Param(
          "content",
          Body,
          Str,
          False,
          "The Markdown; default a level-1 heading with the title.",
        ),
        Param("font", Body, Str, False, "sans, serif or mono."),
        Param("tags", Body, StrList, False, "Written to the frontmatter."),
      ],
      returns: object_schema([#("doc", doc_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use folder <- arg(opt_str(args, "folder"))
        use title <- arg(str(args, "title"))
        use content <- arg(opt_str(args, "content"))
        use font <- arg(opt_font(args))
        use tags <- arg(opt_str_list(args, "tags"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use doc <- docs(service.create(
          ws,
          folder: option.unwrap(folder, ""),
          title:,
          body: option.unwrap(content, ""),
          font:,
          tags: option.unwrap(tags, []),
          actor: actor(ctx),
        ))
        doc_answer(doc)
      },
    ),
    Op(
      name: "doc.write",
      method: Put,
      path: ws_path("/doc"),
      summary: "Replace a document's whole content. Needs `base_rev` (409 `conflict` with the current file if it is stale); without `base_rev` it only creates a document that does not exist yet.",
      policy: write,
      params: [
        ws_param,
        body_path,
        Param("content", Body, Str, True, "The whole Markdown file."),
        base_rev,
        Param(
          "auto_rename",
          Body,
          Bool,
          False,
          "Rename the file in its folder to match the document's title when saving.",
        ),
      ],
      returns: object_schema([#("doc", doc_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use content <- arg(str(args, "content"))
        use base_rev <- arg(opt_str(args, "base_rev"))
        use auto_rename <- arg(opt_bool(args, "auto_rename"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use doc <- docs(service.write_with(
          ws,
          path:,
          content:,
          base_rev:,
          auto_rename: option.unwrap(auto_rename, False),
          actor: actor(ctx),
        ))
        doc_answer(doc)
      },
    ),
    Op(
      name: "doc.edit",
      method: Post,
      path: ws_path("/doc/edit"),
      summary: "Replace exact pieces of text. Each `old_text` must occur exactly once (422 `edit_no_match` / `edit_ambiguous` otherwise, nothing written); edits apply in order, all or none.",
      policy: write,
      params: [
        ws_param,
        body_path,
        Param(
          "edits",
          Body,
          Schema(edits_schema()),
          True,
          "`[{ old_text, new_text }]`.",
        ),
        base_rev,
      ],
      returns: object_schema([#("doc", doc_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use edits <- arg(edits_arg(args))
        use base_rev <- arg(opt_str(args, "base_rev"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use doc <- docs(service.edit(
          ws,
          path:,
          edits:,
          base_rev:,
          actor: actor(ctx),
        ))
        doc_answer(doc)
      },
    ),
    Op(
      name: "doc.update",
      method: Patch,
      path: ws_path("/doc"),
      summary: "Set a document's title, font or tags in its frontmatter (created if the file has none); what is not given stays.",
      policy: write,
      params: [
        ws_param,
        body_path,
        Param("title", Body, Str, False, "The frontmatter title."),
        Param("font", Body, Str, False, "sans, serif or mono."),
        Param("tags", Body, StrList, False, "Replaces the tags."),
      ],
      returns: object_schema([#("doc", doc_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use title <- arg(opt_str(args, "title"))
        use font <- arg(opt_font(args))
        use tags <- arg(opt_str_list(args, "tags"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use doc <- docs(service.update_meta(
          ws,
          path:,
          title:,
          font:,
          tags:,
          actor: actor(ctx),
        ))
        doc_answer(doc)
      },
    ),
    Op(
      name: "doc.move",
      method: Post,
      path: ws_path("/doc/move"),
      summary: "Move or rename a document. `to` ending in `/` (or empty, the root) is a folder and keeps the name; otherwise its last part is the new name (slugified; `-2`... if taken). Public shares follow.",
      policy: write,
      params: [
        ws_param,
        Param("from", Body, Str, True, "The document's current path."),
        Param("to", Body, Str, True, "A folder (`archive/`) or a new path."),
      ],
      returns: object_schema([
        #("from", type_schema(Str)),
        #("to", type_schema(Str)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use from <- arg(str(args, "from"))
        use to <- arg(str(args, "to"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use moved <- docs(service.move(ws, from:, to:, actor: actor(ctx)))
        Ok(
          json.object([
            #("from", json.string(moved.from)),
            #("to", json.string(moved.to)),
          ]),
        )
      },
    ),
    Op(
      name: "doc.delete",
      method: Delete,
      path: ws_path("/doc"),
      summary: "Move a document to the trash (`.trash/`); doc.trash.restore brings it back.",
      policy: write,
      params: [ws_param, doc_path_param],
      returns: object_schema([#("trashed", trashed_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use trashed <- docs(service.delete(ws, path, actor(ctx)))
        Ok(json.object([#("trashed", trashed_json(trashed))]))
      },
    ),
    Op(
      name: "doc.search",
      method: Get,
      path: ws_path("/search"),
      summary: "Full-text search of the workspace's documents in the Redis index (`KOZO_REDIS_URL`; Upstash `SEARCH.*` or RediSearch `FT.*`): documents holding every word of `q` in their title or text (CJK by pairs of characters, other scripts by words, any case). Title matches first. `offsets` (UTF-8 byte offsets into the file) and `snippet` show where `q` itself occurs in the start of the file. 503 `search_unavailable` without the index (the storage is never scanned instead), `index_building` while it is built.",
      policy: read,
      params: [
        ws_param,
        Param("q", Query, Str, True, "The text to find."),
        Param("limit", Query, Int, False, "1 to 200; default 50."),
        Param(
          "folder",
          Query,
          Str,
          False,
          "Only documents in this folder or below.",
        ),
      ],
      returns: object_schema([
        #(
          "hits",
          array_schema(
            object_schema([
              #("path", type_schema(Str)),
              #("folder", type_schema(Str)),
              #("title", type_schema(Str)),
              #("title_match", type_schema(Bool)),
              #("count", type_schema(Int)),
              #("offsets", array_schema(type_schema(Int))),
              #("snippet", type_schema(Str)),
              #("snippet_offset", nullable_schema(Int)),
            ]),
          ),
        ),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use q <- arg(str(args, "q"))
        use limit <- arg(opt_int(args, "limit"))
        use folder <- arg(opt_str(args, "folder"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use _ <- arg(case string.trim(q) {
          "" -> Error(InvalidArgument("the query is empty"))
          _ -> Ok(Nil)
        })
        use idx <- arg(ready_index(ctx, ws))
        use hits <- indexed(index.search(
          idx,
          ws_id,
          q,
          folder,
          option.unwrap(limit, 50),
        ))
        Ok(
          json.object([
            #(
              "hits",
              json.array(hits, fn(hit) {
                json.object([
                  #("path", json.string(hit.path)),
                  #("folder", json.string(folder_of(hit.path))),
                  #("title", json.string(hit.title)),
                  #("title_match", json.bool(hit.title_match)),
                  #("count", json.int(hit.count)),
                  #("offsets", json.array(hit.offsets, json.int)),
                  #("snippet", json.string(hit.snippet)),
                  #(
                    "snippet_offset",
                    json.nullable(hit.snippet_offset, json.int),
                  ),
                ])
              }),
            ),
          ]),
        )
      },
    ),
    Op(
      name: "index.rebuild",
      method: Post,
      path: ws_path("/index/rebuild"),
      summary: "Reconcile the workspace's Redis index with its storage now (as the periodic reconciliation does): what was removed from the storage leaves the index, what is new or changed is read again, and the index is `ready` afterwards. The storage is the only source of truth; this is the one operation that walks the whole workspace. Needs the admin role; 409 `conflict` while another rebuild runs; 503 `search_unavailable` without `KOZO_REDIS_URL`.",
      policy: write,
      params: [ws_param],
      returns: object_schema([
        #("docs", type_schema(Int)),
        #("folders", type_schema(Int)),
        #("reindexed", type_schema(Int)),
        #("removed", type_schema(Int)),
        #("skipped", type_schema(Int)),
        #("took_ms", type_schema(Int)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use storage <- arg(
          access.storage(ctx, ws_id, model.Admin)
          |> result.map_error(from_problem),
        )
        use idx <- arg(the_index_for(ctx, "The index"))
        let ws =
          service.workspace(ws_id, storage, fn(_) { Nil }, fn(_) { Ok(Nil) })
        case reconcile.run(idx, ws) {
          Ok(done) ->
            Ok(
              json.object([
                #("docs", json.int(done.docs)),
                #("folders", json.int(done.folders)),
                #("reindexed", json.int(done.reindexed)),
                #("removed", json.int(done.removed)),
                #("skipped", json.int(done.skipped)),
                #("took_ms", json.int(done.took_ms)),
              ]),
            )
          Error(reconcile.Busy) ->
            Error(Conflict("a rebuild of this workspace's index is running"))
          Error(reconcile.Failed(why)) ->
            Error(index_failure(index.Unavailable(why)))
        }
      },
    ),
    Op(
      name: "folder.create",
      method: Post,
      path: ws_path("/folders"),
      summary: "Create a folder (and its parents). A new name is slugified as doc.create names folders; parts that exist are kept as they are. 409 `conflict` if a folder is already there. An empty folder holds a hidden `.keep` file, so it exists on every storage.",
      policy: write,
      params: [
        ws_param,
        Param("path", Body, Str, True, "The folder, e.g. `notes/daily`."),
      ],
      returns: object_schema([#("folder", folder_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use at <- arg(str(args, "path"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use folder <- docs(service.create_folder(ws, at:, actor: actor(ctx)))
        Ok(json.object([#("folder", folder_json(folder))]))
      },
    ),
    Op(
      name: "folder.move",
      method: Post,
      path: ws_path("/folders/move"),
      summary: "Move or rename a folder with everything in it. `to` is the folder's new path (new parts slugified); it must not exist (409 `conflict`) and must not be `from` or inside it. Public shares of its documents follow them.",
      policy: write,
      params: [
        ws_param,
        Param("from", Body, Str, True, "The folder's current path."),
        Param("to", Body, Str, True, "Its new path, e.g. `archive/2026`."),
      ],
      returns: object_schema([
        #("from", type_schema(Str)),
        #("to", type_schema(Str)),
        #("docs", type_schema(Int)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use from <- arg(str(args, "from"))
        use to <- arg(str(args, "to"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use moved <- docs(service.move_folder(ws, from:, to:, actor: actor(ctx)))
        Ok(
          json.object([
            #("from", json.string(moved.from)),
            #("to", json.string(moved.to)),
            #("docs", json.int(moved.docs)),
          ]),
        )
      },
    ),
    Op(
      name: "folder.delete",
      method: Delete,
      path: ws_path("/folders"),
      summary: "Delete a folder. Only an empty one (409 `folder_not_empty` otherwise) unless `recursive=true`: then every document in it goes to the trash (doc.trash.restore brings each back to its folder); a folder holding files that are not documents is refused (409), never silently lost.",
      policy: write,
      params: [
        ws_param,
        Param("path", Query, Str, True, "The folder."),
        Param(
          "recursive",
          Query,
          Bool,
          False,
          "Default false. True: its documents go to the trash with it.",
        ),
      ],
      returns: object_schema([
        #("path", type_schema(Str)),
        #("trashed", type_schema(Int)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use at <- arg(str(args, "path"))
        use recursive <- arg(opt_bool(args, "recursive"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use #(at, trashed) <- docs(service.delete_folder(
          ws,
          at:,
          recursive: option.unwrap(recursive, False),
          actor: actor(ctx),
        ))
        Ok(
          json.object([
            #("path", json.string(at)),
            #("trashed", json.int(trashed)),
          ]),
        )
      },
    ),
    Op(
      name: "doc.trash.list",
      method: Get,
      path: ws_path("/trash"),
      summary: "The deleted documents, most recent first.",
      policy: read,
      params: [ws_param],
      returns: object_schema([#("trash", array_schema(trashed_schema()))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use trash <- docs(service.trash_list(ws))
        Ok(json.object([#("trash", json.array(trash, trashed_json))]))
      },
    ),
    Op(
      name: "doc.trash.restore",
      method: Post,
      path: ws_path("/trash/restore"),
      summary: "Put a deleted document back where it was (under a free name if that is taken).",
      policy: write,
      params: [
        ws_param,
        Param("name", Body, Str, True, "The trash entry's `name`."),
      ],
      returns: object_schema([#("doc", doc_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use name <- arg(str(args, "name"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use doc <- docs(service.trash_restore(ws, name, actor(ctx)))
        doc_answer(doc)
      },
    ),
    Op(
      name: "doc.trash.purge",
      method: Post,
      path: ws_path("/trash/purge"),
      summary: "Delete one trashed document for good, or all of them when no `name` is given.",
      policy: write,
      params: [
        ws_param,
        Param("name", Body, Str, False, "One trash entry; default all."),
      ],
      returns: object_schema([#("purged", type_schema(Int))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use name <- arg(opt_str(args, "name"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use purged <- docs(service.trash_purge(ws, name))
        Ok(json.object([#("purged", json.int(purged))]))
      },
    ),
    Op(
      name: "asset.list",
      method: Get,
      path: ws_path("/assets"),
      summary: "The stored images and videos. Upload with `PUT` of the raw bytes to this same URL; fetch bytes with `GET .../assets/{hash}` (Range supported).",
      policy: read,
      params: [ws_param],
      returns: object_schema([
        #(
          "assets",
          array_schema(
            object_schema([
              #("hash", type_schema(Str)),
              #("ext", type_schema(Str)),
              #("path", type_schema(Str)),
              #("size", type_schema(Int)),
              #("updated_at", type_schema(Int)),
            ]),
          ),
        ),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use stored <- arg(
          asset.all(ws.storage) |> result.map_error(media_failure),
        )
        Ok(
          json.object([
            #(
              "assets",
              json.array(stored, fn(a) {
                json.object([
                  #("hash", json.string(a.hash)),
                  #("ext", json.string(a.ext)),
                  #("path", json.string(asset.path_of(a.hash, a.ext))),
                  #("size", json.int(a.size)),
                  #("updated_at", json.int(a.mtime_ms)),
                ])
              }),
            ),
          ]),
        )
      },
    ),
    Op(
      name: "asset.info",
      method: Get,
      path: ws_path("/assets/{hash}/info"),
      summary: "One asset's type, size and, for images, pixel dimensions.",
      policy: read,
      params: [ws_param, Param("hash", Path, Str, True, "The asset's sha256.")],
      returns: asset_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use hash <- arg(str(args, "hash"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use found <- arg(
          asset.ext_of(ws.storage, hash)
          |> result.try(asset.describe(ws.storage, hash, _))
          |> result.map_error(media_failure),
        )
        Ok(media_http.asset_json(found))
      },
    ),
    Op(
      name: "asset.delete",
      method: Delete,
      path: ws_path("/assets/{hash}"),
      summary: "Delete a stored asset. Refused with 409 `asset_in_use` (and the documents in `details.paths`) while a document mentions it, unless `force` is true. Which documents mention it comes from the Redis index: without it (503 `search_unavailable`) only `force` deletes.",
      policy: write,
      params: [
        ws_param,
        Param("hash", Path, Str, True, "The asset's sha256."),
        Param("force", Query, Bool, False, "Delete even if documents use it."),
      ],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use hash <- arg(str(args, "hash"))
        use force <- arg(opt_bool(args, "force"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        use _ <- arg(
          asset.ext_of(ws.storage, hash) |> result.map_error(media_failure),
        )
        use users <- arg(case option.unwrap(force, False) {
          True -> Ok([])
          False -> {
            use idx <- result.try(ready_index(ctx, ws))
            index.mentions(idx, ws_id, hash) |> result.map_error(index_failure)
          }
        })
        case users {
          [] -> {
            use _ <- arg(
              asset.delete(ws.storage, hash) |> result.map_error(media_failure),
            )
            ok()
          }
          _ ->
            Error(Rejected(
              409,
              "asset_in_use",
              "documents still mention this asset",
              json.object([
                #("paths", json.array(users, json.string)),
              ]),
            ))
        }
      },
    ),
    Op(
      name: "share.create",
      method: Post,
      path: ws_path("/shares"),
      summary: "Share one document publicly at `/s/<token>` (a page; `.md` for the Markdown). Live: readers see the document as it is. Sharing again answers the same link.",
      policy: sharing,
      params: [ws_param, body_path],
      returns: object_schema([#("share", share_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        case
          share.create(
            share_store.shares(ctx.store),
            ws,
            ws_id,
            path,
            actor(ctx),
          )
        {
          Ok(made) -> Ok(json.object([#("share", share_json(ctx, made))]))
          Error(e) -> Error(share_failure(e))
        }
      },
    ),
    Op(
      name: "share.list",
      method: Get,
      path: ws_path("/shares"),
      summary: "The workspace's public shares.",
      policy: read,
      params: [ws_param],
      returns: object_schema([#("shares", array_schema(share_schema()))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use _ <- arg(workspace_docs(ctx, ws_id))
        case share.of_workspace(share_store.shares(ctx.store), ws_id) {
          Ok(all) ->
            Ok(json.object([#("shares", json.array(all, share_json(ctx, _)))]))
          Error(e) -> Error(share_failure(e))
        }
      },
    ),
    Op(
      name: "share.revoke",
      method: Delete,
      path: ws_path("/shares/{token}"),
      summary: "Stop sharing: the link answers 404 from now on.",
      policy: sharing,
      params: [ws_param, Param("token", Path, Str, True, "The share's token.")],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use token <- arg(str(args, "token"))
        use _ <- arg(workspace_docs(ctx, ws_id))
        case share.revoke(share_store.shares(ctx.store), ws_id, token) {
          Ok(_) -> ok()
          Error(e) -> Error(share_failure(e))
        }
      },
    ),
    Op(
      name: "export.doc",
      method: Get,
      path: ws_path("/export/doc"),
      summary: "One document as a file: `md` (the file itself) or `zip` (with the images and videos it uses).",
      policy: read,
      params: [
        ws_param,
        doc_path_param,
        Param("format", Query, Str, False, "md (default) or zip."),
      ],
      returns: file_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use format <- arg(opt_str(args, "format"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        case option.unwrap(format, "md") {
          "md" -> docs(transfer.export_markdown(ws, path), file_answer)
          "zip" -> docs(transfer.export_doc_zip(ws, path), file_answer)
          _ -> Error(InvalidArgument("`format` must be md or zip"))
        }
      },
    ),
    Op(
      name: "export.workspace",
      method: Get,
      path: ws_path("/export/workspace"),
      summary: "Every document of the workspace and the assets they use, as one ZIP.",
      policy: read,
      params: [ws_param],
      returns: file_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        docs(transfer.export_workspace_zip(ws), file_answer)
      },
    ),
    Op(
      name: "import.markdown",
      method: Post,
      path: ws_path("/import/markdown"),
      summary: "Add one Markdown file as a new document, named after the file.",
      policy: write,
      params: [
        ws_param,
        Param("folder", Body, Str, False, "Default: the workspace root."),
        Param("name", Body, Str, True, "The file's name, e.g. `Notes.md`."),
        Param("content", Body, Str, True, "The file's text."),
      ],
      returns: imported_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use folder <- arg(opt_str(args, "folder"))
        use name <- arg(str(args, "name"))
        use content <- arg(str(args, "content"))
        use ws <- arg(workspace_docs(ctx, ws_id))
        transfer.import_markdown(
          ws,
          folder: option.unwrap(folder, ""),
          name:,
          content: <<content:utf8>>,
          actor: actor(ctx),
        )
        |> imported_answer
      },
    ),
    Op(
      name: "import.zip",
      method: Post,
      path: ws_path("/import/zip"),
      summary: "Add every .md of a ZIP archive as documents, keeping its folders; images and videos they link to are stored as assets and the links rewritten.",
      policy: write,
      params: [
        ws_param,
        Param("folder", Body, Str, False, "Default: the workspace root."),
        Param("data_base64", Body, Str, True, "The archive, base64."),
      ],
      returns: imported_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use folder <- arg(opt_str(args, "folder"))
        use data <- arg(str(args, "data_base64"))
        use archive <- arg(
          bit_array.base64_decode(data)
          |> result.replace_error(InvalidArgument("`data_base64` is not base64")),
        )
        use ws <- arg(workspace_docs(ctx, ws_id))
        transfer.import_zip(
          ws,
          folder: option.unwrap(folder, ""),
          archive:,
          actor: actor(ctx),
        )
        |> imported_answer
      },
    ),
  ]
}

fn share_failure(error: share.ShareError) -> Failure {
  case error {
    share.Doc(e) -> doc_failure(e)
    share.NotFound -> NotFound("no such share")
    share.Store(reason) -> Unavailable(reason)
  }
}

fn asset_schema() -> Json {
  object_schema([
    #("hash", type_schema(Str)),
    #("ext", type_schema(Str)),
    #("path", type_schema(Str)),
    #("mime", type_schema(Str)),
    #("size", type_schema(Int)),
    #("width", nullable_schema(Int)),
    #("height", nullable_schema(Int)),
    #("markdown", type_schema(Str)),
  ])
}

// ---------------------------------------------------------------- arguments

fn with(r: Result(a, Problem), next: fn(a) -> Result(Json, Failure)) {
  case r {
    Ok(v) -> next(v)
    Error(p) -> Error(from_problem(p))
  }
}

fn arg(r: Result(a, Failure), next: fn(a) -> Result(Json, Failure)) {
  result.try(r, next)
}

fn ok() -> Result(Json, Failure) {
  Ok(json.object([#("ok", json.bool(True))]))
}

fn decode_arg(
  args: Args,
  name: String,
  decoder: decode.Decoder(a),
  what: String,
) -> Result(Option(a), Failure) {
  case dict.get(args, name) {
    Error(_) -> Ok(None)
    Ok(value) ->
      case decode.run(value, decode.optional(decoder)) {
        Ok(v) -> Ok(v)
        Error(_) -> Error(InvalidArgument("`" <> name <> "` must be " <> what))
      }
  }
}

fn required(r: Result(Option(a), Failure), name: String) -> Result(a, Failure) {
  case r {
    Ok(Some(v)) -> Ok(v)
    Ok(None) -> Error(InvalidArgument("`" <> name <> "` is required"))
    Error(e) -> Error(e)
  }
}

pub fn opt_str(args: Args, name: String) -> Result(Option(String), Failure) {
  decode_arg(args, name, decode.string, "a string")
}

pub fn str(args: Args, name: String) -> Result(String, Failure) {
  opt_str(args, name) |> required(name)
}

/// Integers also arrive as text from query strings.
pub fn opt_int(args: Args, name: String) -> Result(Option(Int), Failure) {
  let text_int =
    decode.string
    |> decode.then(fn(t) {
      case int.parse(t) {
        Ok(i) -> decode.success(i)
        Error(_) -> decode.failure(0, "Int")
      }
    })
  decode_arg(args, name, decode.one_of(decode.int, [text_int]), "an integer")
}

pub fn opt_bool(args: Args, name: String) -> Result(Option(Bool), Failure) {
  let text_bool =
    decode.string
    |> decode.then(fn(t) {
      case t {
        "true" -> decode.success(True)
        "false" -> decode.success(False)
        _ -> decode.failure(False, "Bool")
      }
    })
  decode_arg(args, name, decode.one_of(decode.bool, [text_bool]), "a boolean")
}

pub fn str_list(args: Args, name: String) -> Result(List(String), Failure) {
  decode_arg(args, name, decode.list(decode.string), "a list of strings")
  |> required(name)
}

// ---------------------------------------------------------------- schemas

fn array_schema(items: Json) -> Json {
  json.object([#("type", json.string("array")), #("items", items)])
}

fn ok_schema() -> Json {
  object_schema([#("ok", type_schema(Bool))])
}

fn user_schema() -> Json {
  object_schema([
    #("id", type_schema(Str)),
    #("name", type_schema(Str)),
    #("email", type_schema(Str)),
    #("avatar_url", type_schema(Str)),
    #(
      "identities",
      array_schema(
        object_schema([
          #("provider", type_schema(Str)),
          #("display", type_schema(Str)),
          #("email", type_schema(Str)),
          #("linked_at", type_schema(Int)),
        ]),
      ),
    ),
  ])
}

fn token_schema() -> Json {
  object_schema([
    #("id", type_schema(Str)),
    #("name", type_schema(Str)),
    #("prefix", type_schema(Str)),
    #("scopes", type_schema(StrList)),
    #("created_at", type_schema(Int)),
    #("expires_at", type_schema(Int)),
  ])
}

fn workspace_schema() -> Json {
  object_schema([
    #("id", type_schema(Str)),
    #("name", type_schema(Str)),
    #("role", type_schema(Str)),
    #("created_at", type_schema(Int)),
  ])
}

fn member_schema() -> Json {
  object_schema([
    #("user_id", type_schema(Str)),
    #("name", type_schema(Str)),
    #("email", type_schema(Str)),
    #("avatar_url", type_schema(Str)),
    #("role", type_schema(Str)),
    #("joined_at", type_schema(Int)),
  ])
}

fn invite_schema() -> Json {
  object_schema([
    #("id", type_schema(Str)),
    #("workspace_id", type_schema(Str)),
    #("role", type_schema(Str)),
    #("created_by", type_schema(Str)),
    #("created_at", type_schema(Int)),
    #("expires_at", type_schema(Int)),
  ])
}

/// MCP clients commonly restrict tool names to `[A-Za-z0-9_-]`, so the dots
/// of the operation name become underscores.
pub fn tool_name(op: Op) -> String {
  string.replace(op.name, ".", "_")
}

pub fn find_tool(name: String) -> Result(Op, Nil) {
  list.find(all(), fn(op) { tool_name(op) == name })
}

pub fn type_schema(t: Type) -> Json {
  let typed = fn(name) { json.object([#("type", json.string(name))]) }
  case t {
    Str -> typed("string")
    Int -> typed("integer")
    Bool -> typed("boolean")
    StrList ->
      json.object([
        #("type", json.string("array")),
        #("items", typed("string")),
      ])
    Schema(schema) -> schema
  }
}

/// An object whose properties are all required.
fn object_schema(properties: List(#(String, Json))) -> Json {
  json.object([
    #("type", json.string("object")),
    #("properties", json.object(properties)),
    #("required", json.array(properties, fn(p) { json.string(p.0) })),
  ])
}

/// The JSON Schema of an object holding `params`.
pub fn params_schema(params: List(Param)) -> Json {
  json.object([
    #("type", json.string("object")),
    #(
      "properties",
      json.object(list.map(params, fn(p) { #(p.name, type_schema(p.schema)) })),
    ),
    #(
      "required",
      params
        |> list.filter(fn(p) { p.required })
        |> json.array(fn(p) { json.string(p.name) }),
    ),
    #("additionalProperties", json.bool(False)),
  ])
}
