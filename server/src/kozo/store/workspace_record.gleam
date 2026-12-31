//// The instance registration selects the published root. Existing file
//// workspaces must cross the write fence before preparing that root.

import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem, Conflict, Missing}
import kozo/storage/port
import kozo/store/control.{type Change, type Control, Keep, Put}
import kozo/store/id
import kozo/store/model.{type Workspace}

pub type Format {
  Head
  Append
}

pub type Location {
  Location(namespace: String, format: Format, migration: Option(String))
}

pub type Origin {
  Origin(
    workspace: Workspace,
    namespace: String,
    format: Format,
    epoch: String,
    genesis_id: String,
    started_at: Int,
  )
}

pub type Registration {
  Ordinary(Workspace)
  Migrating(Origin)
  Verified(Origin, Location)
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
  use found <- result.try(read_at(c, path, id))
  case found {
    None | Some(Ordinary(_)) | Some(Migrating(_)) -> {
      use known <- result.try(pinned(c, id))
      case known {
        None -> Ok(found)
        // The fence and its source record can appear after the first read.
        Some(location) -> {
          use current <- result.try(read_at(c, path, id))
          case current {
            Some(Verified(_, same)) | Some(Synced(same)) if same == location ->
              Ok(current)
            _ -> Error(registration_regressed())
          }
        }
      }
    }
    _ -> Ok(found)
  }
}

fn read_at(c: Control, path: String, id: String) {
  control.read(c, path, decoder(id))
  |> result.map_error(problem.storage_problem)
}

fn registration_regressed() -> Problem {
  problem.Unavailable("workspace registration regressed after migration began")
}

pub fn pinned_path(id: String) -> String {
  model.workspace_files(id) <> "/.kozo/migration-origin.json"
}

/// The one verified candidate that activation may publish.
pub fn pinned(c: Control, id: String) -> Result(Option(Location), Problem) {
  use _ <- result.try(path(id))
  control.read(c, pinned_path(id), pinned_decoder())
  |> result.map_error(problem.storage_problem)
}

