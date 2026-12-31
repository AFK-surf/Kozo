//// The registration is the only switch between a legacy source and a
//// published workspace. Background workers may disappear at any time.

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/problem.{type Problem}
import kozo/maintenance/legacy.{type Plan}
import kozo/maintenance/migrate
import kozo/store/control.{type Control, Keep, Put}
import kozo/store/model
import kozo/store/workspace_record.{
  type Location, type Origin, type Registration,
}
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/state.{type View}

pub type Progress {
  Pending
  Ready(View)
}

/// Call only after authorizing against the passed registration. The caller
/// must check the final view again before returning it to the principal.
pub fn ensure(
  c: Control,
  ws_id: String,
  registration: Registration,
) -> Result(View, Problem) {
  case registration {
    workspace_record.Synced(location) ->
      state.open_registered(control.storage(c), ws_id, location)
    workspace_record.Retired -> Error(problem.Missing("no such workspace"))
    _ -> {
      use _ <- result.try(
        schedule(c, ws_id, fn() { drive(c, ws_id) |> result.replace(Nil) }),
      )
      Error(problem.WorkspaceUpgrading)
    }
  }
}

@external(erlang, "kozo_upgrade_ffi", "schedule")
fn schedule(
  c: Control,
  id: String,
  work: fn() -> Result(Nil, Problem),
) -> Result(Nil, Problem)

fn drive(c: Control, workspace: String) -> Result(View, Problem) {
  use step <- result.try(advance_with(c, workspace, True))
  case step {
    Ready(view) -> Ok(view)
    Pending -> drive(c, workspace)
  }
}

/// Advance one resumable unit. Production entry points authorize through
/// ensure; tests can reopen a storage between steps.
pub fn advance(c: Control, ws_id: String) -> Result(Progress, Problem) {
  advance_with(c, ws_id, False)
}

fn advance_with(
  c: Control,
  ws_id: String,
  all_batches: Bool,
) -> Result(Progress, Problem) {
  use registration <- result.try(workspace_record.read(c, ws_id))
  case registration {
    Some(workspace_record.Ordinary(source)) -> {
      use _ <- result.map(workspace_record.fence(c, source))
      Pending
    }
    Some(workspace_record.Migrating(origin)) ->
      migrate_origin(c, origin, all_batches)
    Some(workspace_record.Verified(origin, location)) ->
      activate(c, origin, location)
    Some(workspace_record.Synced(location)) ->
      state.open_registered(control.storage(c), ws_id, location)
      |> result.map(Ready)
    None | Some(workspace_record.Retired) ->
      Error(problem.Missing("no such workspace"))
  }
}

fn manifest_at(origin: Origin) -> String {
  model.workspace_files(origin.workspace.id)
  <> "/.kozo/sync/"
  <> origin.namespace
  <> "/migration/source.json"
}

