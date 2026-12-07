//// Every user-facing capability, declared once (AGENTS.md §1.4).
////
//// REST routing, the OpenAPI 3.1 document and the MCP tools are all
//// projections of `all()`, and each of them executes the operation's own
//// `run`.  Adding a capability means adding one entry here.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http.{type Method, Delete, Get, Patch, Post}
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/context.{
  type AuthContext, type AuthPolicy, type Problem, Authenticated, Public,
}
import kozo/auth/github
import kozo/auth/tokens
import kozo/store/model
import kozo/version
import kozo/workspace/access
import kozo/workspace/workspace

pub type Type {
  Str
  Int
  Bool
  StrList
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
}

pub fn from_problem(p: Problem) -> Failure {
  case p {
    context.Invalid(m) -> InvalidArgument(m)
    context.Unauthenticated(m) -> Unauthenticated(m)
    context.Forbidden(m) -> Forbidden(m)
    context.Missing(m) -> NotFound(m)
    context.Conflict(m) -> Conflict(m)
    context.Unavailable(m) -> Unavailable(m)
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
            #("version", json.string(version.current)),
          ]),
        )
      },
    ),
    ..control_plane()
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
            #("user", github.user_json(user)),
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
    #("github_id", type_schema(Int)),
    #("login", type_schema(Str)),
    #("name", type_schema(Str)),
    #("email", type_schema(Str)),
    #("avatar_url", type_schema(Str)),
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
    #("login", type_schema(Str)),
    #("name", type_schema(Str)),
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
