//// Users, `.kozo/users/<usr_id>.json`, and the provider accounts that sign
//// them in, `.kozo/identities/<provider>/<sha256 hex of subject>.json`.
//// Users have no unique handle: they are found by id or by identity only.

import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import kozo/auth/problem.{type Problem}
import kozo/auth/provider.{type ExternalProfile}
import kozo/store/control.{type Control, Keep, Put}
import kozo/store/id
import kozo/store/model.{type Identity, type User, Identity, IdentityLink, User}

pub fn get(c: Control, user_id: String) -> Result(User, Problem) {
  let gone = problem.Missing("no such user")
  use path <- result.try(model.user_path(user_id) |> result.replace_error(gone))
  case control.read(c, path, model.user_decoder()) {
    Ok(Some(u)) -> Ok(u)
    Ok(None) -> Error(gone)
    Error(e) -> Error(problem.storage_problem(e))
  }
}

/// The user who makes a request, as stored now.
pub fn current(c: Control, user_id: String) -> Result(User, Problem) {
  use error <- result.map_error(get(c, user_id))
  case error {
    problem.Missing(message) -> problem.Unauthenticated(message)
    other -> other
  }
}

/// Change an existing user under the entity lock.
pub fn update(
  c: Control,
  user_id: String,
  change: fn(User) -> Result(User, Problem),
) -> Result(User, Problem) {
  use path <- result.try(
    model.user_path(user_id)
    |> result.replace_error(problem.Missing("no such user")),
  )
  control.update(
    c,
    path,
    model.user_decoder(),
    model.user_to_json,
    problem.storage_problem,
    fn(found) {
      case found {
        None -> Error(problem.Missing("no such user"))
        Some(u) -> {
          use u <- result.map(change(u))
          #(Put(u), u)
        }
      }
    },
  )
}

/// The user a provider account signs in as, `#(user, is_new)`.  The first
/// sign-in of an account makes a new user (`usr_<random>`) and links the
/// account to it; later ones refresh the profile fields the provider still
/// gives.  Holding the identity's lock makes two first sign-ins of one
/// account on this node one user.
pub fn sign_in(
  c: Control,
  p: ExternalProfile,
) -> Result(#(User, Bool), Problem) {
  use path <- result.try(
    model.identity_path(p.provider, p.subject)
    |> result.replace_error(problem.Invalid("bad provider or subject")),
  )
  control.update(
    c,
    path,
    model.identity_link_decoder(),
    model.identity_link_to_json,
    problem.storage_problem,
    fn(found) {
      let linked = case found {
        Some(link) -> update(c, link.user_id, fn(u) { Ok(refresh(u, p)) })
        None -> Error(problem.Missing("no such user"))
      }
      case linked {
        Ok(u) -> Ok(#(Keep, #(u, False)))
        // New, or linked to a user that is gone: a new user.
        Error(problem.Missing(_)) -> {
          use u <- result.map(create(c, p))
          #(Put(IdentityLink(u.id, p.provider, p.subject)), #(u, True))
        }
        Error(e) -> Error(e)
      }
    },
  )
}

fn create(c: Control, p: ExternalProfile) -> Result(User, Problem) {
  let now = id.now_ms()
  let u =
    User(
      id: id.new("usr"),
      name: p.name,
      email: p.email,
      avatar_url: p.avatar_url,
      identities: [identity(p, now)],
      created_at: now,
      workspace_ids: [],
      token_hashes: [],
    )
  // The user file is written before the link to it, so a crash in between
  // leaves an unreachable user, never a link to nothing.
  let assert Ok(path) = model.user_path(u.id)
  control.write(c, path, model.user_to_json(u))
  |> result.map_error(problem.storage_problem)
  |> result.replace(u)
}

fn identity(p: ExternalProfile, now: Int) -> Identity {
  Identity(
    provider: p.provider,
    subject: p.subject,
    display: p.name,
    email: p.email,
    linked_at: now,
  )
}

/// The profile fields the provider gives now replace the stored ones; ones
/// it leaves empty keep theirs.
fn refresh(u: User, p: ExternalProfile) -> User {
  let pick = fn(fresh, old) {
    case fresh {
      "" -> old
      _ -> fresh
    }
  }
  let identities = case
    list.any(u.identities, fn(i) {
      i.provider == p.provider && i.subject == p.subject
    })
  {
    True ->
      list.map(u.identities, fn(i) {
        case i.provider == p.provider && i.subject == p.subject {
          True ->
            Identity(
              ..i,
              display: pick(p.name, i.display),
              email: pick(p.email, i.email),
            )
          False -> i
        }
      })
    False -> list.append(u.identities, [identity(p, id.now_ms())])
  }
  User(
    ..u,
    name: pick(p.name, u.name),
    email: pick(p.email, u.email),
    avatar_url: pick(p.avatar_url, u.avatar_url),
    identities:,
  )
}

/// What a user is shown of themselves (`auth.me`): no provider account ids.
pub fn user_json(u: User) -> json.Json {
  json.object([
    #("id", json.string(u.id)),
    #("name", json.string(u.name)),
    #("email", json.string(u.email)),
    #("avatar_url", json.string(u.avatar_url)),
    #(
      "identities",
      json.array(u.identities, fn(i) {
        json.object([
          #("provider", json.string(i.provider)),
          #("display", json.string(i.display)),
          #("email", json.string(i.email)),
          #("linked_at", json.int(i.linked_at)),
        ])
      }),
    ),
  ])
}