/// The nested ACL fences old readers and writers. Source preparation may
/// restart until a fully verified candidate is locked for activation.
pub fn fence(c: Control, source: Workspace) -> Result(Registration, Problem) {
  use format <- result.try(publication_format(control.storage(c).publication))
  use known <- result.try(pinned(c, source.id))
  update(c, source.id, fn(found) {
    case found {
      Some(Ordinary(_)) | Some(Migrating(_)) if known != None ->
        Error(registration_regressed())
      Some(Ordinary(current)) if current == source ->
        new_candidate(source, format)
      Some(Migrating(current)) if current.workspace == source ->
        Ok(#(Keep, Migrating(current)))
      Some(Verified(current, location)) if current.workspace == source ->
        Ok(#(Keep, Verified(current, location)))
      Some(Synced(location)) -> Ok(#(Keep, Synced(location)))
      None | Some(Retired) -> Error(Missing("no such workspace"))
      _ -> Error(Conflict("workspace changed before migration"))
    }
  })
}

/// Discard a candidate whose source changed. A stale attempt may see the
/// winner, but cannot replace it or disturb a verified publication.
pub fn replace_candidate(
  c: Control,
  previous: Origin,
) -> Result(Registration, Problem) {
  use format <- result.try(publication_format(control.storage(c).publication))
  use known <- result.try(pinned(c, previous.workspace.id))
  update(c, previous.workspace.id, fn(found) {
    case found {
      Some(Migrating(_)) if known != None -> Error(registration_regressed())
      Some(Migrating(current)) if current == previous ->
        new_candidate(current.workspace, format)
      Some(Migrating(_) as current)
      | Some(Verified(_, _) as current)
      | Some(Synced(_) as current) -> Ok(#(Keep, current))
      _ -> Error(registration_regressed())
    }
  })
}

fn new_candidate(source: Workspace, format: Format) {
  let next =
    Migrating(Origin(
      workspace: source,
      namespace: id.random_hex(16),
      format:,
      epoch: id.new("epoch"),
      genesis_id: id.new("commit"),
      started_at: id.now_ms(),
    ))
  Ok(#(Put(next), next))
}

/// Call only after the verified root is durable. Lock its exact candidate
/// before pinning the location, so a replacement and a pin cannot both win.
pub fn verify_candidate(
  c: Control,
  selected: Origin,
  location: Location,
) -> Result(Location, Problem) {
  let id = selected.workspace.id
  use format <- result.try(publication_format(control.storage(c).publication))
  use _ <- result.try(
    case
      location.namespace == selected.namespace
      && location.format == selected.format
      && location.format == format
      && valid_namespace(location.namespace)
      && location.migration != None
    {
      True -> Ok(Nil)
      False ->
        Error(Conflict("location does not match the migration candidate"))
    },
  )
  use known <- result.try(pinned(c, id))
  use _ <- result.try(case known {
    Some(current) if current != location -> Error(registration_regressed())
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    update(c, id, fn(found) {
      case found {
        Some(Migrating(current)) if current == selected ->
          Ok(#(Put(Verified(selected, location)), Nil))
        Some(Verified(current, locked))
          if current == selected && locked == location
        -> Ok(#(Keep, Nil))
        Some(Synced(current)) if current == location -> Ok(#(Keep, Nil))
        _ -> Error(Conflict("workspace migration candidate changed"))
      }
    }),
  )
  control.update(
    c,
    pinned_path(id),
    pinned_decoder(),
    pinned_json,
    problem.storage_problem,
    fn(current) {
      case current {
        None -> Ok(#(Put(location), location))
        Some(same) if same == location -> Ok(#(Keep, same))
        Some(_) -> Error(registration_regressed())
      }
    },
  )
}

/// Publish a verified root. Migration requires the locked candidate and its
/// permanent pin. New creation requires an unoccupied registration.
pub fn activate(
  c: Control,
  id: String,
  from: Option(Workspace),
  next: Location,
) -> Result(Location, Problem) {
  use format <- result.try(publication_format(control.storage(c).publication))
  use _ <- result.try(
    case next.format == format && valid_namespace(next.namespace) {
      True -> Ok(Nil)
      False -> Error(problem.Unavailable("incompatible workspace publication"))
    },
  )
  use known <- result.try(pinned(c, id))
  update(c, id, fn(found) {
    case found, from, known {
      None, None, None if next.migration == None ->
        Ok(#(Put(Synced(next)), next))
      Some(Verified(selected, locked)), Some(approved), Some(pinned)
        if selected.workspace == approved && locked == next && pinned == next
      -> Ok(#(Put(Synced(next)), next))
      Some(Synced(current)), None, None
        if current.migration == None && next.migration == None
      -> Ok(#(Keep, current))
      Some(Synced(current)), Some(_), Some(pinned)
        if current == next && pinned == next
      -> Ok(#(Keep, current))
      Some(Retired), _, _ -> Error(Missing("no such workspace"))
      _, _, _ ->
        Error(Conflict("workspace registration changed before activation"))
    }
  })
}

fn publication_format(
  publication: port.Publication,
) -> Result(Format, Problem) {
  case publication {
    port.ConditionalHead -> Ok(Head)
    port.AppendOnly -> Ok(Append)
    port.PublicationUnsupported ->
      Error(problem.Unavailable(
        "storage does not support workspace publication",
      ))
  }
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
  let fields = [#("v", json.int(1)), #("id", json.string(id))]
  case record {
    Ordinary(ws) -> model.workspace_to_json(ws)
    Retired ->
      json.object([#("registration", json.string("retired")), ..fields])
    Migrating(origin) ->
      json.object([
        #("registration", json.string("migrating_v1")),
        #("source", origin_json(origin)),
        ..fields
      ])
    Verified(origin, location) ->
      json.object([
        #("registration", json.string("verified_v1")),
        #("source", origin_json(origin)),
        #("location", pinned_json(location)),
        ..fields
      ])
    Synced(location) ->
      json.object([
        #("registration", json.string("sync_v1")),
        ..list.append(fields, location_fields(location))
      ])
  }
}

fn origin_json(origin: Origin) -> json.Json {
  json.object([
    #("v", json.int(1)),
    #("workspace", model.workspace_to_json(origin.workspace)),
    #("namespace", json.string(origin.namespace)),
    #("format", json.string(format_name(origin.format))),
    #("epoch", json.string(origin.epoch)),
    #("genesis_id", json.string(origin.genesis_id)),
    #("started_at", json.int(origin.started_at)),
  ])
}

fn origin_decoder(expected_id: String) -> decode.Decoder(Origin) {
  use _ <- decode.field("v", version_decoder())
  use workspace <- decode.field("workspace", model.workspace_decoder())
  use namespace <- decode.field("namespace", namespace_decoder())
  use format <- decode.field("format", format_decoder())
  use epoch <- decode.field("epoch", decode.string)
  use genesis_id <- decode.field("genesis_id", decode.string)
  use started_at <- decode.field("started_at", decode.int)
  let origin =
    Origin(workspace, namespace, format, epoch, genesis_id, started_at)
  case
    workspace.id == expected_id
    && valid_origin_id(epoch, "epoch_")
    && valid_origin_id(genesis_id, "commit_")
    && started_at >= 0
  {
    True -> decode.success(origin)
    False -> decode.failure(origin, "workspace migration origin")
  }
}

fn valid_origin_id(value: String, prefix: String) -> Bool {
  let rest = string.drop_start(value, string.length(prefix))
  string.starts_with(value, prefix)
  && string.length(rest) == 26
  && list.all(string.to_graphemes(rest), string.contains(
    "0123456789ABCDEFGHJKMNPQRSTVWXYZ",
    _,
  ))
}

fn decoder(expected_id: String) -> decode.Decoder(Registration) {
  use id <- decode.field("id", decode.string)
  use _ <- decode.field("v", version_decoder())
  case id == expected_id {
    False -> decode.failure(Retired, "workspace registration for this ID")
    True -> {
      use kind <- decode.optional_field("registration", "files", decode.string)
      case kind {
        "files" -> decode.map(model.workspace_decoder(), Ordinary)
        "retired" -> decode.success(Retired)
        "migrating_v1" ->
          decode.field("source", origin_decoder(expected_id), fn(origin) {
            decode.success(Migrating(origin))
          })
        "verified_v1" -> {
          use origin <- decode.field("source", origin_decoder(expected_id))
          use location <- decode.field("location", pinned_decoder())
          case
            origin.namespace == location.namespace
            && origin.format == location.format
          {
            True -> decode.success(Verified(origin, location))
            False ->
              decode.failure(Retired, "locked migration candidate location")
          }
        }
        "sync_v1" -> decode.map(location_decoder(), Synced)
        _ -> decode.failure(Retired, "workspace registration kind")
      }
    }
  }
}

fn location_fields(location: Location) -> List(#(String, json.Json)) {
  [
    #("namespace", json.string(location.namespace)),
    #("format", json.string(format_name(location.format))),
    #("migration", json.nullable(location.migration, json.string)),
  ]
}

fn location_decoder() -> decode.Decoder(Location) {
  use namespace <- decode.field("namespace", namespace_decoder())
  use format <- decode.field("format", format_decoder())
  use migration <- decode.field("migration", decode.optional(decode.string))
  decode.success(Location(namespace, format, migration))
}

fn pinned_json(location: Location) -> json.Json {
  json.object([#("v", json.int(1)), ..location_fields(location)])
}

fn pinned_decoder() -> decode.Decoder(Location) {
  use _ <- decode.field("v", version_decoder())
  use location <- decode.then(location_decoder())
  case location.migration {
    Some(_) -> decode.success(location)
    None -> decode.failure(location, "verified migration digest")
  }
}

fn version_decoder() -> decode.Decoder(Int) {
  use version <- decode.then(decode.int)
  case version {
    1 -> decode.success(version)
    _ -> decode.failure(1, "workspace registration version")
  }
}

fn namespace_decoder() -> decode.Decoder(String) {
  use namespace <- decode.then(decode.string)
  case valid_namespace(namespace) {
    True -> decode.success(namespace)
    False -> decode.failure(namespace, "workspace location namespace")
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
