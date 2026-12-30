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
import kozo/doc/path as doc_path
import kozo/doc/published
import kozo/doc/service
import kozo/events/event
import kozo/events/hubs
import kozo/index/index
import kozo/index/reconcile
import kozo/media/asset
import kozo/media/http as media_http
import kozo/media/importer
import kozo/media/stage
import kozo/media/transfer
import kozo/media/zip
import kozo/share/share
import kozo/share/store as share_store
import kozo/storage/port
import kozo/store/id
import kozo/store/model
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model as sync_model
import kozo/sync/state
import kozo/sync/wire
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
    problem.Conflict("sync_not_enabled") ->
      Rejected(
        409,
        "sync_not_enabled",
        "Workspace uses ordinary files.",
        json.object([]),
      )
    problem.Conflict(m) -> Conflict(m)
    problem.Unavailable(m) -> Unavailable(m)
    problem.PreconditionRequired(m) ->
      Rejected(428, "sync_precondition_required", m, json.object([]))
    problem.OutcomeUnknown(m) ->
      Rejected(504, "outcome_unknown", m, json.object([]))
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

/// The transport-independent error object returned by REST and MCP.
pub fn failure_json(f: Failure) -> Json {
  let #(_, code, message) = failure_status(f)
  let details = case failure_details(f) {
    Some(details) -> [#("details", details)]
    None -> []
  }
  json.object([
    #("code", json.string(code)),
    #("message", json.string(message)),
    ..details
  ])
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
    ..list.flatten([
      control_plane(),
      documents(),
      synchronization(),
      stages(),
    ])
  ]
}

// ---------------------------------------------------------------- control plane

const ws_param =
  Param("workspace_id", Path, Str, True, "The workspace id (`ws_...`).")

fn ws_path(rest: String) -> String {
  "/api/v1/workspaces/{workspace_id}" <> rest
}

const sync_limit = Param("limit", Body, Int, False, "Maximum entries per page.")

const sync_page_token =
  Param("page_token", Body, Str, False, "The previous page's next_page_token.")

const sync_replica_id =
  Param("replica_id", Body, Str, True, "The original replica's stable ID.")

const sync_batch_id =
  Param("batch_id", Body, Int, True, "The replica's consecutive batch number.")

const sync_digest =
  Param("digest", Body, Str, True, "The original batch's SHA-256 digest.")

fn cursor_schema() -> Json {
  object_schema([
    #("epoch", type_schema(Str)),
    #("seq", type_schema(Int)),
    #("commit_id", type_schema(Str)),
  ])
}

fn sync_cursor() -> Param {
  Param(
    "cursor",
    Body,
    Schema(cursor_schema()),
    True,
    "A verified base in the workspace's history.",
  )
}

