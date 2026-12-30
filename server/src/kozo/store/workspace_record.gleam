//// One registration for each workspace. Activation atomically replaces the
//// ordinary ACL with the location of a complete synchronized root.

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem, Conflict, Missing}
import kozo/storage/port
import kozo/store/control.{type Change, type Control, Keep, Put, Remove}
import kozo/store/model.{type Workspace}

pub type Format {
  Head
  Append
}

pub type Location {
  Location(namespace: String, format: Format, migration: Option(String))
}

pub type Registration {
  Ordinary(Workspace)
  Synced(Location)
  Retired
}

fn path(id: String) -> Result(String, Problem) {
  case model.valid_workspace_id(id) {
    True -> Ok(model.workspace_path(id))
    False -> Error(Missing("no such workspace"))
  }
}

pub fn read(c: Control, id: String) -> Result(Option(Registration), Problem) {
  use path <- result.try(path(id))
  control.read(c, path, decoder(id))
  |> result.map_error(problem.storage_problem)
}

pub fn create_files(c: Control, workspace: Workspace) -> Result(Nil, Problem) {
  update(c, workspace.id, fn(found) {
    case found {
      None -> Ok(#(Put(Ordinary(workspace)), Nil))
      Some(_) -> Error(Conflict("workspace already registered"))
    }
  })
}

pub fn update_files(
  c: Control,
  id: String,
  decide: fn(Workspace) -> Result(#(Change(Workspace), a), Problem),
) -> Result(a, Problem) {
  update(c, id, fn(found) {
    case found {
      Some(Ordinary(workspace)) -> {
        use #(change, answer) <- result.try(decide(workspace))
        case change {
          Keep -> Ok(#(Keep, answer))
          Put(updated) if updated.id == id ->
            Ok(#(Put(Ordinary(updated)), answer))
          Put(_) -> Error(problem.Invalid("workspace identity must not change"))
          Remove -> Ok(#(Put(Retired), answer))
        }
      }
      Some(Synced(_)) ->
        Error(problem.PreconditionRequired(
          "workspace has been activated for sync",
        ))
      None | Some(Retired) -> Error(Missing("no such workspace"))
    }
  })
}

/// The replacement can only be published after the caller has verified the
/// staged initial root. An existing synchronized registration is immutable.
pub fn activate(
  c: Control,
  id: String,
  from: Option(Workspace),
  next: Location,
) -> Result(Location, Problem) {
  let storage = control.storage(c)
  use _ <- result.try(
    case storage.publication, next.format, valid_namespace(next.namespace) {
      port.ConditionalHead, Head, True | port.AppendOnly, Append, True ->
        Ok(Nil)
      _, _, _ ->
        Error(problem.Unavailable("incompatible workspace publication"))
    },
  )
  update(c, id, fn(found) {
    case found, from {
      None, None -> Ok(#(Put(Synced(next)), next))
      Some(Ordinary(current)), Some(approved) if current == approved ->
        Ok(#(Put(Synced(next)), next))
      Some(Synced(current)), _ if current.migration == next.migration ->
        Ok(#(Keep, current))
      Some(Retired), _ -> Error(Missing("no such workspace"))
      _, _ ->
        Error(Conflict("workspace registration changed before activation"))
    }
  })
}

fn update(
  c: Control,
  id: String,
  decide: fn(Option(Registration)) ->
    Result(#(Change(Registration), a), Problem),
) -> Result(a, Problem) {
  use path <- result.try(path(id))
  control.update(
    c,
    path,
    decoder(id),
    encode(id, _),
    problem.storage_problem,
    decide,
  )
}

fn encode(id: String, record: Registration) -> json.Json {
  case record {
    Ordinary(ws) -> model.workspace_to_json(ws)
    Retired ->
      json.object([
        #("v", json.int(1)),
        #("id", json.string(id)),
        #("registration", json.string("retired")),
      ])
    Synced(location) ->
      json.object([
        #("v", json.int(1)),
        #("id", json.string(id)),
        #("registration", json.string("sync_v1")),
        #("namespace", json.string(location.namespace)),
        #("format", json.string(format_name(location.format))),
        #("migration", json.nullable(location.migration, json.string)),
      ])
  }
}

fn decoder(expected_id: String) -> decode.Decoder(Registration) {
  use id <- decode.field("id", decode.string)
  case id == expected_id {
    False -> decode.failure(Retired, "workspace registration for this ID")
    True -> {
      use kind <- decode.optional_field("registration", "files", decode.string)
      case kind {
        "files" -> decode.map(model.workspace_decoder(), Ordinary)
        "retired" -> {
          use _ <- decode.field("v", version_decoder())
          decode.success(Retired)
        }
        "sync_v1" -> {
          use _ <- decode.field("v", version_decoder())
          use namespace <- decode.field("namespace", decode.string)
          use format <- decode.field("format", format_decoder())
          use migration <- decode.field(
            "migration",
            decode.optional(decode.string),
          )
          case valid_namespace(namespace) {
            True ->
              decode.success(Synced(Location(namespace, format, migration)))
            False -> decode.failure(Retired, "workspace location namespace")
          }
        }
        _ -> decode.failure(Retired, "workspace registration kind")
      }
    }
  }
}

fn version_decoder() -> decode.Decoder(Int) {
  use version <- decode.then(decode.int)
  case version {
    1 -> decode.success(version)
    _ -> decode.failure(1, "workspace registration version")
  }
}

fn valid_namespace(namespace: String) -> Bool {
  string.length(namespace) == 32
  && list.all(string.to_graphemes(namespace), string.contains(
    "0123456789abcdef",
    _,
  ))
}

fn format_decoder() -> decode.Decoder(Format) {
  use name <- decode.then(decode.string)
  case name {
    "head" -> decode.success(Head)
    "append" -> decode.success(Append)
    _ -> decode.failure(Head, "workspace publication format")
  }
}

fn format_name(format: Format) -> String {
  case format {
    Head -> "head"
    Append -> "append"
  }
}
