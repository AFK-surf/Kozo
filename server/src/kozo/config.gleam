//// Process configuration, read once from the environment.

import envoy
import gleam/int
import gleam/result

pub type Config {
  Config(
    /// `KOZO_BIND`, default `127.0.0.1`.
    bind: String,
    /// `KOZO_PORT`, default 8080.
    port: Int,
  )
}

pub fn load() -> Config {
  Config(
    bind: envoy.get("KOZO_BIND") |> result.unwrap("127.0.0.1"),
    port: envoy.get("KOZO_PORT")
      |> result.try(int.parse)
      |> result.unwrap(8080),
  )
}
