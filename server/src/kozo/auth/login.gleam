//// Signing a provider's profile in, the same for every provider: find or
//// create the user, make their personal workspace on the first sign-in, and
//// start a web session.

import gleam/json
import gleam/result
import kozo/auth/context.{type Services}
import kozo/auth/problem.{type Problem}
import kozo/auth/provider.{type ExternalProfile}
import kozo/auth/session
import kozo/auth/tokens
import kozo/auth/users
import kozo/store/control
import kozo/store/model.{type User}
import kozo/workspace/workspace

pub fn sign_in(
  services: Services,
  p: ExternalProfile,
) -> Result(#(User, session.Pair), Problem) {
  let c = services.control
  use #(user, is_new) <- result.try(users.sign_in(c, p))
  use _ <- result.try(case is_new {
    True -> workspace.create_personal(services, user) |> result.replace(Nil)
    False -> Ok(Nil)
  })
  use pair <- result.map(
    session.start(
      c,
      services.keys,
      user.id,
      session.Lifetimes(services.access_ttl_ms, services.refresh_ttl_ms),
    )
    |> result.map_error(problem.storage_problem),
  )
  control.audit(
    c,
    tokens.event("auth.login", user.id, [
      #("provider", json.string(p.provider)),
      #("first", json.bool(is_new)),
    ]),
  )
  #(user, pair)
}
