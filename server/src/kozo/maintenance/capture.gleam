//// Capture the instance records and select one published view per workspace.

import gleam/dict.{type Dict}
import gleam/dynamic/decode.{type Decoder}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import kozo/auth/password
import kozo/auth/signing
import kozo/auth/tokens
import kozo/auth/users
import kozo/doc/path
import kozo/maintenance/legacy
import kozo/maintenance/restore
import kozo/maintenance/tree
import kozo/maintenance/upgrade
import kozo/storage/port.{type Storage, type Versioned}
import kozo/store/control.{type Control}
import kozo/store/model
import kozo/store/workspace_record
import kozo/sync/data
import kozo/sync/head
import kozo/sync/state.{type View}

pub type Pinned {
  Pinned(views: List(View), legacy_workspaces: List(String))
}

const registrations = ".kozo/workspaces"

const account_dirs = [
  #(".kozo/users", 0),
  #(".kozo/identities", 1),
  #(".kozo/tokens", 0),
  #(".kozo/operations", 2),
  #(registrations, 0),
  #(".kozo/shares", 0),
  #(".kozo/workspace_shares", 0),
]

const session_dirs = [
  #(".kozo/sessions", 0),
  #(".kozo/session_families", 0),
]

type Records =
  List(#(String, Versioned))

/// The caller holds the shared maintenance lock and provides private staging.
pub fn pin(root: Storage, target: Storage) -> Result(Pinned, String) {
  let live = control.new(root)
  use #(accounts, workspaces) <- result.try(
    stable(
      root,
      keys(root, account_dirs),
      "account and workspace records",
      2,
      fn(records) {
        records
        |> list.filter_map(fn(record) {
          case record.0 {
            ".kozo/workspaces/" <> name -> Ok(string.drop_end(name, 5))
            _ -> Error(Nil)
          }
        })
        |> list.try_map(fn(key) {
          use workspace <- result.map(capture_workspace(root, live, key))
          #(key, workspace)
        })
      },
    ),
  )
  use _ <- result.try(copy_records(target, accounts))

  let session_keys = fn() {
    use paths <- result.map(keys(root, session_dirs)())
    [signing.key_path, ..paths]
  }
  use #(sessions, _) <- result.try(
    stable(root, session_keys, "session records", 2, fn(_) { Ok(Nil) }),
  )
  use _ <- result.try(copy_records(target, sessions))
  use _ <- result.try(copy_password(root, target))

  let c = control.new(target)
  use signing_key <- result.try(read(c, signing.key_path, signing.key_decoder()))
  use _ <- result.try(require(
    signing_key != None,
    "instance signing key is missing",
  ))
  let workspace_index = dict.from_list(workspaces)
  use _ <- result.try(
    list.try_each(accounts, fn(record) {
      validate_account(c, record.0, workspace_index)
    }),
  )
  use _ <- result.try(validate_sessions(c, sessions))
  use _ <- result.try(
    list.try_each(workspaces, fn(entry) {
      case entry.1 {
        Legacy(workspace) -> check_members(c, workspace)
        Published(view) -> {
          use _ <- result.try(check_members(c, state.workspace(view)))
          restore.verify_shares(target, view)
        }
        Gone -> Ok(Nil)
      }
    }),
  )

  // The workspace views and control records are fixed before any bulk copy.
  let versions = dict.from_list(accounts)
  use _ <- result.try(
    list.try_each(workspaces, fn(entry) {
      case entry.1 {
        Legacy(workspace) -> {
          let ws = workspace.id
          use _ <- result.try(copy_originals(root, target, ws))
          let at = model.workspace_path(ws)
          let assert Ok(before) = dict.get(versions, at)
          use unchanged <- result.try(same_version(root, at, before))
          require(
            unchanged,
            "workspace " <> ws <> " started upgrading; retry the snapshot",
          )
        }
        Published(view) -> preserve_migration(root, target, view)
        Gone -> Ok(Nil)
      }
    }),
  )
  Ok(Pinned(
    views: list.filter_map(workspaces, fn(entry) {
      case entry.1 {
        Published(view) -> Ok(view)
        _ -> Error(Nil)
      }
    }),
    legacy_workspaces: list.filter_map(workspaces, fn(entry) {
      case entry.1 {
        Legacy(workspace) -> Ok(workspace.id)
        _ -> Error(Nil)
      }
    }),
  ))
}