fn sync_response(fields: List(#(String, Json))) -> Json {
  let properties = [#("status", type_schema(Str)), ..fields]
  json.object([
    #("type", json.string("object")),
    #("properties", json.object(properties)),
    #("required", json.array(["status"], json.string)),
  ])
}

fn sync_operation_schema() -> Json {
  let array = json.object([#("type", json.string("array"))])
  json.object([
    #("type", json.string("array")),
    #("minItems", json.int(3)),
    #("maxItems", json.int(3)),
    #("prefixItems", json.preprocessed_array([type_schema(Str), array, array])),
  ])
}

fn history_query_schema() -> Json {
  json.object([
    #("type", json.string("object")),
    #(
      "properties",
      json.object([
        #("object_id", type_schema(Str)),
        #("generation", type_schema(Int)),
        #("before", type_schema(Int)),
      ]),
    ),
    #("required", json.array(["object_id", "generation"], json.string)),
  ])
}

fn snapshot_response_schema(entry: Json) -> Json {
  let ordinary =
    sync_response([
      #("snapshot", cursor_schema()),
      #("members_rev", type_schema(Int)),
      #("workspace_revision", type_schema(Int)),
      #("entries", array_schema(entry)),
      #("next_page_token", nullable_schema(Str)),
      #("reason", type_schema(Str)),
    ])
  let body =
    json.object([
      #("type", json.string("object")),
      #(
        "properties",
        json.object([
          #("sha256", type_schema(Str)),
          #("size", type_schema(Int)),
          #("url", type_schema(Str)),
          #("text", type_schema(Str)),
        ]),
      ),
      #("required", json.array(["sha256", "size", "url"], json.string)),
    ])
  let version =
    object_schema([
      #("cursor", cursor_schema()),
      #("content_rev", type_schema(Int)),
      #("updated_at", type_schema(Int)),
      #("author_id", nullable_schema(Str)),
      #("device_label", nullable_schema(Str)),
      #("body", body),
    ])
  let history =
    object_schema([
      #("status", json.object([#("const", json.string("ok"))])),
      #("kind", json.object([#("const", json.string("document_history"))])),
      #("snapshot", cursor_schema()),
      #("object_id", type_schema(Str)),
      #("generation", type_schema(Int)),
      #("versions", array_schema(version)),
      #("next_before", nullable_schema(Int)),
    ])
  let without_kind =
    json.object([
      #("not", json.object([#("required", json.array(["kind"], json.string))])),
    ])
  let ordinary =
    json.object([
      #("allOf", json.preprocessed_array([ordinary, without_kind])),
    ])
  json.object([#("oneOf", json.preprocessed_array([ordinary, history]))])
}

fn synchronization() -> List(Op) {
  let read = Authenticated(model.ScopeRead)
  let write = Authenticated(model.ScopeWrite)
  let cursor = Schema(cursor_schema())
  let entry = json.object([#("type", json.string("object"))])
  let commit =
    object_schema([
      #("cursor", cursor_schema()),
      #("parent_commit_id", type_schema(Str)),
      #("workspace_revision", type_schema(Int)),
      #("changes", array_schema(entry)),
      #("receipts", array_schema(entry)),
    ])
  let receipt_response =
    sync_response([
      #("receipt", entry),
      #("missing", array_schema(entry)),
      #("reason", type_schema(Str)),
    ])
  [
    Op(
      name: "sync.snapshot",
      method: Post,
      path: ws_path("/sync/snapshot"),
      summary: "Read a page of the authorized workspace snapshot or a document's published history at a fixed commit.",
      policy: read,
      params: [
        ws_param,
        sync_limit,
        Param("snapshot", Body, cursor, False, "The fixed snapshot identity."),
        Param(
          "history",
          Body,
          Schema(history_query_schema()),
          False,
          "Read one document's history. Continue with the returned snapshot and next_before. Require kind=document_history in the reply.",
        ),
        sync_page_token,
      ],
      returns: snapshot_response_schema(entry),
      run: synchronize(wire.snapshot),
    ),
    Op(
      name: "sync.pull",
      method: Post,
      path: ws_path("/sync/pull"),
      summary: "Read authorized changes after a verified cursor, up to a fixed commit.",
      policy: read,
      params: [
        ws_param,
        Param("epoch", Body, Str, True, "The cursor epoch."),
        Param(
          "after",
          Body,
          Int,
          True,
          "The last fully applied sequence number.",
        ),
        Param("commit_id", Body, Str, True, "The cursor commit identity."),
        sync_limit,
        Param(
          "through",
          Body,
          cursor,
          False,
          "The fixed upper bound of the pull.",
        ),
        sync_page_token,
      ],
      returns: sync_response([
        #("through", cursor_schema()),
        #("cursor", cursor_schema()),
        #("commits", array_schema(commit)),
        #("next_page_token", nullable_schema(Str)),
        #("reason", type_schema(Str)),
      ]),
      run: synchronize(wire.pull),
    ),
    Op(
      name: "sync.push",
      method: Post,
      path: ws_path("/sync/push"),
      summary: "Conditionally publish or cancel one immutable replica batch.",
      policy: write,
      params: [
        ws_param,
        sync_replica_id,
        sync_batch_id,
        sync_digest,
        sync_cursor(),
        Param("consumed", Body, Int, True, "The last durably consumed receipt."),
        Param(
          "operations",
          Body,
          Schema(array_schema(sync_operation_schema())),
          False,
          "Frozen [op_id, dependencies, command] arrays, encoded exactly as the SHA-256 input.",
        ),
        Param(
          "cancel",
          Body,
          Bool,
          False,
          "Cancel the original batch using its digest.",
        ),
      ],
      returns: receipt_response,
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use answer <- arg(synchronize(wire.push)(ctx, args))
        case
          json.parse(
            json.to_string(answer),
            decode.at(["status"], decode.string),
          )
        {
          Ok("committed") ->
            hubs.publish(
              ctx.services.events,
              ws_id,
              event.WorkspaceChanged("sync", "", 0),
            )
          _ -> Nil
        }
        Ok(answer)
      },
    ),
    Op(
      name: "sync.status",
      method: Post,
      path: ws_path("/sync/status"),
      summary: "Look up the outcome of the caller's original batch.",
      policy: read,
      params: [
        ws_param,
        sync_replica_id,
        sync_batch_id,
        sync_digest,
        sync_cursor(),
      ],
      returns: receipt_response,
      run: synchronize(wire.status),
    ),
  ]
}

fn import_reference_schema() -> Json {
  object_schema([
    #("upload_id", type_schema(Str)),
    #("key", type_schema(Str)),
    #("sha256", type_schema(Str)),
  ])
}

fn importer_failure(error: importer.Error) -> Failure {
  case error {
    importer.Stage(error) -> stage_failure(error)
    importer.Storage(error) -> from_problem(problem.storage_problem(error))
    importer.Index(problem) -> from_problem(problem)
    importer.Archive(error) ->
      InvalidArgument("Invalid ZIP: " <> string.inspect(error))
    importer.InvalidPath(path) ->
      InvalidArgument("Invalid archive path: " <> path)
    importer.DuplicatePath(path) -> Conflict("Duplicate archive path: " <> path)
    importer.InvalidText(path) -> InvalidArgument("Invalid UTF-8: " <> path)
    importer.UnsupportedMedia(path) ->
      Rejected(
        400,
        "unsupported_media",
        "The import contains an unsupported media file.",
        json.object([#("path", json.string(path))]),
      )
    importer.TooLarge(path) ->
      Rejected(
        413,
        "too_large",
        "Import member exceeds the byte limit.",
        json.object([#("path", json.string(path))]),
      )
    importer.NoDocuments ->
      InvalidArgument("The import contains no Markdown documents.")
    importer.PrivateBackup ->
      InvalidArgument(
        "Restore the complete device backup locally before selecting documents to publish.",
      )
    importer.Conflict ->
      Conflict("The staged import no longer matches the requested manifest.")
  }
}

fn synchronize(
  operation: fn(port.Storage, String, sync_model.Actor, Args, Int) ->
    Result(Json, Problem),
) -> fn(AuthContext, Args) -> Result(Json, Failure) {
  fn(ctx, args) {
    use ws_id <- arg(str(args, "workspace_id"))
    use _ <- with(access.valid_id(ws_id))
    use actor <- with(context.sync_actor(ctx))
    operation(
      ctx.services.storage,
      ws_id,
      actor,
      args,
      ctx.services.max_op_body_bytes,
    )
    |> result.map_error(from_problem)
  }
}

fn stage_schema() -> Json {
  object_schema([
    #("upload_id", type_schema(Str)),
    #("kind", type_schema(Str)),
    #("sha256", type_schema(Str)),
    #("size", type_schema(Int)),
    #("part_bytes", type_schema(Int)),
    #("next_offset", type_schema(Int)),
    #("sealed", type_schema(Bool)),
    #("ext", nullable_schema(Str)),
  ])
}

fn stages() -> List(Op) {
  let write = Authenticated(model.ScopeWrite)
  let upload = Param("upload_id", Path, Str, True, "The original upload ID.")
  [
    Op(
      name: "stage.start",
      method: Post,
      path: ws_path("/stages"),
      summary: "Reserve an upload for the authenticated author and audience.",
      policy: write,
      params: [
        ws_param,
        Param("upload_id", Body, Str, True, "The upload ID to reuse on retry."),
        Param("kind", Body, Str, True, "asset, markdown or zip."),
        Param("sha256", Body, Str, True, "SHA-256 of the original bytes."),
        Param("size", Body, Int, True, "The byte size of the original."),
        Param(
          "members_rev",
          Body,
          Int,
          True,
          "The expected membership revision.",
        ),
        Param(
          "target_id",
          Body,
          Str,
          False,
          "The target document, if it exists.",
        ),
        Param(
          "share_rev",
          Body,
          Int,
          False,
          "The target's expected share revision.",
        ),
      ],
      returns: stage_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use id <- arg(str(args, "upload_id"))
        use name <- arg(str(args, "kind"))
        use kind <- via_stage(stage.parse_kind(name))
        use hash <- arg(str(args, "sha256"))
        use size <- arg(required(opt_int(args, "size"), "size"))
        use members <- arg(required(opt_int(args, "members_rev"), "members_rev"))
        use target <- arg(opt_str(args, "target_id"))
        use shared <- arg(opt_int(args, "share_rev"))
        use target <- arg(case target, shared {
          Some(target), Some(shared) -> Ok(Some(#(target, shared)))
          None, None -> Ok(None)
          _, _ ->
            Error(InvalidArgument("Supply target_id and share_rev together."))
        })
        use #(scope, authorize) <- arg(stage_scope(ctx, ws_id))
        let plan = stage.Plan(kind, hash, size, stage.Audience(members, target))
        let maximum = case kind {
          stage.Markdown -> service.max_doc_bytes()
          _ -> ctx.services.max_asset_bytes
        }
        use status <- arg(stage_result(
          ctx,
          ws_id,
          stage.start(scope, id, plan, maximum, authorize),
        ))
        Ok(stage_json(id, status))
      },
    ),
    Op(
      name: "stage.status",
      method: Get,
      path: ws_path("/stages/{upload_id}"),
      summary: "Read how much of the author's upload is durably staged.",
      policy: write,
      params: [ws_param, upload],
      returns: stage_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use id <- arg(str(args, "upload_id"))
        use #(scope, authorize) <- arg(stage_scope(ctx, ws_id))
        use plan <- arg(stage_result(ctx, ws_id, stage.plan(scope, id)))
        use _ <- with(authorize(plan.audience))
        use status <- arg(stage_result(ctx, ws_id, stage.status(scope, id)))
        Ok(stage_json(id, status))
      },
    ),
    Op(
      name: "stage.seal",
      method: Post,
      path: ws_path("/stages/{upload_id}/seal"),
      summary: "Verify the original SHA-256 and seal the staged bytes.",
      policy: write,
      params: [ws_param, upload],
      returns: stage_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use id <- arg(str(args, "upload_id"))
        use #(scope, authorize) <- arg(stage_scope(ctx, ws_id))
        use status <- arg(stage_result(
          ctx,
          ws_id,
          stage.seal(scope, id, authorize),
        ))
        Ok(stage_json(id, status))
      },
    ),
    Op(
      name: "import.prepare",
      method: Post,
      path: ws_path("/import/prepare"),
      summary: "Verify a staged Markdown or ZIP original and prepare its publishable manifest.",
      policy: write,
      params: [
        ws_param,
        Param("upload_id", Body, Str, True, "The sealed original's upload ID."),
        Param("name", Body, Str, True, "Original file name."),
        Param(
          "recovery",
          Body,
          Bool,
          False,
          "Restore archived items into the trash view.",
        ),
      ],
      returns: object_schema([
        #("manifest", import_reference_schema()),
        #("count", type_schema(Int)),
        #("warnings", array_schema(type_schema(Str))),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use upload_id <- arg(str(args, "upload_id"))
        use name <- arg(str(args, "name"))
        use recovery <- arg(opt_bool(args, "recovery"))
        let prepare = case option.unwrap(recovery, False) {
          True -> importer.prepare_recovery
          False -> importer.prepare
        }
        use #(scope, authorize) <- arg(stage_scope(ctx, ws_id))
        use manifest <- arg(
          prepare(
            scope,
            upload_id,
            name,
            service.max_doc_bytes(),
            ctx.services.max_asset_bytes,
            authorize,
          )
          |> result.map_error(importer_failure),
        )
        let reference = importer.reference(manifest)
        Ok(
          json.object([
            #(
              "manifest",
              json.object([
                #("upload_id", json.string(reference.upload_id)),
                #("key", json.string(reference.key)),
                #("sha256", json.string(reference.sha256)),
              ]),
            ),
            #("count", json.int(importer.count(manifest))),
            #("warnings", json.array(importer.warnings(manifest), json.string)),
          ]),
        )
      },
    ),
    Op(
      name: "export.prepare",
      method: Post,
      path: ws_path("/export/snapshot"),
      summary: "Prepare a verified ZIP from a fixed commit. The whole workspace includes server trash and published originals. A selected document includes only its own referenced originals.",
      policy: Authenticated(model.ScopeRead),
      params: [
        ws_param,
        Param(
          "cursor",
          Body,
          Schema(cursor_schema()),
          False,
          "Export this verified commit.",
        ),
        Param(
          "object_id",
          Body,
          Str,
          False,
          "Export one document and its original media.",
        ),
      ],
      returns: export_download_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use object <- arg(opt_str(args, "object_id"))
        use cursor <- arg(decode_arg(
          args,
          "cursor",
          head.cursor_decoder(),
          "a commit cursor",
        ))
        use root <- with(access.resolve(ctx, ws_id, model.Member))
        case root {
          access.Ordinary(_) ->
            Error(from_problem(problem.Conflict("sync_not_enabled")))
          access.Synced(current) -> {
            use view <- with(case cursor {
              None -> Ok(current)
              Some(at) -> state.checked_view(current, at)
            })
            prepare_export(ctx, ws_id, view, object)
          }
        }
      },
    ),
  ]
}

fn export_download_schema() -> Json {
  object_schema([
    #("name", type_schema(Str)),
    #("content_type", type_schema(Str)),
    #("size", type_schema(Int)),
    #("url", type_schema(Str)),
    #("cursor", cursor_schema()),
    #("scope", type_schema(Str)),
    #("includes_trash", type_schema(Bool)),
  ])
}

fn export_choice_schema() -> Json {
  json.object([
    #(
      "oneOf",
      json.preprocessed_array([file_schema(), export_download_schema()]),
    ),
  ])
}

fn prepare_export(
  ctx: AuthContext,
  ws_id: String,
  view: state.View,
  object: Option(String),
) -> Result(Json, Failure) {
  use actor <- with(context.sync_actor(ctx))
  let root = ctx.services.storage
  let originals = context.workspace_storage(root, ws_id)
  let at = state.cursor(view)
  let export_id = id.random_hex(16)
  use scope <- via_stage(stage.make(root, ws_id, actor.user_id))
  let authorize = fn() {
    published.authorize_cursor(root, ws_id, actor, at)
    |> result.map(fn(_) { Nil })
  }
  use file <- with(published.export_zip(
    view,
    originals,
    stage.export_storage(scope),
    at.commit_id <> "/" <> export_id <> ".zip",
    object,
    authorize,
  ))
  use _ <- with(authorize())
  let export_scope = case object {
    None -> "workspace"
    Some(_) -> "document"
  }
  Ok(
    json.object([
      #("name", json.string("kozo-workspace.zip")),
      #("content_type", json.string("application/zip")),
      #("size", json.int(file.size)),
      #("cursor", head.cursor_json(at)),
      #("scope", json.string(export_scope)),
      #("includes_trash", json.bool(option.is_none(object))),
      #(
        "url",
        json.string(
          "/api/v1/workspaces/"
          <> ws_id
          <> "/export/snapshots/"
          <> export_id
          <> "?epoch="
          <> at.epoch
          <> "&seq="
          <> int.to_string(at.seq)
          <> "&commit_id="
          <> at.commit_id,
        ),
      ),
    ]),
  )
}

pub fn stage_scope(
  ctx: AuthContext,
  ws_id: String,
) -> Result(#(stage.Scope, stage.Authorize), Failure) {
  use actor <- result.try(
    context.sync_actor(ctx) |> result.map_error(from_problem),
  )
  use _ <- result.try(access.valid_id(ws_id) |> result.map_error(from_problem))
  use scope <- result.map(
    stage.make(ctx.services.storage, ws_id, actor.user_id)
    |> result.map_error(stage_failure),
  )
  #(scope, fn(audience: stage.Audience) {
    use view <- result.try(stage_view(ctx, ws_id))
    state.check_audience(view, audience.members_rev, audience.target)
  })
}

fn stage_view(ctx: AuthContext, ws_id: String) -> Result(state.View, Problem) {
  use resolved <- result.try(access.resolve(ctx, ws_id, model.Member))
  case resolved {
    access.Synced(view) -> Ok(view)
    access.Ordinary(_) -> Error(problem.Conflict("sync_not_enabled"))
  }
}

/// A late or absent stage never reveals state after the caller loses access.
pub fn stage_result(
  ctx: AuthContext,
  ws_id: String,
  outcome: Result(a, stage.Error),
) -> Result(a, Failure) {
  case outcome {
    Ok(value) -> Ok(value)
    Error(stage.Denied(error)) -> Error(from_problem(error))
    Error(error) -> {
      use _ <- result.try(
        stage_view(ctx, ws_id) |> result.map_error(from_problem),
      )
      Error(stage_failure(error))
    }
  }
}

fn via_stage(
  value: Result(a, stage.Error),
  next: fn(a) -> Result(b, Failure),
) -> Result(b, Failure) {
  value |> result.map_error(stage_failure) |> result.try(next)
}

pub fn stage_failure(error: stage.Error) -> Failure {
  case error {
    stage.Invalid -> InvalidArgument("Invalid upload metadata or part offset.")
    stage.BadBody -> InvalidArgument("The upload part had the wrong length.")
    stage.Missing -> NotFound("No such upload.")
    stage.Conflict ->
      Conflict("This upload position already holds different bytes.")
    stage.Incomplete -> Conflict("The original is missing upload parts.")
    stage.HashMismatch ->
      Rejected(
        422,
        "hash_mismatch",
        "The bytes do not match the expected SHA-256.",
        json.object([]),
      )
    stage.TooLarge(limit) ->
      Rejected(
        413,
        "too_large",
        "The original exceeds the upload limit.",
        json.object([#("limit", json.int(limit))]),
      )
    stage.Denied(p) -> from_problem(p)
    stage.Media(e) -> media_failure(e)
    stage.Store(e) -> from_problem(problem.storage_problem(e))
  }
}

pub fn stage_json(id: String, status: stage.Status) -> Json {
  let ext = case status.seal {
    Some(sealed) -> sealed.ext
    None -> None
  }
  json.object([
    #("upload_id", json.string(id)),
    #("kind", json.string(stage.kind_name(status.plan.kind))),
    #("sha256", json.string(status.plan.sha256)),
    #("size", json.int(status.plan.size)),
    #("part_bytes", json.int(stage.part_bytes)),
    #("next_offset", json.int(status.next_offset)),
    #("sealed", json.bool(option.is_some(status.seal))),
    #("ext", json.nullable(ext, json.string)),
  ])
}

fn control_plane() -> List(Op) {
  let read = Authenticated(model.ScopeRead)
  let write = Authenticated(model.ScopeWrite)
  let admin = Authenticated(model.ScopeAdmin)
  let token_issue_params = [
    Param("name", Body, Str, True, "What the token is for."),
    Param("scopes", Body, StrList, True, "Any of read, write, share, admin."),
    Param(
      "expires_in_days",
      Body,
      Int,
      False,
      "1 to 3650; never expires if omitted.",
    ),
  ]
  let token_issue_response =
    object_schema([
      #("token", token_schema()),
      #("secret", type_schema(Str)),
    ])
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
      summary: "Issue a personal access token for agents. Needs a web session or an admin token, and scopes cannot exceed the caller's.",
      policy: admin,
      params: token_issue_params,
      returns: token_issue_response,
      run: fn(ctx, args) {
        case dict.has_key(args, "operation_id") {
          True ->
            Error(InvalidArgument(
              "Use token.create_sync for issuance with an operation ID.",
            ))
          False -> issue_token(ctx, args, None)
        }
      },
    ),
    Op(
      name: "token.create_sync",
      method: Post,
      path: "/api/v1/sync/tokens",
      summary: "Issue a personal access token once under a stable operation ID. The secret is returned only by the first successful reply.",
      policy: admin,
      params: [
        Param("operation_id", Body, Str, True, "Stable issuance ID."),
        ..token_issue_params
      ],
      returns: token_issue_response,
      run: fn(ctx, args) {
        use operation <- arg(str(args, "operation_id"))
        issue_token(ctx, args, Some(operation))
      },
    ),
    Op(
      name: "token.status",
      method: Get,
      path: "/api/v1/tokens/status",
      summary: "Look up a personal access token issuance by its original operation ID.",
      policy: read,
      params: [
        Param("operation_id", Query, Str, True, "The original issuance ID."),
      ],
      returns: object_schema([#("token", token_schema())]),
      run: fn(ctx, args) {
        use id <- arg(str(args, "operation_id"))
        use token <- with(tokens.status(ctx, id))
        Ok(json.object([#("token", tokens.to_json(token))]))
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
        use all <- with(workspace.list_mine_with_mode(ctx))
        Ok(
          json.object([
            #(
              "workspaces",
              json.array(all, fn(p) { workspace.to_json_mode(p.0, p.1, p.2) }),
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
      params: [
        Param("name", Body, Str, True, "Display name."),
        Param("sync_mode", Body, Str, False, "Ordinary files: `files`."),
      ],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use name <- arg(str(args, "name"))
        use mode <- arg(opt_str(args, "sync_mode"))
        use _ <- arg(case mode {
          None | Some("files") -> Ok(Nil)
          Some(_) ->
            Error(InvalidArgument(
              "Use workspace.create_sync to create a synchronized workspace.",
            ))
        })
        use ws <- with(workspace.create(ctx, name))
        workspace_answer(ws, model.Owner, "files")
      },
    ),
    Op(
      name: "workspace.create_sync",
      method: Post,
      path: "/api/v1/sync/workspaces",
      summary: "Create a synchronized workspace using a stable creation ID.",
      policy: write,
      params: [
        Param("name", Body, Str, True, "Display name."),
        Param(
          "creation_id",
          Body,
          Str,
          True,
          "ID to reuse if the answer is lost.",
        ),
      ],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use name <- arg(str(args, "name"))
        use creation_id <- arg(str(args, "creation_id"))
        use ws <- with(workspace.create_sync(ctx, name, creation_id))
        use member <- with(access.check(ws, actor(ctx), model.Member))
        workspace_answer(ws, member.role, "sync_v1")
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
        use #(ws, role, mode) <- with(workspace.get_with_mode(ctx, ws_id))
        workspace_answer(ws, role, mode)
      },
    ),
    Op(
      name: "workspace.update",
      method: Patch,
      path: ws_path(""),
      summary: "Rename a workspace (admin).",
      policy: write,
      params: [
        account_sync_param(),
        ws_param,
        Param("name", Body, Str, True, "New display name."),
      ],
      returns: object_schema([#("workspace", workspace_schema())]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use guard <- arg(account_guard(args))
        use name <- arg(str(args, "name"))
        use #(ws, role) <- with(workspace.rename_guarded(
          ctx,
          ws_id,
          name,
          guard,
        ))
        workspace_answer(ws, role, case guard {
          Some(_) -> "sync_v1"
          None -> "files"
        })
      },
    ),
    Op(
      name: "workspace.delete",
      method: Delete,
      path: ws_path(""),
      summary: "Delete a workspace (owner). Its files stay in the instance storage for the operator.",
      policy: admin,
      params: [account_sync_param(), ws_param],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use guard <- arg(account_guard(args))
        use _ <- with(case guard {
          None -> workspace.delete(ctx, ws_id)
          Some(guard) -> workspace.delete_at(ctx, ws_id, guard)
        })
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
      returns: json.object([
        #("type", json.string("object")),
        #(
          "properties",
          json.object([
            #("members", array_schema(member_schema())),
            #("members_rev", type_schema(Int)),
          ]),
        ),
        #("required", json.array(["members"], json.string)),
      ]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use #(ms, rev) <- with(workspace.members(ctx, ws_id))
        let version = case rev {
          Some(rev) -> [#("members_rev", json.int(rev))]
          None -> []
        }
        Ok(
          json.object([
            #(
              "members",
              json.array(ms, fn(p) { workspace.member_json(p.0, p.1) }),
            ),
            ..version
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
        account_sync_param(),
        ws_param,
        Param("user_id", Path, Str, True, "The member's user id."),
        Param("role", Body, Str, True, "owner, admin or member."),
      ],
      returns: object_schema([#("role", type_schema(Str))]),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use guard <- arg(account_guard(args))
        use user_id <- arg(str(args, "user_id"))
        use role_name <- arg(str(args, "role"))
        use role <- with(access.parse_role(role_name))
        use m <- with(workspace.update_role_guarded(
          ctx,
          ws_id,
          user_id,
          role,
          guard,
        ))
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
        account_sync_param(),
        ws_param,
        Param("user_id", Path, Str, True, "The member's user id."),
      ],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use guard <- arg(account_guard(args))
        use user_id <- arg(str(args, "user_id"))
        use _ <- with(workspace.remove_member_guarded(
          ctx,
          ws_id,
          user_id,
          guard,
        ))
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
        account_sync_param(),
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
        use guard <- arg(account_guard(args))
        use role_name <- arg(opt_str(args, "role"))
        use ttl <- arg(opt_int(args, "ttl_seconds"))
        use role <- with(access.parse_role(option.unwrap(role_name, "member")))
        use #(invite, secret) <- with(workspace.create_invite_guarded(
          ctx,
          ws_id,
          role,
          option.unwrap(ttl, 604_800),
          guard,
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
        use #(ws, role, mode) <- with(workspace.accept_invite_with_mode(
          ctx,
          secret,
        ))
        workspace_answer(ws, role, mode)
      },
    ),
    Op(
      name: "workspace.invites.revoke",
      method: Delete,
      path: ws_path("/invites/{invite_id}"),
      summary: "Revoke an invite (admin).",
      policy: admin,
      params: [
        account_sync_param(),
        ws_param,
        Param("invite_id", Path, Str, True, "`inv_...`"),
      ],
      returns: ok_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use guard <- arg(account_guard(args))
        use invite_id <- arg(str(args, "invite_id"))
        use _ <- with(workspace.revoke_invite_guarded(
          ctx,
          ws_id,
          invite_id,
          guard,
        ))
        ok()
      },
    ),
  ]
}

fn issue_token(
  ctx: AuthContext,
  args: Args,
  operation: Option(String),
) -> Result(Json, Failure) {
  use name <- arg(str(args, "name"))
  use names <- arg(str_list(args, "scopes"))
  use days <- arg(opt_int(args, "expires_in_days"))
  use scopes <- arg(
    list.try_map(names, fn(name) {
      model.parse_scope(name)
      |> result.replace_error(InvalidArgument("unknown scope: " <> name))
    }),
  )
  use issued <- with(case operation {
    None -> tokens.create(ctx, name, scopes, days)
    Some(id) -> tokens.create_once(ctx, name, scopes, days, id)
  })
  Ok(
    json.object([
      #("token", tokens.to_json(issued.token)),
      #("secret", json.string(issued.secret)),
    ]),
  )
}

// ---------------------------------------------------------------- documents

fn account_sync_param() -> Param {
  Param(
    "sync",
    Body,
    Schema(
      object_schema([
        #("idempotency_key", type_schema(Str)),
        #("cursor", cursor_schema()),
        #("if_revision", type_schema(Int)),
      ]),
    ),
    False,
    "The confirmed workspace revision and stable operation identity.",
  )
}

fn account_guard(args: Args) -> Result(Option(workspace.WriteGuard), Failure) {
  use fields <- result.try(sync_fields(args))
  case fields {
    None -> Ok(None)
    Some(fields) -> {
      use key <- result.try(guard_string(fields, "idempotency_key"))
      use rev <- result.try(guard_int(fields, "if_revision"))
      use cursor <- result.map(
        decode_arg(fields, "cursor", head.cursor_decoder(), "a commit cursor")
        |> result.try(sync_need(_, "sync.cursor")),
      )
      Some(workspace.WriteGuard(key, rev, cursor))
    }
  }
}

type SyncWrite {
  SyncWrite(key: String, base: sync_model.Cursor, fields: Args)
}

fn sync_precondition(field: String) -> Failure {
  from_problem(problem.PreconditionRequired(
    "The synchronized write requires " <> field <> ".",
  ))
}

fn sync_param() -> Param {
  Param(
    "sync",
    Body,
    Schema(
      json.object([
        #("type", json.string("object")),
        #(
          "properties",
          json.object([
            #("idempotency_key", type_schema(Str)),
            #("cursor", cursor_schema()),
            #("object_id", type_schema(Str)),
            #("parent_id", nullable_schema(Str)),
            #("destination_name", type_schema(Str)),
            #("generation", type_schema(Int)),
            #("location_rev", type_schema(Int)),
            #("content_rev", type_schema(Int)),
            #("share_rev", type_schema(Int)),
            #("members_rev", type_schema(Int)),
            #("tree_rev", type_schema(Int)),
            #(
              "targets",
              array_schema(
                object_schema([
                  #("object_id", type_schema(Str)),
                  #("generation", type_schema(Int)),
                  #("tree_rev", type_schema(Int)),
                ]),
              ),
            ),
            #("nonce", type_schema(Str)),
            #("manifest", import_reference_schema()),
          ]),
        ),
        #("required", json.array(["idempotency_key", "cursor"], json.string)),
      ]),
    ),
    False,
    "Stable operation ID, a verified cursor and the operation's object/version preconditions in synchronized workspaces.",
  )
}

fn write_op(
  name name: String,
  method method: Method,
  path path: String,
  summary summary: String,
  policy policy: AuthPolicy,
  params params: List(Param),
  returns returns: Json,
  run legacy: fn(AuthContext, Args, service.Workspace) -> Result(Json, Failure),
) -> Op {
  Op(
    name:,
    method:,
    path:,
    summary:,
    policy:,
    params: [sync_param(), ..params],
    returns:,
    run: fn(ctx, args) {
      use ws_id <- arg(str(args, "workspace_id"))
      use resolved <- with(access.resolve(ctx, ws_id, model.Member))
      case resolved {
        access.Ordinary(storage) ->
          case dict.has_key(args, "sync") {
            True ->
              Error(Rejected(
                409,
                "sync_not_enabled",
                "Workspace uses ordinary files.",
                json.object([]),
              ))
            False -> legacy(ctx, args, ordinary_docs(ctx, ws_id, storage))
          }
        access.Synced(view) -> synced_write(ctx, ws_id, view, name, args)
      }
    },
  )
}

fn sync_fields(args: Args) -> Result(Option(Args), Failure) {
  decode_arg(
    args,
    "sync",
    decode.dict(decode.string, decode.dynamic),
    "an object",
  )
}

fn sync_write_preconditions(args: Args) -> Result(SyncWrite, Failure) {
  use fields <- result.try(
    sync_fields(args) |> result.try(sync_need(_, "sync")),
  )
  use key <- result.try(guard_string(fields, "idempotency_key"))
  use base <- result.map(
    decode_arg(fields, "cursor", head.cursor_decoder(), "a commit cursor")
    |> result.try(sync_need(_, "sync.cursor")),
  )
  SyncWrite(key, base, fields)
}

fn sync_need(value: Option(a), field: String) -> Result(a, Failure) {
  option.to_result(value, sync_precondition(field))
}

fn guard_string(fields: Args, field: String) -> Result(String, Failure) {
  use value <- result.try(
    opt_str(fields, field) |> result.try(sync_need(_, "sync." <> field)),
  )
  case value {
    "" -> Error(sync_precondition("sync." <> field))
    _ -> Ok(value)
  }
}

fn guard_int(fields: Args, field: String) -> Result(Int, Failure) {
  use value <- result.try(
    opt_int(fields, field) |> result.try(sync_need(_, "sync." <> field)),
  )
  case value >= 0 {
    True -> Ok(value)
    False ->
      Error(InvalidArgument("The revision or generation must be nonnegative."))
  }
}

fn checked_parent(
  fields: Args,
  history: fn() -> Result(state.View, Failure),
) -> Result(sync_model.Target, Failure) {
  case dict.get(fields, "parent_id") {
    Error(_) -> Error(sync_precondition("sync.parent_id"))
    Ok(_) -> {
      use parent <- result.try(opt_str(fields, "parent_id"))
      case parent {
        None -> Ok(sync_model.Target("", 0))
        Some(parent) -> {
          use base <- result.try(history())
          use object <- result.try(
            state.object(base, parent) |> result.map_error(from_problem),
          )
          case object.kind, object.deleted_at {
            sync_model.Folder, None ->
              Ok(sync_model.Target(parent, object.generation))
            _, _ ->
              Error(Conflict(
                "The selected parent folder is absent from the frozen base.",
              ))
          }
        }
      }
    }
  }
}

fn guarded_target(fields: Args) -> Result(sync_model.Target, Failure) {
  use object_id <- result.try(guard_string(fields, "object_id"))
  use generation <- result.map(guard_int(fields, "generation"))
  sync_model.Target(object_id, generation)
}

fn guarded_audience(
  fields: Args,
  is_new: Bool,
) -> Result(sync_model.Audience, Failure) {
  use members_rev <- result.try(guard_int(fields, "members_rev"))
  use share_rev <- result.map(case is_new {
    True -> Ok(0)
    False -> guard_int(fields, "share_rev")
  })
  sync_model.Audience(members_rev, share_rev)
}

fn inline(content: String) -> sync_model.Body {
  sync_model.Inline(<<content:utf8>>)
}

fn synced_write(
  ctx: AuthContext,
  ws_id: String,
  current: state.View,
  operation: String,
  args: Args,
) -> Result(Json, Failure) {
  use guard <- arg(sync_write_preconditions(args))
  use actor <- with(context.sync_actor(ctx))
  let root = ctx.services.storage
  let history = fn() {
    state.checked_view(current, guard.base)
    |> result.map_error(from_problem)
  }
  use commands <- arg(sync_commands(operation, args, guard.fields, history))
  let operations =
    list.index_map(commands, fn(command, n) {
      sync_model.Operation(
        id.sha256_hex(guard.key <> ":" <> int.to_string(n)),
        [],
        command,
      )
    })
  use receipt <- with(engine.push(
    root,
    ws_id,
    actor,
    sync_model.Batch(
      sync_model.Idempotent(guard.key),
      digest.digest(operations),
      guard.base,
      0,
      operations,
    ),
  ))
  case receipt.decision {
    sync_model.Accepted(outcomes) -> {
      case receipt.cursor.seq > state.cursor(current).seq {
        True ->
          hubs.publish(
            ctx.services.events,
            ws_id,
            event.WorkspaceChanged("sync", "", 0),
          )
        False -> Nil
      }
      let published_at = fn() {
        state.current(root, ws_id, actor, model.Member)
        |> result.try(state.checked_view(_, receipt.cursor))
        |> result.map_error(from_problem)
      }
      sync_write_answer(ctx, ws_id, operation, args, outcomes, published_at)
    }
    sync_model.Rejected(code) ->
      Error(Rejected(
        409,
        code,
        "The synchronized write was rejected.",
        json.object([
          #("cursor", head.cursor_json(receipt.cursor)),
        ]),
      ))
    sync_model.Cancelled ->
      Error(Conflict("The original synchronized write was cancelled."))
  }
}

fn sync_commands(
  operation: String,
  args: Args,
  fields: Args,
  history: fn() -> Result(state.View, Failure),
) -> Result(List(sync_model.Command), Failure) {
  case operation {
    "doc.create" -> {
      use title <- arg(str(args, "title"))
      use content <- arg(opt_str(args, "content"))
      use font <- arg(opt_font(args))
      use tags <- arg(opt_str_list(args, "tags"))
      use contents <- arg(
        service.created_content(
          title,
          option.unwrap(content, ""),
          font,
          option.unwrap(tags, []),
        )
        |> result.map_error(doc_failure),
      )
      create_sync_document(
        fields,
        history,
        doc_path.slugify(title) <> ".md",
        contents,
      )
    }
    "doc.write" -> {
      use path <- arg(str(args, "path"))
      use _ <- arg(doc_path.check(path) |> result.map_error(InvalidArgument))
      use content <- arg(str(args, "content"))
      use generation <- arg(opt_int(fields, "generation"))
      case generation {
        None -> {
          use base <- arg(opt_str(args, "base_rev"))
          case base {
            None ->
              create_sync_document(
                fields,
                history,
                doc_path.split(path).1,
                content,
              )
            Some(_) -> Error(sync_precondition("sync.generation"))
          }
        }
        Some(_) -> write_sync_document(args, fields, history, content)
      }
    }
    "doc.edit" | "doc.update" -> {
      use target <- arg(guarded_target(fields))
      use base <- arg(history())
      use object <- with(state.object(base, target.id))
      use expected <- arg(guard_int(fields, "content_rev"))
      use _ <- arg(
        case
          object.generation == target.generation
          && object.content_rev == expected
        {
          True -> Ok(Nil)
          False ->
            Error(Conflict(
              "The requested document is not the edited base version.",
            ))
        },
      )
      use raw <- with(state.body(base, target.id))
      use text <- arg(
        bit_array.to_string(raw)
        |> result.replace_error(InvalidArgument("The document is not UTF-8.")),
      )
      use content <- arg(case operation {
        "doc.edit" -> {
          use edits <- arg(edits_arg(args))
          case edits {
            [] -> Error(InvalidArgument("no edits were given"))
            _ ->
              service.apply_edits(text, edits) |> result.map_error(doc_failure)
          }
        }
        _ -> {
          use title <- arg(opt_str(args, "title"))
          use font <- arg(opt_font(args))
          use tags <- arg(opt_str_list(args, "tags"))
          service.patched_content(text, title, font, tags)
          |> result.map_error(doc_failure)
        }
      })
      write_sync_document(args, fields, history, content)
    }
    "doc.move" | "folder.move" -> {
      use target <- arg(guarded_target(fields))
      use location_rev <- arg(guard_int(fields, "location_rev"))
      use parent <- arg(checked_parent(fields, history))
      use from <- arg(str(args, "from"))
      use to <- arg(str(args, "to"))
      let dest = case operation, to == "" || string.ends_with(to, "/") {
        "doc.move", True -> doc_path.split(from).1
        "doc.move", False -> doc_path.split(to).1
        _, _ -> doc_path.split(to).1
      }
      use audience <- arg(guarded_audience(fields, operation == "folder.move"))
      Ok([
        sync_model.Move(target:, location_rev:, parent:, name: dest, audience:),
      ])
    }
    "folder.create" -> {
      use target <- arg(guard_string(fields, "object_id"))
      use parent <- arg(checked_parent(fields, history))
      use path <- arg(str(args, "path"))
      use name <- arg(
        doc_path.check_folder(path) |> result.map_error(InvalidArgument),
      )
      use audience <- arg(guarded_audience(fields, True))
      Ok([
        sync_model.CreateFolder(
          target,
          parent,
          doc_path.split(name).1,
          audience,
        ),
      ])
    }
    "doc.delete" | "folder.delete" -> {
      use target <- arg(guarded_target(fields))
      use location_rev <- arg(guard_int(fields, "location_rev"))
      use content_rev <- arg(guard_int(fields, "content_rev"))
      use tree_rev <- arg(guard_int(fields, "tree_rev"))
      use recursive <- arg(opt_bool(args, "recursive"))
      Ok([
        sync_model.Delete(
          target:,
          location_rev:,
          content_rev:,
          tree_rev:,
          recursive: option.unwrap(recursive, False),
        ),
      ])
    }
    "doc.trash.restore" -> {
      use target <- arg(guarded_target(fields))
      use parent <- arg(checked_parent(fields, history))
      use base <- arg(history())
      use object <- with(state.object(base, target.id))
      use audience <- arg(guarded_audience(fields, False))
      use destination <- arg(opt_str(fields, "destination_name"))
      let name = option.unwrap(destination, object.name)
      case name {
        "" -> Error(sync_precondition("sync.destination_name"))
        _ -> Ok([sync_model.Restore(target:, parent:, name:, audience:)])
      }
    }
    "doc.trash.purge" -> {
      let target = {
        use object_id <- decode.field("object_id", decode.string)
        use generation <- decode.field("generation", decode.int)
        use rev <- decode.field("tree_rev", decode.int)
        decode.success(sync_model.Purge(
          sync_model.Target(object_id, generation),
          rev,
        ))
      }
      use selected <- arg(decode_arg(
        fields,
        "targets",
        decode.list(target),
        "an array of trash identities",
      ))
      case selected {
        Some([]) -> Error(InvalidArgument("Choose the trash entries to purge."))
        Some(targets) -> Ok(targets)
        None -> {
          use target <- arg(guarded_target(fields))
          use rev <- arg(guard_int(fields, "tree_rev"))
          Ok([sync_model.Purge(target, rev)])
        }
      }
    }
    "asset.delete" -> {
      use hash <- arg(str(args, "hash"))
      use base <- arg(history())
      use found <- with(state.asset_by_hash(base, hash))
      use force <- arg(opt_bool(args, "force"))
      Ok([sync_model.RemoveAsset(hash, found.ext, option.unwrap(force, False))])
    }
    "share.create" -> {
      use target <- arg(guarded_target(fields))
      use content_rev <- arg(guard_int(fields, "content_rev"))
      use audience <- arg(guarded_audience(fields, False))
      use nonce <- arg(guard_string(fields, "nonce"))
      Ok([sync_model.OpenShare(target, nonce, content_rev, audience)])
    }
    "share.revoke" -> {
      use token <- arg(str(args, "token"))
      use target <- arg(guarded_target(fields))
      use rev <- arg(guard_int(fields, "share_rev"))
      Ok([sync_model.RevokeShare(token, target, rev)])
    }
    "import.markdown" -> {
      use name <- arg(str(args, "name"))
      use content <- arg(str(args, "content"))
      create_sync_document(
        fields,
        history,
        doc_path.slugify(doc_path.stem(name)) <> ".md",
        content,
      )
    }
    "import.zip" -> {
      let reference = {
        use upload_id <- decode.field("upload_id", decode.string)
        use key <- decode.field("key", decode.string)
        use sha256 <- decode.field("sha256", decode.string)
        decode.success(importer.Reference(upload_id, key, sha256))
      }
      use manifest <- arg(
        decode_arg(fields, "manifest", reference, "a prepared ZIP manifest")
        |> result.try(sync_need(_, "sync.manifest")),
      )
      use parent <- arg(checked_parent(fields, history))
      use audience <- arg(guarded_audience(fields, True))
      Ok([
        sync_model.ImportManifest(
          manifest.upload_id,
          manifest.key,
          manifest.sha256,
          parent,
          audience,
        ),
      ])
    }
    _ -> Error(InvalidArgument("Unknown synchronized operation."))
  }
}

fn create_sync_document(
  fields: Args,
  history: fn() -> Result(state.View, Failure),
  name: String,
  content: String,
) -> Result(List(sync_model.Command), Failure) {
  use id <- arg(guard_string(fields, "object_id"))
  use parent <- arg(checked_parent(fields, history))
  use audience <- arg(guarded_audience(fields, True))
  Ok([
    sync_model.CreateDocument(
      id:,
      parent:,
      name:,
      body: inline(content),
      audience:,
    ),
  ])
}

fn write_sync_document(
  args: Args,
  fields: Args,
  history: fn() -> Result(state.View, Failure),
  content: String,
) -> Result(List(sync_model.Command), Failure) {
  use target <- arg(guarded_target(fields))
  use content_rev <- arg(guard_int(fields, "content_rev"))
  use audience <- arg(guarded_audience(fields, False))
  use rename <- arg(opt_bool(args, "auto_rename"))
  let write =
    sync_model.Write(target:, content_rev:, body: inline(content), audience:)
  case option.unwrap(rename, False) {
    False -> Ok([write])
    True -> {
      use location_rev <- arg(guard_int(fields, "location_rev"))
      use base <- arg(history())
      use object <- with(state.object(base, target.id))
      use path <- with(state.path_of(base, target.id))
      let rename = service.automatic_name(path, object.body_hash, content)
      case rename {
        None -> Ok([write])
        Some(name) ->
          Ok([
            sync_model.WriteRenaming(
              target,
              content_rev,
              inline(content),
              audience,
              location_rev,
              name,
            ),
          ])
      }
    }
  }
}

fn sync_write_answer(
  ctx: AuthContext,
  ws_id: String,
  operation: String,
  args: Args,
  outcomes: List(sync_model.Outcome),
  published_at: fn() -> Result(state.View, Failure),
) -> Result(Json, Failure) {
  let outcome = list.first(outcomes)
  let path = fn() {
    outcome
    |> result.try(fn(item) { option.to_result(item.path, Nil) })
    |> result.replace_error(Unavailable(
      "The write's published path is unavailable.",
    ))
  }
  case operation {
    "doc.write"
    | "doc.create"
    | "doc.edit"
    | "doc.update"
    | "doc.trash.restore"
    | "import.markdown" -> {
      use id <- arg(
        outcome
        |> result.try(fn(item) { option.to_result(item.object_id, Nil) })
        |> result.replace_error(Unavailable(
          "The published document identity is missing.",
        )),
      )
      use view <- arg(published_at())
      use at <- with(state.path_of(view, id))
      use doc <- docs(service.get(synced_docs(ctx, ws_id, view), at))
      case operation {
        "import.markdown" ->
          imported_answer(Ok(transfer.Imported([doc.path], 0, [])))
        _ -> doc_answer(doc)
      }
    }
    "folder.create" -> {
      use at <- arg(path())
      Ok(
        json.object([
          #("folder", folder_json(service.Folder(at, doc_path.split(at).1))),
        ]),
      )
    }
    "doc.move" | "folder.move" -> {
      use from <- arg(str(args, "from"))
      use to <- arg(path())
      use extra <- arg(case operation {
        "folder.move" -> {
          use id <- arg(
            outcome
            |> result.try(fn(item) { option.to_result(item.object_id, Nil) })
            |> result.replace_error(Unavailable(
              "The published folder identity is missing.",
            )),
          )
          use view <- arg(published_at())
          use count <- with(published.count_docs(view, id))
          Ok([#("docs", json.int(count))])
        }
        _ -> Ok([])
      })
      Ok(
        json.object([
          #("from", json.string(from)),
          #("to", json.string(to)),
          ..extra
        ]),
      )
    }
    "doc.delete" -> {
      use target <- arg(
        outcome
        |> result.try(fn(item) { option.to_result(item.object_id, Nil) })
        |> result.replace_error(Unavailable("Missing deleted object.")),
      )
      use view <- arg(published_at())
      use object <- with(state.object(view, target))
      use origin <- with(state.trash_origin(view, target))
      Ok(
        json.object([
          #(
            "trashed",
            trashed_json(service.Trashed(
              target,
              origin,
              object.size,
              option.unwrap(object.deleted_at, object.updated_at),
            )),
          ),
        ]),
      )
    }
    "folder.delete" -> {
      use at <- arg(str(args, "path"))
      use view <- arg(published_at())
      use count <- with(
        fold_committed_changes(view, None, 0, fn(count, change) {
          Ok(case change {
            sync_model.ObjectChanged(object)
              if object.kind == sync_model.Document
            ->
              count
              + case object.deleted_at {
                Some(_) -> 1
                None -> 0
              }
            _ -> count
          })
        }),
      )
      Ok(
        json.object([#("path", json.string(at)), #("trashed", json.int(count))]),
      )
    }
    "doc.trash.purge" ->
      Ok(json.object([#("purged", json.int(list.length(outcomes)))]))
    "share.create" -> {
      use view <- arg(published_at())
      use token <- arg(
        outcome
        |> result.try(fn(item) { option.to_result(item.token, Nil) })
        |> result.replace_error(Unavailable(
          "The published share token is missing.",
        )),
      )
      use shared <- with(state.share(view, token))
      use value <- with(synced_share_json(ctx, view, shared))
      Ok(json.object([#("share", value)]))
    }
    "import.zip" -> {
      use view <- arg(published_at())
      use #(documents, assets) <- with(
        fold_committed_changes(view, None, #([], 0), fn(imported, change) {
          let #(documents, assets) = imported
          case change {
            sync_model.ObjectChanged(sync_model.Object(
              kind: sync_model.Document,
              deleted_at: None,
              id:,
              ..,
            )) -> {
              use path <- result.map(state.path_of(view, id))
              #([path, ..documents], assets)
            }
            sync_model.AssetChanged(_) -> Ok(#(documents, assets + 1))
            _ -> Ok(imported)
          }
        }),
      )
      imported_answer(
        Ok(transfer.Imported(list.reverse(documents), assets, [])),
      )
    }
    _ -> ok()
  }
}

fn fold_committed_changes(
  view: state.View,
  after: Option(String),
  accumulator: a,
  consume: fn(a, sync_model.Change) -> Result(a, Problem),
) -> Result(a, Problem) {
  use page <- result.try(state.commit_changes(
    view,
    state.cursor(view).seq,
    after,
    100,
  ))
  use accumulator <- result.try(list.try_fold(
    page.changes.items,
    accumulator,
    consume,
  ))
  case page.changes.next {
    None -> Ok(accumulator)
    Some(_) ->
      fold_committed_changes(view, page.changes.next, accumulator, consume)
  }
}

/// The documents of a workspace the caller is a member of.  Events go to
/// the workspace's listeners; a move takes the document's shares along.
fn workspace_docs(
  ctx: AuthContext,
  ws_id: String,
) -> Result(service.Workspace, Failure) {
  workspace_document_view(ctx, ws_id, model.Member)
  |> result.map(fn(view) { view.0 })
}

fn workspace_document_view(
  ctx: AuthContext,
  ws_id: String,
  role: model.Role,
) -> Result(#(service.Workspace, Option(state.View)), Failure) {
  use resolved <- result.map(
    access.resolve(ctx, ws_id, role) |> result.map_error(from_problem),
  )
  case resolved {
    access.Ordinary(storage) -> #(ordinary_docs(ctx, ws_id, storage), None)
    access.Synced(view) -> #(synced_docs(ctx, ws_id, view), Some(view))
  }
}

fn ordinary_docs(
  ctx: AuthContext,
  ws_id: String,
  storage: port.Storage,
) -> service.Workspace {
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
}

fn synced_docs(
  ctx: AuthContext,
  ws_id: String,
  view: state.View,
) -> service.Workspace {
  let originals = context.workspace_storage(ctx.services.storage, ws_id)
  service.workspace(
    ws_id,
    published.files(view, originals),
    fn(_) { Nil },
    fn(_) { Ok(Nil) },
  )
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
    asset.HashMismatch ->
      Rejected(
        422,
        "hash_mismatch",
        "The bytes do not match the expected SHA-256.",
        json.object([]),
      )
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
  let required = [
    #("token", type_schema(Str)),
    #("path", type_schema(Str)),
    #("url", type_schema(Str)),
    #("markdown_url", type_schema(Str)),
    #("created_by", type_schema(Str)),
    #("created_at", type_schema(Int)),
  ]
  json.object([
    #("type", json.string("object")),
    #(
      "properties",
      json.object([
        #("object_id", type_schema(Str)),
        #("generation", type_schema(Int)),
        #("share_rev", type_schema(Int)),
        ..required
      ]),
    ),
    #(
      "required",
      json.array(required, fn(property) { json.string(property.0) }),
    ),
  ])
}

fn share_json(ctx: AuthContext, s: model.Share) -> Json {
  json.object(share_fields(ctx, s))
}

fn share_fields(ctx: AuthContext, s: model.Share) -> List(#(String, Json)) {
  let url = ctx.services.public_url <> "/s/" <> s.token
  [
    #("token", json.string(s.token)),
    #("path", json.string(s.path)),
    #("url", json.string(url)),
    #("markdown_url", json.string(url <> ".md")),
    #("created_by", json.string(s.created_by)),
    #("created_at", json.int(s.created_at)),
  ]
}

fn synced_share_json(
  ctx: AuthContext,
  view: state.View,
  shared: sync_model.Share,
) -> Result(Json, Problem) {
  use object <- result.try(state.object(view, shared.target.id))
  use path <- result.map(state.path_of(view, shared.target.id))
  let record =
    model.Share(
      shared.token,
      state.workspace(view).id,
      path,
      shared.created_by,
      shared.created_at,
    )
  json.object([
    #("object_id", json.string(shared.target.id)),
    #("generation", json.int(shared.target.generation)),
    #("share_rev", json.int(object.share_rev)),
    ..share_fields(ctx, record)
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

const view_page_limit =
  Param("limit", Query, Int, False, "Page size in a synchronized workspace.")

const view_page_cursor =
  Param(
    "cursor",
    Query,
    Str,
    False,
    "The previous synchronized page's next_cursor.",
  )

fn view_page_args(args: Args) -> Result(#(Int, Option(String)), Failure) {
  use cursor <- result.try(opt_str(args, "cursor"))
  use limit <- result.try(opt_int(args, "limit"))
  use limit <- result.map(
    service.check_limit(limit) |> result.map_error(doc_failure),
  )
  #(option.unwrap(limit, 100), cursor)
}

fn page_array_schema(field: String, items: Json) -> Json {
  json.object([
    #("type", json.string("object")),
    #(
      "properties",
      json.object([
        #(field, array_schema(items)),
        #("next_cursor", nullable_schema(Str)),
      ]),
    ),
    #("required", json.array([field], json.string)),
  ])
}

fn paged_array(
  field: String,
  entries: List(a),
  encode: fn(a) -> Json,
  next: Option(String),
) -> Json {
  json.object([
    #(field, json.array(entries, encode)),
    #("next_cursor", json.nullable(next, json.string)),
  ])
}

fn summarize_page(
  ws: service.Workspace,
  detail: Bool,
  page: service.Page,
) -> #(service.Page, List(service.Summary)) {
  #(
    page,
    list.map(page.docs, case detail {
      True -> service.summarize(ws, _)
      False -> service.unread
    }),
  )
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
        use #(ws, sync) <- arg(workspace_document_view(ctx, ws_id, model.Member))
        let folder = option.unwrap(folder, "")
        let recursive = option.unwrap(recursive, True)
        use #(page, listed) <- arg(case sync {
          Some(view) -> {
            use limit <- result.try(
              service.check_limit(limit) |> result.map_error(doc_failure),
            )
            published.list_page(
              view,
              folder,
              recursive,
              option.unwrap(limit, 100),
              cursor,
            )
            |> result.map_error(from_problem)
            |> result.map(summarize_page(ws, option.unwrap(detail, False), _))
          }
          None -> {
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
            case from_index {
              Some(Error(failure)) -> Error(failure)
              Some(Ok(idx)) ->
                index.list_page(
                  idx,
                  ws_id,
                  folder:,
                  recursive:,
                  limit:,
                  cursor:,
                )
                |> result.map_error(index_failure)
              None ->
                service.list_page(ws, folder:, limit:, cursor:)
                |> result.map_error(doc_failure)
                |> result.map(summarize_page(
                  ws,
                  option.unwrap(detail, False),
                  _,
                ))
            }
          }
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use folder <- arg(opt_str(args, "folder"))
        use title <- arg(str(args, "title"))
        use content <- arg(opt_str(args, "content"))
        use font <- arg(opt_font(args))
        use tags <- arg(opt_str_list(args, "tags"))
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use path <- arg(str(args, "path"))
        use content <- arg(str(args, "content"))
        use base_rev <- arg(opt_str(args, "base_rev"))
        use auto_rename <- arg(opt_bool(args, "auto_rename"))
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use path <- arg(str(args, "path"))
        use edits <- arg(edits_arg(args))
        use base_rev <- arg(opt_str(args, "base_rev"))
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use path <- arg(str(args, "path"))
        use title <- arg(opt_str(args, "title"))
        use font <- arg(opt_font(args))
        use tags <- arg(opt_str_list(args, "tags"))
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use from <- arg(str(args, "from"))
        use to <- arg(str(args, "to"))
        use moved <- docs(service.move(ws, from:, to:, actor: actor(ctx)))
        Ok(
          json.object([
            #("from", json.string(moved.from)),
            #("to", json.string(moved.to)),
          ]),
        )
      },
    ),
    write_op(
      name: "doc.delete",
      method: Delete,
      path: ws_path("/doc"),
      summary: "Move a document to the trash (`.trash/`); doc.trash.restore brings it back.",
      policy: write,
      params: [ws_param, doc_path_param],
      returns: object_schema([#("trashed", trashed_schema())]),
      run: fn(ctx, args, ws) {
        use path <- arg(str(args, "path"))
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
        use #(ws, sync) <- arg(workspace_document_view(ctx, ws_id, model.Member))
        use _ <- arg(case string.trim(q) {
          "" -> Error(InvalidArgument("the query is empty"))
          _ -> Ok(Nil)
        })
        use idx <- arg(case sync {
          None -> ready_index(ctx, ws)
          Some(_) -> the_index(ctx)
        })
        let search = fn() {
          index.search(idx, ws_id, q, folder, option.unwrap(limit, 50))
        }
        use hits <- indexed(case sync {
          None -> search()
          Some(view) -> reconcile.read_sync(idx, view, search)
        })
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
        use #(ws, sync) <- arg(workspace_document_view(ctx, ws_id, model.Admin))
        use idx <- arg(the_index_for(ctx, "The index"))
        let rebuilt = case sync {
          None -> reconcile.run(idx, ws)
          Some(view) -> reconcile.run_sync(idx, view)
        }
        case rebuilt {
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use at <- arg(str(args, "path"))
        use folder <- docs(service.create_folder(ws, at:, actor: actor(ctx)))
        Ok(json.object([#("folder", folder_json(folder))]))
      },
    ),
    write_op(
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
      run: fn(ctx, args, ws) {
        use from <- arg(str(args, "from"))
        use to <- arg(str(args, "to"))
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
    write_op(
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
      run: fn(ctx, args, ws) {
        use at <- arg(str(args, "path"))
        use recursive <- arg(opt_bool(args, "recursive"))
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
      params: [ws_param, view_page_limit, view_page_cursor],
      returns: page_array_schema("trash", trashed_schema()),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use #(ws, synced) <- arg(workspace_document_view(
          ctx,
          ws_id,
          model.Member,
        ))
        case synced {
          None -> {
            use trash <- docs(service.trash_list(ws))
            Ok(json.object([#("trash", json.array(trash, trashed_json))]))
          }
          Some(view) -> {
            use #(limit, cursor) <- arg(view_page_args(args))
            use page <- with(state.trash(view, cursor, limit))
            use included <- with(
              list.try_map(page.items, fn(object) {
                use origin <- result.map(case state.path_of(view, object.id) {
                  Ok("") | Error(problem.Missing(_)) -> Ok(None)
                  Ok(path) -> Ok(Some(path))
                  Error(error) -> Error(error)
                })
                service.Trashed(
                  object.id,
                  origin,
                  object.size,
                  option.unwrap(object.deleted_at, object.updated_at),
                )
              }),
            )
            Ok(paged_array("trash", included, trashed_json, page.next))
          }
        }
      },
    ),
    write_op(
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
      run: fn(ctx, args, ws) {
        use name <- arg(str(args, "name"))
        use doc <- docs(service.trash_restore(ws, name, actor(ctx)))
        doc_answer(doc)
      },
    ),
    write_op(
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
      run: fn(_, args, ws) {
        use name <- arg(opt_str(args, "name"))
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
      params: [ws_param, view_page_limit, view_page_cursor],
      returns: page_array_schema(
        "assets",
        object_schema([
          #("hash", type_schema(Str)),
          #("ext", type_schema(Str)),
          #("path", type_schema(Str)),
          #("size", type_schema(Int)),
          #("updated_at", type_schema(Int)),
        ]),
      ),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use #(ws, synced) <- arg(workspace_document_view(
          ctx,
          ws_id,
          model.Member,
        ))
        case synced {
          None -> {
            use stored <- arg(
              asset.all(ws.storage) |> result.map_error(media_failure),
            )
            Ok(
              json.object([#("assets", json.array(stored, stored_asset_json))]),
            )
          }
          Some(view) -> {
            use #(limit, cursor) <- arg(view_page_args(args))
            use page <- with(state.assets(view, cursor, limit))
            use items <- with(
              list.try_map(page.items, fn(found) {
                let path = asset.path_of(found.sha256, found.ext)
                use stat <- result.map(
                  ws.storage.stat(path)
                  |> result.map_error(problem.storage_problem),
                )
                asset.StoredAsset(
                  found.sha256,
                  found.ext,
                  found.size,
                  stat.mtime_ms,
                )
              }),
            )
            Ok(paged_array("assets", items, stored_asset_json, page.next))
          }
        }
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
        use #(ws, synced) <- arg(workspace_document_view(
          ctx,
          ws_id,
          model.Member,
        ))
        use found <- arg(case synced {
          None -> {
            use ext <- arg(
              asset.ext_of(ws.storage, hash) |> result.map_error(media_failure),
            )
            asset.describe(ws.storage, hash, ext)
            |> result.map_error(media_failure)
          }
          Some(view) -> {
            use found <- result.map(
              state.asset_by_hash(view, hash) |> result.map_error(from_problem),
            )
            asset.Asset(
              hash: found.sha256,
              ext: found.ext,
              mime: found.mime,
              size: found.size,
              width: found.width,
              height: found.height,
            )
          }
        })
        Ok(media_http.asset_json(found))
      },
    ),
    write_op(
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
      run: fn(ctx, args, ws) {
        use ws_id <- arg(str(args, "workspace_id"))
        use hash <- arg(str(args, "hash"))
        use force <- arg(opt_bool(args, "force"))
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
    write_op(
      name: "share.create",
      method: Post,
      path: ws_path("/shares"),
      summary: "Share one document publicly at `/s/<token>` (a page; `.md` for the Markdown). Live: readers see the document as it is. Sharing again answers the same link.",
      policy: sharing,
      params: [ws_param, body_path],
      returns: object_schema([#("share", share_schema())]),
      run: fn(ctx, args, ws) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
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
      params: [ws_param, view_page_limit, view_page_cursor],
      returns: page_array_schema("shares", share_schema()),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use resolved <- with(access.resolve(ctx, ws_id, model.Member))
        case resolved {
          access.Ordinary(_) -> {
            case share.of_workspace(share_store.shares(ctx.store), ws_id) {
              Ok(all) ->
                Ok(
                  json.object([#("shares", json.array(all, share_json(ctx, _)))]),
                )
              Error(e) -> Error(share_failure(e))
            }
          }
          access.Synced(view) -> {
            use #(limit, cursor) <- arg(view_page_args(args))
            use page <- with(engine.shares(view, cursor, limit))
            use entries <- with(
              list.try_map(page.items, synced_share_json(ctx, view, _)),
            )
            Ok(paged_array("shares", entries, fn(entry) { entry }, page.next))
          }
        }
      },
    ),
    write_op(
      name: "share.revoke",
      method: Delete,
      path: ws_path("/shares/{token}"),
      summary: "Stop sharing: the link answers 404 from now on.",
      policy: sharing,
      params: [ws_param, Param("token", Path, Str, True, "The share's token.")],
      returns: ok_schema(),
      run: fn(ctx, args, _) {
        use ws_id <- arg(str(args, "workspace_id"))
        use token <- arg(str(args, "token"))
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
      returns: export_choice_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use path <- arg(str(args, "path"))
        use format <- arg(opt_str(args, "format"))
        use #(ws, synced) <- arg(workspace_document_view(
          ctx,
          ws_id,
          model.Member,
        ))
        case option.unwrap(format, "md"), synced {
          "md", _ -> docs(transfer.export_markdown(ws, path), file_answer)
          "zip", None -> docs(transfer.export_doc_zip(ws, path), file_answer)
          "zip", Some(view) -> {
            use object <- with(state.at_path(view, path))
            case object.kind, object.deleted_at {
              sync_model.Document, None ->
                prepare_export(ctx, ws_id, view, Some(object.id))
              _, _ -> Error(NotFound("No document at that path."))
            }
          }
          _, _ -> Error(InvalidArgument("`format` must be md or zip"))
        }
      },
    ),
    Op(
      name: "export.workspace",
      method: Get,
      path: ws_path("/export/workspace"),
      summary: "Export the entire workspace as one ZIP. In a synchronized workspace this includes server trash and published originals from the fixed commit.",
      policy: read,
      params: [ws_param],
      returns: export_choice_schema(),
      run: fn(ctx, args) {
        use ws_id <- arg(str(args, "workspace_id"))
        use #(ws, synced) <- arg(workspace_document_view(
          ctx,
          ws_id,
          model.Member,
        ))
        case synced {
          None -> docs(transfer.export_workspace_zip(ws), file_answer)
          Some(view) -> prepare_export(ctx, ws_id, view, None)
        }
      },
    ),
    write_op(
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
      run: fn(ctx, args, ws) {
        use folder <- arg(opt_str(args, "folder"))
        use name <- arg(str(args, "name"))
        use content <- arg(str(args, "content"))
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
    write_op(
      name: "import.zip",
      method: Post,
      path: ws_path("/import/zip"),
      summary: "Add every .md of a ZIP archive as documents, keeping its folders; images and videos they link to are stored as assets and the links rewritten.",
      policy: write,
      params: [
        ws_param,
        Param("folder", Body, Str, False, "Default: the workspace root."),
        Param(
          "data_base64",
          Body,
          Str,
          False,
          "Required for ordinary workspaces. For synchronized workspaces use the prepared sync.manifest.",
        ),
      ],
      returns: imported_schema(),
      run: fn(ctx, args, ws) {
        use folder <- arg(opt_str(args, "folder"))
        use data <- arg(str(args, "data_base64"))
        use archive <- arg(
          bit_array.base64_decode(data)
          |> result.replace_error(InvalidArgument("`data_base64` is not base64")),
        )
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

fn stored_asset_json(found: asset.Stored) -> Json {
  json.object([
    #("hash", json.string(found.hash)),
    #("ext", json.string(found.ext)),
    #("path", json.string(asset.path_of(found.hash, found.ext))),
    #("size", json.int(found.size)),
    #("updated_at", json.int(found.mtime_ms)),
  ])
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

fn with(r: Result(a, Problem), next: fn(a) -> Result(b, Failure)) {
  case r {
    Ok(v) -> next(v)
    Error(p) -> Error(from_problem(p))
  }
}

fn arg(r: Result(a, Failure), next: fn(a) -> Result(b, Failure)) {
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
    #("sync_mode", type_schema(Str)),
  ])
}

fn workspace_answer(
  ws: model.Workspace,
  role: model.Role,
  mode: String,
) -> Result(Json, Failure) {
  Ok(json.object([#("workspace", workspace.to_json_mode(ws, role, mode))]))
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
