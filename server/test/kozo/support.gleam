//// Helpers shared by the tests.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import kozo/app
import kozo/auth/context
import kozo/auth/login
import kozo/auth/provider
import kozo/auth/session
import kozo/auth/users
import kozo/config
import kozo/http/transport
import kozo/media/stage
import kozo/media/zip
import kozo/redis_mock
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/store/id
import kozo/sync/data
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/model as sync
import kozo/sync/state
import kozo/transfer_test

@external(erlang, "kozo_test_ffi", "tmp_dir")
pub fn tmp_dir() -> String

@external(erlang, "kozo_test_ffi", "unique")
pub fn unique() -> String

@external(erlang, "kozo_test_ffi", "append")
pub fn append(path: String, bytes: BitArray) -> Nil

@external(erlang, "kozo_test_ffi", "write_bytes")
pub fn write_bytes(path: String, bytes: BitArray) -> Nil

@external(erlang, "kozo_test_ffi", "read_bytes")
pub fn read_bytes(path: String) -> BitArray

@external(erlang, "kozo_test_ffi", "size")
pub fn file_size(path: String) -> Int

@external(erlang, "kozo_test_ffi", "symlink")
pub fn symlink(target: String, link: String) -> Nil

@external(erlang, "kozo_test_ffi", "sleep")
pub fn sleep(ms: Int) -> Nil

/// `[from, from + 1, ..., to]`.
pub fn seq(from: Int, to: Int) -> List(Int) {
  int.range(from: to, to: from - 1, with: [], run: list.prepend)
}

/// Fresh services on a temporary local storage, with GitHub at
/// `github_url`.
pub fn services_with(github_url: String) -> context.Services {
  let assert Ok(storage) = local_fs.open(tmp_dir())
  services_on(storage, github_url)
}

/// Fresh services on a temporary local storage, with GitHub at `github_url`
/// and an explicit `KOZO_GITHUB_ALLOWED_USERS` value.
pub fn services_with_allowlist(
  github_url: String,
  allowed_users: option.Option(String),
) -> context.Services {
  let assert Ok(storage) = local_fs.open(tmp_dir())
  let assert Ok(services) =
    app.services(
      storage,
      config.Config(
        ..config.load(),
        public_url: "https://kozo.test",
        github_client_id: "cid",
        github_client_secret: "csecret",
        github_allowed_users: allowed_users,
        github_authorize_url: Some(github_url <> "/login/oauth/authorize"),
        github_token_url: Some(github_url <> "/login/oauth/access_token"),
        github_api_url: Some(github_url <> "/api"),
        password: None,
      ),
    )
  services
}

/// Services on an existing storage, as a (re)started server builds them.
pub fn services_on(storage: Storage, github_url: String) -> context.Services {
  let assert Ok(services) =
    app.services(
      storage,
      config.Config(
        ..config.load(),
        public_url: "https://kozo.test",
        github_client_id: "cid",
        github_client_secret: "csecret",
        github_allowed_users: None,
        github_authorize_url: Some(github_url <> "/login/oauth/authorize"),
        github_token_url: Some(github_url <> "/login/oauth/access_token"),
        github_api_url: Some(github_url <> "/api"),
        password: None,
      ),
    )
  services
}

/// `services` with the Redis index on a fresh loopback RESP2 server
/// (`redis_mock`, `mode` `upstash`, `redisearch` or `plain`).
pub fn with_index(
  services: context.Services,
  mode: String,
) -> #(context.Services, redis_mock.Mock) {
  // A password of its own: a client left behind by another test cannot
  // talk to this server, even on the same port.
  let password = "pw-" <> unique()
  let mock = redis_mock.start(mode, Some(password))
  let cfg =
    config.Config(
      ..config.load(),
      redis_url: Some(
        "redis://default:"
        <> password
        <> "@127.0.0.1:"
        <> int.to_string(redis_mock.port(mock)),
      ),
      redis_reconcile_seconds: 0,
    )
  let assert Ok(Some(r)) =
    app.start_redis(cfg, services.storage, services.control)
  #(context.Services(..services, index: Some(r.index)), mock)
}

pub fn services() -> context.Services {
  services_with("http://127.0.0.1:9")
}

/// Sign a GitHub account in directly (no OAuth round trip).
pub fn sign_in(
  services: context.Services,
  github_id: Int,
  name: String,
) -> session.Pair {
  let assert Ok(#(_, pair)) =
    login.sign_in(
      services,
      provider.ExternalProfile(
        "github",
        int.to_string(github_id),
        name,
        name <> "@example.com",
        "",
      ),
    )
  pair
}

/// The context a web request with this sign-in gets, without HTTP.
pub fn ctx(
  services: context.Services,
  pair: session.Pair,
) -> context.AuthContext {
  let anon = context.anonymous(services)
  let assert Ok(access) = session.check_access(services.keys, pair.access)
  let assert Ok(user) = users.get(services.control, access.user_id)
  context.AuthContext(
    ..anon,
    user: Some(user),
    via: context.WebSession(access.sid, access.expires_at),
    token_scopes: context.all_scopes,
  )
}

/// The files of an archive as `#(name, bytes)`, as an import reads them.
pub fn unzip(
  archive: BitArray,
  limits: zip.Limits,
) -> Result(List(#(String, BitArray)), zip.ZipError) {
  transfer_test.unpack(archive, limits)
}

/// Publish a small fixture through the production stage and commit engine.
pub fn publish_asset(
  ctx: context.AuthContext,
  ws_id: String,
  ext: String,
  bytes: BitArray,
) -> String {
  let assert Ok(actor) = context.sync_actor(ctx)
  let root = ctx.services.storage
  let assert Ok(view) = state.require_view(root, ws_id)
  let revision = state.members_rev(view)
  let upload_id = id.random_hex(16)
  let hash = data.hash(bytes)
  let size = bit_array.byte_size(bytes)
  let assert Ok(scope) = stage.make(root, ws_id, actor.user_id)
  let authorize = fn(audience: stage.Audience) {
    state.check_audience(view, audience.members_rev, audience.target)
  }
  let plan = stage.Plan(stage.Asset, hash, size, stage.Audience(revision, None))
  let assert Ok(_) = stage.start(scope, upload_id, plan, size, authorize)
  let read = fn(_) { Ok(transport.Chunk(bytes, transport.no_body())) }
  let assert Ok(_) = stage.put_part(scope, upload_id, 0, read, authorize)
  let assert Ok(_) = stage.seal(scope, upload_id, authorize)
  let operations = [
    sync.Operation(
      upload_id,
      [],
      sync.PublishAsset(upload_id, hash, ext, None, sync.Audience(revision, 0)),
    ),
  ]
  let assert Ok(receipt) =
    engine.push(
      root,
      ws_id,
      actor,
      sync.Batch(
        sync.Idempotent(upload_id),
        digest.digest(operations),
        state.cursor(view),
        0,
        operations,
      ),
    )
  let assert sync.Accepted(_) = receipt.decision
  hash
}