fn migrate_origin(
  c: Control,
  origin: Origin,
  all_batches: Bool,
) -> Result(Progress, Problem) {
  let root = control.storage(c)
  let at = manifest_at(origin)
  use plan <- result.try(
    control.read(c, at, legacy.decoder())
    |> result.map_error(problem.storage_problem),
  )
  case plan {
    None -> {
      use plan <- result.try(
        legacy.read_known(root, origin.workspace)
        |> result.map_error(problem.Unavailable),
      )
      use _ <- result.map(
        control.update(
          c,
          at,
          legacy.decoder(),
          legacy.encode,
          problem.storage_problem,
          fn(found) {
            case found {
              None -> Ok(#(Put(plan), Nil))
              Some(_) -> Ok(#(Keep, Nil))
            }
          },
        ),
      )
      Pending
    }
    Some(plan) if plan.workspace == origin.workspace ->
      case migrate.run(root, origin, plan, all_batches) {
        Ok(migrate.More)
        | Error(problem.Conflict("migration_checkpoint_advanced")) ->
          Ok(Pending)
        Ok(migrate.Verified(view)) -> {
          use _ <- result.try(save_report(view, plan))
          case activate(c, origin, view.location) {
            Ok(answer) -> Ok(answer)
            Error(reason) -> recheck_candidate(c, origin, reason)
          }
        }
        Error(problem.Conflict("migration_source_changed")) -> {
          use _ <- result.map(workspace_record.replace_candidate(c, origin))
          Pending
        }
        Error(reason) -> recheck_candidate(c, origin, reason)
      }
    Some(_) ->
      Error(problem.Unavailable(
        "migration manifest does not match the registered workspace",
      ))
  }
}

fn recheck_candidate(
  c: Control,
  origin: Origin,
  cause: Problem,
) -> Result(Progress, Problem) {
  case workspace_record.read(c, origin.workspace.id) {
    Ok(Some(workspace_record.Migrating(current))) if current != origin ->
      Ok(Pending)
    Ok(Some(workspace_record.Synced(location))) ->
      state.open_registered(control.storage(c), origin.workspace.id, location)
      |> result.map(Ready)
    Ok(Some(workspace_record.Verified(_, _))) ->
      case cause {
        problem.Conflict("migration candidate is no longer selected")
        | problem.Conflict("workspace migration candidate changed") ->
          Ok(Pending)
        _ -> Error(cause)
      }
    Ok(None) | Ok(Some(workspace_record.Retired)) ->
      Error(problem.Missing("no such workspace"))
    _ -> Error(cause)
  }
}

fn activate(
  c: Control,
  origin: Origin,
  location: Location,
) -> Result(Progress, Problem) {
  use location <- result.try(workspace_record.verify_candidate(
    c,
    origin,
    location,
  ))
  let root = control.storage(c)
  case engine.activate_migration(root, origin, location) {
    Ok(view) -> Ok(Ready(view))
    Error(reason) -> {
      // An acknowledgement lost at activation is resolved by the same
      // registration and complete location that the ordinary reader uses.
      case workspace_record.read(c, origin.workspace.id) {
        Ok(Some(workspace_record.Synced(current))) if current == location ->
          state.open_registered(root, origin.workspace.id, location)
          |> result.map(Ready)
        _ -> Error(reason)
      }
    }
  }
}

type Issue {
  Issue(path: String, reason: String)
}

type Report {
  Report(source_digest: String, issues: List(Issue))
}

const report_path = "migration/issues.json"

fn issue_json(issue: Issue) -> json.Json {
  json.object([
    #("path", json.string(issue.path)),
    #("reason", json.string(issue.reason)),
  ])
}

fn report_json(report: Report) -> json.Json {
  json.object([
    #("source_digest", json.string(report.source_digest)),
    #("issues", json.array(report.issues, issue_json)),
  ])
}

fn report_decoder() -> decode.Decoder(Report) {
  use digest <- decode.field("source_digest", decode.string)
  let issue = {
    use path <- decode.field("path", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(Issue(path, reason))
  }
  use issues <- decode.field("issues", decode.list(issue))
  decode.success(Report(digest, issues))
}

fn save_report(view: View, plan: Plan) -> Result(Nil, Problem) {
  let issues =
    list.flatten([
      list.map(plan.issues, fn(issue) { Issue(issue.file.path, issue.reason) }),
      list.map(plan.missing_media, fn(reference) {
        Issue(
          reference.document_path,
          "legacy_asset_missing: " <> reference.asset_path,
        )
      }),
      list.filter_map(plan.shares, fn(link) {
        case link.target_rev {
          Error(reason) -> Ok(Issue(link.share.path, "share_" <> reason))
          Ok(_) -> Error(Nil)
        }
      }),
    ])
  case issues {
    [] -> Ok(Nil)
    _ -> {
      let c = control.new(head.content(view.space, view.location))
      let report = Report(plan.digest, issues)
      control.update(
        c,
        report_path,
        report_decoder(),
        report_json,
        problem.storage_problem,
        fn(found) {
          case found {
            None -> Ok(#(Put(report), Nil))
            Some(same) if same == report -> Ok(#(Keep, Nil))
            Some(_) ->
              Error(problem.Unavailable(
                "migration issue report differs from candidate",
              ))
          }
        },
      )
    }
  }
}

/// Only the authorized owner's explicit workspace details call reads the
/// optional exception record. No record is written for a clean migration.
pub fn report(view: View) -> Result(Option(json.Json), Problem) {
  case view.location.migration {
    None -> Ok(None)
    Some(digest) -> {
      let storage = head.content(view.space, view.location)
      use report <- result.try(
        control.read(control.new(storage), report_path, report_decoder())
        |> result.map_error(problem.storage_problem),
      )
      case report {
        None -> Ok(None)
        Some(report) if report.source_digest == digest ->
          Ok(Some(json.array(report.issues, issue_json)))
        Some(_) ->
          Error(problem.Unavailable(
            "published migration report has a different source",
          ))
      }
    }
  }
}
