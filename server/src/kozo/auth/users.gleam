//// Users, `.kozo/users/<github id>.json`.

import gleam/option.{None, Some}
import gleam/result
import kozo/auth/context.{type Problem}
import kozo/store/control.{type Control, Put}
import kozo/store/model.{type User}

pub fn get(c: Control, user_id: String) -> Result(User, Nil) {
  use path <- result.try(model.user_path(user_id))
  case control.read(c, path, model.user_decoder()) {
    Ok(Some(u)) -> Ok(u)
    _ -> Error(Nil)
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
    |> result.replace_error(context.Missing("no such user")),
  )
  control.update(
    c,
    path,
    model.user_decoder(),
    model.user_to_json,
    context.storage_problem,
    fn(found) {
      case found {
        None -> Error(context.Missing("no such user"))
        Some(u) -> {
          use u <- result.map(change(u))
          #(Put(u), u)
        }
      }
    },
  )
}

/// Create or refresh a user from their GitHub profile: `#(user, is_new)`.
pub fn upsert(c: Control, fresh: User) -> Result(#(User, Bool), Problem) {
  use path <- result.try(
    model.user_path(fresh.id)
    |> result.replace_error(context.Invalid("bad user id")),
  )
  control.update(
    c,
    path,
    model.user_decoder(),
    model.user_to_json,
    context.storage_problem,
    fn(found) {
      case found {
        None -> Ok(#(Put(fresh), #(fresh, True)))
        Some(old) -> {
          let u =
            model.User(
              ..old,
              login: fresh.login,
              name: fresh.name,
              email: fresh.email,
              avatar_url: fresh.avatar_url,
            )
          Ok(#(Put(u), #(u, False)))
        }
      }
    },
  )
}
