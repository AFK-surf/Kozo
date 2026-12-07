//// The supervision tree: in Phase 0, the HTTP listener only.

import gleam/int
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import kozo/config.{type Config}
import kozo/http/router
import logging
import mist
import wisp
import wisp/wisp_mist

pub fn start(
  cfg: Config,
) -> Result(actor.Started(supervisor.Supervisor), String) {
  wisp.configure_logger()
  // Nothing is signed with this yet; sessions are hashed server-side tokens.
  let secret_key_base = wisp.random_string(64)
  use started <- result.map(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(
      wisp_mist.handler(router.handle, secret_key_base)
      |> mist.new
      |> mist.bind(cfg.bind)
      |> mist.port(cfg.port)
      |> mist.supervised,
    )
    |> supervisor.start
    |> result.map_error(string.inspect),
  )
  logging.log(
    logging.Info,
    "kozo listening on " <> cfg.bind <> ":" <> int.to_string(cfg.port),
  )
  started
}