fn keys(
  root: Storage,
  dirs: List(#(String, Int)),
) -> fn() -> Result(List(String), String) {
  fn() {
    use paths <- result.map(
      list.try_map(dirs, fn(dir) { record_paths(root, dir.0, dir.1) }),
    )
    list.flatten(paths) |> list.sort(string.compare)
  }
}

fn record_paths(
  root: Storage,
  dir: String,
  depth: Int,
) -> Result(List(String), String) {
  case depth {
    0 -> {
      use names <- result.map(
        control.names(control.new(root), dir)
        |> result.map_error(tree.error(dir, _)),
      )
      list.map(names, fn(name) { dir <> "/" <> name <> ".json" })
    }
    _ -> {
      use entries <- result.try(case root.list(dir) {
        Error(port.NotFound) -> Ok([])
        found -> result.map_error(found, tree.error(dir, _))
      })
      use children <- result.map(
        entries
        |> list.filter(fn(entry) { entry.is_dir })
        |> list.try_map(fn(entry) { record_paths(root, entry.path, depth - 1) }),
      )
      list.flatten(children)
    }
  }
}

fn stable(
  root: Storage,
  keys: fn() -> Result(List(String), String),
  group: String,
  attempts: Int,
  sample: fn(Records) -> Result(a, String),
) -> Result(#(Records, a), String) {
  use before <- result.try(keys())
  use records <- result.try(
    list.try_map(before, fn(at) {
      root.read_head(at)
      |> result.map(fn(record) { #(at, record) })
      |> result.map_error(tree.error(at, _))
    }),
  )
  let sampled = sample(records)
  use after <- result.try(keys())
  use same <- result.try(case before == after {
    False -> Ok(False)
    True ->
      list.try_fold(records, True, fn(same, record) {
        case same {
          True -> same_version(root, record.0, record.1)
          False -> Ok(False)
        }
      })
  })
  case same {
    True -> result.map(sampled, fn(value) { #(records, value) })
    False if attempts > 1 -> stable(root, keys, group, attempts - 1, sample)
    False -> Error(group <> " changed during snapshot; retry")
  }
}

fn same_version(
  root: Storage,
  at: String,
  before: Versioned,
) -> Result(Bool, String) {
  case root.read_head(at) {
    Ok(after) -> Ok(after.version == before.version)
    Error(port.NotFound) -> Ok(False)
    Error(reason) -> Error(tree.error(at, reason))
  }
}

fn copy_records(target: Storage, records: Records) -> Result(Nil, String) {
  list.try_each(records, fn(record) { write(target, record.0, record.1.bytes) })
}

fn write(target: Storage, at: String, bytes: BitArray) -> Result(Nil, String) {
  use _ <- result.try(
    target.mkdir_p(path.split(at).0) |> result.map_error(tree.error(at, _)),
  )
  target.write_atomic(at, bytes) |> result.map_error(tree.error(at, _))
}

fn copy_password(root: Storage, target: Storage) -> Result(Nil, String) {
  let read = fn() {
    case root.read_all(password.path) {
      Error(port.NotFound) -> Ok(None)
      Ok(bytes) -> Ok(Some(bytes))
      Error(reason) -> Error(tree.error(password.path, reason))
    }
  }
  use before <- result.try(read())
  use after <- result.try(read())
  use _ <- result.try(require(
    before == after,
    "instance password changed during snapshot; retry",
  ))
  case before {
    Some(bytes) -> write(target, password.path, bytes)
    None -> Ok(Nil)
  }
}

fn read(
  c: Control,
  at: String,
  decoder: Decoder(a),
) -> Result(Option(a), String) {
  control.read(c, at, decoder) |> result.map_error(tree.error(at, _))
}

fn check_record(
  c: Control,
  at: String,
  decoder: Decoder(a),
  check: fn(a) -> Result(Nil, String),
) -> Result(Nil, String) {
  use found <- result.try(read(c, at, decoder))
  case found {
    None -> Ok(Nil)
    Some(value) -> check(value)
  }
}

fn require(ok: Bool, message: String) -> Result(Nil, String) {
  case ok {
    True -> Ok(Nil)
    False -> Error(message)
  }
}

fn user(c: Control, key: String) -> Result(model.User, String) {
  use user <- result.try(users.get(c, key) |> result.map_error(string.inspect))
  use _ <- result.try(require(
    user.id == key,
    "user record does not match " <> key,
  ))
  Ok(user)
}

fn identity(
  c: Control,
  account: model.User,
  id: model.Identity,
) -> Result(Nil, String) {
  use at <- result.try(
    model.identity_path(id.provider, id.subject)
    |> result.replace_error("invalid identity on user " <> account.id),
  )
  use link <- result.try(read(c, at, model.identity_link_decoder()))
  case link {
    Some(link)
      if link.user_id == account.id
      && link.provider == id.provider
      && link.subject == id.subject
    -> Ok(Nil)
    _ -> Error("missing or mismatched identity for user " <> account.id)
  }
}

fn validate_account(
  c: Control,
  at: String,
  workspaces: Dict(String, Workspace),
) -> Result(Nil, String) {
  case string.split(at, "/") {
    [".kozo", "users", name] ->
      check_record(c, at, model.user_decoder(), fn(account) {
        use _ <- result.try(require(
          model.user_path(account.id) == Ok(at),
          "user record does not match " <> name,
        ))
        list.try_each(account.identities, identity(c, account, _))
      })
    [".kozo", "identities", _, _] ->
      check_record(c, at, model.identity_link_decoder(), fn(link) {
        use _ <- result.try(require(
          model.identity_path(link.provider, link.subject) == Ok(at),
          "identity record does not match its key",
        ))
        use owner <- result.try(
          users.read(c, link.user_id) |> result.map_error(string.inspect),
        )
        case owner {
          None if link.pending -> Ok(Nil)
          Some(owner) if owner.id == link.user_id ->
            require(
              list.any(owner.identities, fn(identity) {
                identity.provider == link.provider
                && identity.subject == link.subject
              }),
              "identity is missing from its user",
            )
          _ -> Error("identity has no user")
        }
      })
    [".kozo", "tokens", _] ->
      check_record(c, at, model.token_decoder(), fn(token) {
        use owner <- result.try(user(c, token.user_id))
        require(
          valid_token(token)
            && model.token_path(token.hash) == at
            && list.contains(owner.token_hashes, token.hash),
          "token and user index differ",
        )
      })
    [".kozo", "operations", owner, "token_create", _] ->
      check_record(c, at, tokens.reservation_decoder(), fn(reservation) {
        let token = reservation.token
        use _ <- result.try(user(c, owner))
        use _ <- result.try(require(
          valid_token(token)
            && token.user_id == owner
            && data.is_hash(reservation.digest),
          "token issuance receipt does not match its user",
        ))
        use published <- result.try(read(
          c,
          model.token_path(token.hash),
          model.token_decoder(),
        ))
        case published {
          // A crash before publishing the live token leaves a resumable reservation.
          None -> Ok(Nil)
          Some(published) ->
            require(
              published == model.Token(..token, revoked: published.revoked),
              "token issuance receipt differs from published token",
            )
        }
      })
    [".kozo", "operations", owner, kind, _]
      if kind == "workspace_create" || kind == "personal_workspace"
    ->
      check_record(c, at, model.workspace_decoder(), fn(reserved) {
        use _ <- result.try(user(c, owner))
        use _ <- result.try(require(
          model.valid_workspace_id(reserved.id) && reserved.created_by == owner,
          "workspace creation receipt does not match its user",
        ))
        // The reservation can precede the registration or survive its retirement.
        case dict.get(workspaces, reserved.id) {
          Ok(Legacy(current)) ->
            require(
              current.created_by == owner,
              "workspace creation receipt belongs to a different user",
            )
          Ok(Published(view)) ->
            require(
              state.workspace(view).created_by == owner,
              "workspace creation receipt belongs to a different user",
            )
          _ -> Ok(Nil)
        }
      })
    _ -> Ok(Nil)
  }
}

fn valid_token(token: model.Token) -> Bool {
  data.is_hash(token.hash) && token.id == model.token_id(token.hash)
}

fn validate_sessions(c: Control, records: Records) -> Result(Nil, String) {
  use sessions <- result.try(
    list.try_fold(records, [], fn(sessions, record) {
      let at = record.0
      case string.split(at, "/") {
        [".kozo", "session_families", _] -> {
          use _ <- result.map(
            check_record(c, at, model.family_decoder(), fn(family) {
              use _ <- result.try(user(c, family.user_id))
              require(
                model.family_path(family.family_id) == at,
                "session family does not match its key",
              )
            }),
          )
          sessions
        }
        [".kozo", "sessions", key] -> {
          use session <- result.map(read(c, at, model.session_decoder()))
          case session {
            Some(session) -> [#(key, session), ..sessions]
            None -> sessions
          }
        }
        _ -> Ok(sessions)
      }
    }),
  )
  let sids =
    sessions
    |> list.map(fn(entry) {
      let session = entry.1
      #(session.user_id, session.family_id, session.sid)
    })
    |> set.from_list
  list.try_each(sessions, fn(entry) {
    let #(key, session) = entry
    use _ <- result.try(require(
      data.is_hash(string.drop_end(key, 5)),
      "session does not match its key",
    ))
    use family <- result.try(read(
      c,
      model.family_path(session.family_id),
      model.family_decoder(),
    ))
    use _ <- result.try(case family {
      Some(family)
        if family.user_id == session.user_id
        && family.family_id == session.family_id
      -> Ok(Nil)
      _ -> Error("session has no matching family")
    })
    case session.replaced_by {
      None -> Ok(Nil)
      Some(replacement) -> {
        // Current rotation stores the family-qualified access sid. Older
        // records can contain just the successor's sid.
        let sid = case string.split(replacement, ".") {
          [family, sid, _] if family == session.family_id -> sid
          _ -> replacement
        }
        require(
          session.revoked
            && set.contains(sids, #(session.user_id, session.family_id, sid)),
          "rotated session has no matching successor",
        )
      }
    }
  })
}

type Workspace {
  Legacy(model.Workspace)
  Published(View)
  Gone
}

fn capture_workspace(
  root: Storage,
  c: Control,
  id: String,
) -> Result(Workspace, String) {
  use registration <- result.try(
    workspace_record.read(c, id) |> result.map_error(string.inspect),
  )
  case registration {
    None | Some(workspace_record.Retired) -> Ok(Gone)
    Some(workspace_record.Ordinary(workspace)) -> Ok(Legacy(workspace))
    Some(workspace_record.Migrating(_)) ->
      Error("workspace " <> id <> " is migrating; retry after activation")
    Some(workspace_record.Verified(_, _)) ->
      Error(
        "workspace "
        <> id
        <> " is awaiting migration activation; retry after activation",
      )
    Some(workspace_record.Synced(location)) -> {
      use view <- result.try(
        state.open_registered(root, id, location)
        |> result.map_error(fn(reason) {
          "workspace " <> id <> ": " <> string.inspect(reason)
        }),
      )
      Ok(Published(view))
    }
  }
}

fn check_members(
  c: Control,
  workspace: model.Workspace,
) -> Result(Nil, String) {
  list.try_each(workspace.members, fn(member) {
    use account <- result.try(user(c, member.user_id))
    require(
      list.contains(account.workspace_ids, workspace.id),
      "workspace " <> workspace.id <> " is missing from a member's user index",
    )
  })
}

fn copy_originals(
  root: Storage,
  target: Storage,
  id: String,
) -> Result(Nil, String) {
  let source = legacy.source(root, id)
  let destination = legacy.source(target, id)
  let at = model.workspace_files(id)
  use stat <- result.try(source.stat("") |> result.map_error(tree.error(at, _)))
  use _ <- result.try(require(
    stat.is_dir,
    "legacy source is not a directory: " <> at,
  ))
  use _ <- result.try(
    destination.mkdir_p("") |> result.map_error(tree.error(at, _)),
  )
  // The legacy files, including rejected originals and trash sidecars, are frozen.
  // The private namespace holds live heads and migration candidates.
  tree.copy(source, destination, fn(at) { at == ".kozo" })
  |> result.replace(Nil)
}

fn preserve_migration(
  root: Storage,
  target: Storage,
  view: View,
) -> Result(Nil, String) {
  case view.location.migration {
    None -> Ok(Nil)
    Some(digest) -> {
      let id = state.workspace(view).id
      let space = legacy.source(target, id)
      let publication = head.content(space, view.location)
      let at = workspace_record.pinned_path(id)
      use _ <- result.try(copy_record(root, target, at, False))
      use pinned <- result.try(
        workspace_record.pinned(control.new(target), id)
        |> result.map_error(string.inspect),
      )
      case pinned, view.publication.stat("migration") {
        // Approved migrations from the former CLI predate the permanent
        // origin pin and the persisted candidate inventory.
        None, Error(port.NotFound) -> copy_originals(root, target, id)
        Some(location), Ok(port.Stat(is_dir: True, ..))
          if location == view.location
        -> {
          use plan <- result.try(copy_migration_records(
            view,
            space,
            publication,
            digest,
          ))
          use _ <- result.try(copy_originals(root, target, id))
          verify_originals(space, plan)
        }
        _, Error(reason) if reason != port.NotFound ->
          Error(tree.error("migration", reason))
        _, _ -> Error("migration origin differs from registration: " <> id)
      }
    }
  }
}

fn copy_migration_records(
  view: View,
  space: Storage,
  publication: Storage,
  digest: String,
) -> Result(legacy.Plan, String) {
  let id = state.workspace(view).id
  let source_path = "migration/source.json"
  use _ <- result.try(copy_record(
    view.publication,
    publication,
    source_path,
    True,
  ))
  use source <- result.try(read(
    control.new(publication),
    source_path,
    legacy.decoder(),
  ))
  use plan <- result.try(case source {
    Some(plan) if plan.workspace.id == id && plan.digest == digest -> Ok(plan)
    _ -> Error("migration source differs from registration: " <> id)
  })
  use _ <- result.try(copy_record(
    view.publication,
    publication,
    "migration/issues.json",
    False,
  ))
  use report <- result.try(
    upgrade.report(state.View(..view, space:))
    |> result.map_error(string.inspect),
  )
  let issues =
    plan.issues != []
    || plan.missing_media != []
    || list.any(plan.shares, fn(link) { result.is_error(link.target_rev) })
  use _ <- result.try(require(
    !issues || report != None,
    "missing migration report: " <> id,
  ))
  Ok(plan)
}

fn copy_record(
  source: Storage,
  target: Storage,
  at: String,
  required: Bool,
) -> Result(Nil, String) {
  case source.read_head(at) {
    Ok(record) -> write(target, at, record.bytes)
    Error(port.NotFound) if !required -> Ok(Nil)
    Error(reason) -> Error(tree.error(at, reason))
  }
}

fn verify_originals(
  storage: Storage,
  plan: legacy.Plan,
) -> Result(Nil, String) {
  let check = fn(at, size, expected) {
    use actual <- result.try(tree.digest(storage, at, size))
    require(
      actual == expected,
      "migration original differs from its manifest: " <> at,
    )
  }
  let documents =
    list.flatten([
      plan.documents,
      list.map(plan.trash, fn(entry) { entry.file }),
      list.map(plan.issues, fn(issue) { issue.file }),
    ])
  use _ <- result.try(
    list.try_each(documents, fn(doc) { check(doc.path, doc.size, doc.sha256) }),
  )
  list.try_each(plan.media, fn(media) {
    check(media.path, media.size, media.sha256)
  })
}
