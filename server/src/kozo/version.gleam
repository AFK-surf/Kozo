/// The version this server reports, `vYYYY.M.N`: the `kozo` application's, which is
/// gleam.toml's unless the release was built with `KOZO_VERSION`.
@external(erlang, "kozo_ffi", "version")
pub fn current() -> String
