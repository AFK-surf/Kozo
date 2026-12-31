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
  use found <- result.try(read(c, user_id))
  option.to_result(found, problem.Missing("no such user"))
}

/// The user who makes a request, as stored now.
pub fn current(c: Control, user_id: String) -> Result(User, Problem) {
  use error <- result.map_error(get(c, user_id))
  case error {
    problem.Missing(message) -> problem.Unauthenticated(message)
    other -> other
  }
}

/// A missing account and an unavailable account lookup have different
/// meanings for discovery and when authorizing a sync request.
pub fn read(
  c: Control,
  user_id: String,
) -> Result(option.Option(User), Problem) {
  use path <- result.try(
    model.user_path(user_id)
    |> result.replace_error(problem.Missing("no such user")),
  )
  control.read(c, path, model.user_decoder())
  |> result.map_error(problem.storage_problem)
}

/// Change an existing user against the version that supplied its indexes.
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
          use next <- result.map(change(u))
          case next == u {
            True -> #(Keep, u)
            False -> #(Put(next), next)
          }
        }
      }
    },
  )
}

/// Reserve one account identity before creating its user and personal
/// workspace. A crash can leave a pending reservation that any replica can
/// complete. Existing identity records decode as ready.
pub fn sign_in(
  c: Control,
  p: ExternalProfile,
  prepare: fn(User) -> Result(Nil, Problem),
) -> Result(#(User, Bool), Problem) {
  use path <- result.try(
    model.identity_path(p.provider, p.subject)
    |> result.replace_error(problem.Invalid("bad provider or subject")),
  )
  use link <- result.try(
    update_link(c, path, fn(found) {
      case found {
        Some(link) if link.provider == p.provider && link.subject == p.subject ->
          Ok(#(Keep, link))
        Some(_) -> Error(problem.Unavailable("identity record does not match"))
        None -> {
          let link = IdentityLink(id.new("usr"), p.provider, p.subject, True)
          Ok(#(Put(link), link))
        }
      }
    }),
  )
  case link.pending {
    False ->
      update(c, link.user_id, fn(u) { Ok(refresh(u, p)) })
      |> result.map(fn(user) { #(user, False) })
    True -> {
      use user <- result.try(prepare_user(c, link.user_id, p))
      use _ <- result.try(prepare(user))
      let ready = IdentityLink(..link, pending: False)
      use first <- result.try(
        update_link(c, path, fn(found) {
          case found {
            Some(current) if current == link -> Ok(#(Put(ready), True))
            Some(current) if current == ready -> Ok(#(Keep, False))
            _ -> Error(problem.Unavailable("identity reservation changed"))
          }
        }),
      )
      use user <- result.map(get(c, user.id))
      #(user, first)
    }
  }
}

fn update_link(
  c: Control,
  path: String,
  decide: fn(option.Option(model.IdentityLink)) ->
    Result(#(control.Change(model.IdentityLink), a), Problem),
) -> Result(a, Problem) {
  control.update(
    c,
    path,
    model.identity_link_decoder(),
    model.identity_link_to_json,
    problem.storage_problem,
    decide,
  )
}

fn prepare_user(
  c: Control,
  user_id: String,
  p: ExternalProfile,
) -> Result(User, Problem) {
  use path <- result.try(
    model.user_path(user_id)
    |> result.replace_error(problem.Unavailable("invalid reserved user ID")),
  )
  control.update(
    c,
    path,
    model.user_decoder(),
    model.user_to_json,
    problem.storage_problem,
    fn(found) {
      case found {
        Some(user) if user.id == user_id -> Ok(#(Keep, user))
        Some(_) -> Error(problem.Unavailable("reserved user ID does not match"))
        None -> {
          let now = id.now_ms()
          let user =
            User(
              id: user_id,
              name: p.name,
              email: p.email,
              avatar_url: p.avatar_url,
              identities: [identity(p, now)],
              created_at: now,
              workspace_ids: [],
              token_hashes: [],
            )
          Ok(#(Put(user), user))
        }
      }
    },
  )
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
