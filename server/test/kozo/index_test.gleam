//// The optional Redis index (`kozo/index`): the tokenizer, the RESP client,
//// the queries of both full-text dialects, and the index end to end through
//// REST and MCP on the real Redis `KOZO_TEST_REDIS_URL` names (its Lua
//// scripts, its search), behind a loopback proxy that injects faults
//// (`redis_mock`), with the storage counted so that no request scans it, and
//// the storage staying the source of truth when Redis is down, failing,
//// stalled or flushed.  Without `KOZO_TEST_REDIS_URL` the tests that need a
//// Redis say they were skipped, unless `KOZO_TEST_REDIS_REQUIRED=1` (CI):
//// then they fail, and the real Redis must have full-text search.  That
//// Redis must be one for tests alone: they delete every `kozo:*` key in its
//// database 0.

import envoy
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{type Method, Delete, Get, Post}
import gleam/http/request
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/app
import kozo/auth/context
import kozo/auth/problem
import kozo/auth/session
import kozo/config
import kozo/doc/path
import kozo/doc/service
import kozo/http/router
import kozo/index/index.{type Index}
import kozo/index/reconcile
import kozo/index/redis
import kozo/index/sync_index
import kozo/index/tokenize
import kozo/media/asset
import kozo/media_fixtures
import kozo/redis_mock.{type Mock}
import kozo/sim as simulate
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/support
import kozo/sync/content
import kozo/sync/digest
import kozo/sync/engine
import kozo/sync/head
import kozo/sync/model
import kozo/sync/state
import kozo/workspace/workspace

// --- words -------------------------------------------------------------------

pub fn cjk_words_are_pairs_and_characters_test() {
  assert tokenize.index_words("纸与字", 1000) == "纸与 与字 纸 与 字"
  assert tokenize.query_words("纸与字") == ["纸与", "与字"]
  assert tokenize.query_words("纸") == ["纸"]
  // Mixed scripts, case, punctuation and full-width letters.
  assert tokenize.index_words("Hello, 世界! ＡＢＣ-42 Ünïcode", 1000)
    == "hello 世界 世 界 abc 42 ünïcode"
  assert tokenize.query_words("QUICK brown, quick") == ["quick", "brown"]
  assert tokenize.query_words("「写作」：晨间") == ["写作", "晨间"]
  assert tokenize.query_words("ひらがな カタカナ 한국어")
    == ["ひら", "らが", "がな", "カタ", "タカ", "カナ", "한국", "국어"]
  // Nothing a search engine reads as syntax survives.
  assert tokenize.query_words("\"} @ws:{*} | -x (y) \\ $eq")
    == ["ws", "x", "y", "eq"]
  assert tokenize.query_words("  ...  ") == []
  // Cut at a byte budget, never inside a character.
  assert tokenize.index_words("纸与字", 4) == "纸"
  assert tokenize.utf8_prefix("纸与字", 7) == "纸与"
}

pub fn redis_urls_test() {
  let assert Ok(redis.Settings("127.0.0.1", 6379, False, None, None, 0)) =
    redis.parse_url("redis://127.0.0.1")
  let assert Ok(redis.Settings(
    "eu1-example.upstash.io",
    6379,
    True,
    Some("default"),
    Some("p@ss:word"),
    0,
  )) =
    redis.parse_url(
      "rediss://default:p%40ss%3Aword@eu1-example.upstash.io:6379",
    )
  let assert Ok(redis.Settings("h", 6380, False, None, Some("pw"), 3)) =
    redis.parse_url("redis://:pw@h:6380/3")
  let assert Error(_) = redis.parse_url("http://h")
  let assert Error(_) = redis.parse_url("redis://h/x")
  let assert Error(_) = redis.parse_url("redis://")
  let assert Ok(redis.Settings("::1", 6390, False, None, None, 0)) =
    redis.parse_url("redis://[::1]:6390")
  let assert Error(_) = redis.parse_url("redis://h:x")
  let assert Error(_) = redis.parse_url("redis://h:0")
  let assert Error(_) = redis.parse_url("redis://h:65536")
  let assert Ok(redis.Settings("h", 6379, False, None, None, 0)) =
    redis.parse_url("redis://h:")
  let assert Ok(redis.Settings(
    "eu1.example.io",
    6379,
    True,
    Some("default"),
    Some("pw"),
    2,
  )) =
    redis.parse_url(
      "REDISS://default:pw@EU1.Example.IO:6379/2?ssl_cert_reqs=required#x",
    )
}

pub fn queries_cannot_be_injected_test() {
  assert index.escape_term("ws_01J-x") == "ws\\_01J\\-x"
  assert index.escape_term("a}|@b") == "a\\}\\|\\@b"
  assert index.escape_term("纸与") == "纸与"
  assert !index.ws_id_ok("ws_1} @ws:{*")
  assert !index.ws_id_ok("")
  assert index.ws_id_ok("ws_06H52ADWN2ERWMDSCDC840VGEM")
  // Upstash's filter is JSON: a value is always a string in it.
  let assert [_, _, filter, ..] =
    index.query_command(index.Upstash, "ws_A", Some("a\"b"), ["x\"}"], 5)
  assert string.contains(filter, "\"$eq\":\"x\\\"}\"")
  let assert [_, _, q, ..] =
    index.query_command(index.RediSearch, "ws_A", None, ["纸与", "a"], 5)
  assert q
    == "@ws:{ws\\_A} @search_title|search_body:纸与 @search_title|search_body:a"
}

/// Upstash's search answers (`SEARCH.QUERY`), as its documentation shows
/// them: key, score, then the selected fields as pairs; none selected, or
/// none there, is key and score alone.
pub fn upstash_replies_are_read_test() {
  let reply =
    redis.Array([
      redis.Array([
        redis.Bulk("kozo:idx:v1:doc:ws_A:a.md"),
        redis.Bulk("1.5"),
        redis.Array([
          redis.Array([redis.Bulk("path"), redis.Bulk("a.md")]),
          redis.Array([redis.Bulk("title"), redis.Bulk("A")]),
        ]),
      ]),
      redis.Array([redis.Bulk("kozo:idx:v1:doc:ws_A:b.md"), redis.Bulk("1.0")]),
    ])
  let assert Ok([a, b]) = index.parse_results(index.Upstash, reply)
  assert dict.to_list(a) |> list.sort(fn(x, y) { string.compare(x.0, y.0) })
    == [#("path", "a.md"), #("title", "A")]
  assert dict.size(b) == 0
  assert index.parse_results(index.Upstash, redis.Null) == Ok([])
  let assert Error(_) =
    index.parse_results(index.Upstash, redis.Array([redis.Bulk("x")]))
}

pub fn resp_parser_test() {
  let assert #(
    Ok(redis.Array([redis.Bulk("a"), redis.Null, redis.Integer(-3)])),
    "",
  ) = parse(<<"*3\r\n$1\r\na\r\n$-1\r\n:-3\r\n">>)
  // A reply cut anywhere asks for more, with a lower bound of what it needs.
  let assert #(Error(15), _) = parse(<<"*2\r\n$5\r\nhel">>)
  let assert #(Ok(redis.RedisError("ERR x")), "+OK\r\n") =
    parse(<<"-ERR x\r\n+OK\r\n">>)
  // Not a reply: never waited on.
  let assert #(Error(-1), _) = parse(<<"*-3\r\n">>)
  let assert #(Error(-1), _) = parse(<<"$x\r\n">>)
}

@external(erlang, "kozo_index_test_ffi", "parse")
fn parse(bytes: BitArray) -> #(Result(redis.Reply, Int), String)

// --- end to end --------------------------------------------------------------

type Api {
  Api(
    services: context.Services,
    ws_id: String,
    other_ws: String,
    rest: fn(Method, String, Option(json.Json)) -> #(Int, String),
    rest_in: fn(String, Method, String, Option(json.Json)) -> #(Int, String),
    mcp: fn(String, List(#(String, json.Json))) -> String,
    root: Storage,
    caller: context.AuthContext,
    /// Every directory listed and every `.md` read under a workspace.
    lists: Subject(String),
    reads: Subject(String),
    index: Option(Index),
    mock: Option(Mock),
  )
}

/// `base` telling `lists` and `reads` of every listing and every read.
fn counted(
  base: Storage,
  lists: Subject(String),
  reads: Subject(String),
) -> Storage {
  port.Storage(
    ..base,
    list: fn(dir) {
      process.send(lists, dir)
      base.list(dir)
    },
    read_range: fn(at, offset, length) {
      process.send(reads, at)
      base.read_range(at, offset, length)
    },
    read_all: fn(at) {
      process.send(reads, at)
      base.read_all(at)
    },
  )
}

fn drain(inbox: Subject(a)) -> List(a) {
  case process.receive(inbox, 0) {
    Ok(e) -> [e, ..drain(inbox)]
    Error(_) -> []
  }
}

/// Listings and document reads of workspace files since the last call.
fn scans(api: Api) -> #(List(String), List(String)) {
  let lists =
    drain(api.lists) |> list.filter(string.starts_with(_, "workspaces/"))
  let reads =
    drain(api.reads)
    |> list.filter(fn(p) {
      string.starts_with(p, "workspaces/") && string.ends_with(p, ".md")
    })
  #(lists, reads)
}

fn setup(mode: Option(String)) -> Api {
  let lists = process.new_subject()
  let reads = process.new_subject()
  let assert Ok(base) = local_fs.open(support.tmp_dir())
  let root = counted(base, lists, reads)
  let services = support.services_on(root, "http://127.0.0.1:9")
  let #(mock, idx) = case mode {
    None -> #(None, None)
    Some(m) -> {
      // A password of its own: a client another test left behind cannot
      // talk to this test's proxy, even on the same port.
      let password = "s3cret-" <> support.unique()
      let mock = redis_mock.start(m, Some(password))
      let url =
        "redis://default:"
        <> password
        <> "@127.0.0.1:"
        <> int.to_string(redis_mock.port(mock))
        <> "/2"
      let cfg =
        config.Config(
          ..config.load(),
          redis_url: Some(url),
          redis_reconcile_seconds: 0,
        )
      let assert Ok(Some(r)) = app.start_redis(cfg, root, services.control)
      #(Some(mock), Some(r.index))
    }
  }
  let services = context.Services(..services, index: idx)
  let lin = support.sign_in(services, 1, "lin")
  let caller = support.ctx(services, lin)
  let assert Ok(ws) = workspace.create_sync(caller, "Index", "index-fixture")
  let assert Ok(other) = workspace.create_sync(caller, "Other", "index-other")
  let as_lin = fn(req) {
    request.set_header(
      req,
      "cookie",
      session.access_cookie <> "=" <> lin.access,
    )
  }
  let rest_in = fn(ws_id, method, at, body) {
    let req =
      simulate.request(method, "/api/v1/workspaces/" <> ws_id <> at) |> as_lin
    let req = case body {
      Some(b) -> simulate.json_body(req, b)
      None -> req
    }
    let resp = router.handle(req, services)
    #(resp.status, simulate.read_body(resp))
  }
  let mcp = fn(tool, args: List(#(String, json.Json))) {
    simulate.request(Post, "/mcp")
    |> as_lin
    |> simulate.json_body(
      json.object([
        #("jsonrpc", json.string("2.0")),
        #("id", json.int(1)),
        #("method", json.string("tools/call")),
        #(
          "params",
          json.object([
            #("name", json.string(tool)),
            #(
              "arguments",
              json.object([#("workspace_id", json.string(ws.id)), ..args]),
            ),
          ]),
        ),
      ]),
    )
    |> router.handle(services)
    |> simulate.read_body
  }
  Api(
    services:,
    ws_id: ws.id,
    other_ws: other.id,
    rest: fn(method, at, body) { rest_in(ws.id, method, at, body) },
    rest_in:,
    mcp:,
    root:,
    caller:,
    lists:,
    reads:,
    index: idx,
    mock:,
  )
}

/// The end of a test: its Redis client stopped (none is left reconnecting
/// to a port a later test's server may get), then its server.
fn stop(api: Api) -> Nil {
  case api.index {
    Some(idx) -> redis.stop(idx.client)
    None -> Nil
  }
  case api.mock {
    Some(mock) -> redis_mock.stop(mock)
    None -> Nil
  }
}

/// `run` with an index on the real Redis behind a proxy of `mode`
/// (`redisearch`, or `plain`: without search), or a line saying the test was
/// skipped.
fn with_redis(mode: String, run: fn(Api) -> Nil) -> Nil {
  use _ <- with_real_redis("a test of the index on Redis (" <> mode <> ")")
  let api = setup(Some(mode))
  run(api)
  stop(api)
}

fn view(api: Api, ws: String) -> state.View {
  let assert Ok(view) = state.require_view(api.root, ws)
  view
}

fn push(
  api: Api,
  ws: String,
  pinned: state.View,
  command: model.Command,
) -> model.Decision {
  let key = support.unique()
  let operations = [model.Operation(key, [], command)]
  let batch =
    model.Batch(
      model.Idempotent(key),
      digest.digest(operations),
      state.cursor(pinned),
      0,
      operations,
    )
  let assert Ok(actor) = context.sync_actor(api.caller)
  let assert Ok(receipt) = engine.push(api.root, ws, actor, batch)
  receipt.decision
}

fn folder(api: Api, ws: String, at: String) -> model.Target {
  case at {
    "" -> model.Target("", 0)
    _ -> {
      let pinned = view(api, ws)
      case state.at_path(pinned, at) {
        Ok(object) -> model.Target(object.id, object.generation)
        Error(problem.Missing(_)) -> {
          let #(parent, name) = path.split(at)
          let parent = folder(api, ws, parent)
          let pinned = view(api, ws)
          let id = "folder_" <> support.unique()
          let audience = model.Audience(state.members_rev(pinned), 0)
          let assert model.Accepted(_) =
            push(
              api,
              ws,
              pinned,
              model.CreateFolder(id, parent, name, audience),
            )
          model.Target(id, 1)
        }
        Error(reason) -> panic as string.inspect(reason)
      }
    }
  }
}

fn create(
  api: Api,
  ws: String,
  at: String,
  title: String,
  body: String,
) -> Nil {
  let parent = folder(api, ws, at)
  let pinned = view(api, ws)
  let audience = model.Audience(state.members_rev(pinned), 0)
  let content = case
    string.starts_with(body, "---\n") || string.starts_with(body, "# ")
  {
    True -> body
    False -> "# " <> title <> "\n\n" <> body
  }
  let command =
    model.CreateDocument(
      "doc_" <> support.unique(),
      parent,
      path.slugify(title) <> ".md",
      model.Inline(<<content:utf8>>),
      audience,
    )
  let assert model.Accepted(_) = push(api, ws, pinned, command)
  Nil
}

fn remove(api: Api, at: String, recursive: Bool) -> Nil {
  let current = view(api, api.ws_id)
  let assert Ok(object) = state.at_path(current, at)
  let command =
    model.Delete(
      model.Target(object.id, object.generation),
      object.location_rev,
      object.content_rev,
      object.tree_rev,
      recursive,
    )
  let assert model.Accepted(_) = push(api, api.ws_id, current, command)
  Nil
}

fn move_to_root(api: Api, at: String, destination: String) -> Nil {
  let current = view(api, api.ws_id)
  let assert Ok(object) = state.at_path(current, at)
  let audience = model.Audience(state.members_rev(current), object.share_rev)
  let command =
    model.Move(
      model.Target(object.id, object.generation),
      object.location_rev,
      model.Target("", 0),
      destination,
      audience,
    )
  let assert model.Accepted(_) = push(api, api.ws_id, current, command)
  Nil
}

fn wait_ready(api: Api, ws: String) -> Nil {
  let assert Some(idx) = api.index
  wait_until(
    fn() {
      let _ = api.rest_in(ws, Get, "/search?q=x", None)
      reconcile.read_sync(idx, view(api, ws), fn() { Ok(Nil) }) == Ok(Nil)
      && redis.command(idx.client, ["GET", index.lock_key(ws)])
      == Ok(redis.Null)
    },
    100,
  )
}

fn paths(answer: String, field: String) -> List(String) {
  let assert Ok(found) =
    json.parse(
      answer,
      decode.at([field], decode.list(decode.at(["path"], decode.string))),
    )
  found
}

fn code(answer: String) -> String {
  let assert Ok(c) = json.parse(answer, decode.at(["code"], decode.string))
  c
}

fn seed(api: Api) -> Nil {
  let _ = create(api, api.ws_id, "notes", "纸与墨", "# 纸与墨\n\n晨间写作。纸与字的故事，写在纸上。\n")
  let _ =
    create(
      api,
      api.ws_id,
      "",
      "Quick Brown Fox",
      "The QUICK brown fox jumps.\n",
    )
  let _ =
    create(
      api,
      api.ws_id,
      "notes/daily",
      "Monday",
      "---\ntitle: Real Monday\ntags: [day, 周一]\n---\nnothing quick here\n",
    )
  // The same words in another workspace never show in this one.
  let _ = create(api, api.other_ws, "", "纸与字 elsewhere", "纸与字 quick brown\n")
  Nil
}

pub fn without_redis_search_is_503_and_published_listing_scans_nothing_test() {
  let api = setup(None)
  seed(api)
  let _ = scans(api)
  let #(status, answer) = api.rest(Get, "/search?q=quick", None)
  assert status == 503 && code(answer) == "search_unavailable"
  let #(status, answer) = api.rest(Get, "/docs?recursive=true&limit=10", None)
  assert status == 200 && list.length(paths(answer, "docs")) == 3
  let #(status, answer) =
    api.rest(Get, "/docs?folder=notes&recursive=false", None)
  assert status == 200 && paths(answer, "docs") == ["notes/纸与墨.md"]
  assert scans(api) == #([], [])
  let #(status, _) = api.rest(Post, "/index/rebuild", None)
  assert status == 503
  let mcp = api.mcp("doc_search", [#("q", json.string("quick"))])
  assert string.contains(mcp, "search_unavailable")
}

pub fn search_and_listing_test() {
  use api <- with_redis("redisearch")
  let assert Some(mock) = api.mock
  seed(api)
  wait_ready(api, api.ws_id)
  wait_ready(api, api.other_ws)
  let _ = scans(api)
  let #(status, answer) = api.rest(Get, "/search?q=纸与字", None)
  assert status == 200 && paths(answer, "hits") == ["notes/纸与墨.md"]
  let at = bit_array.byte_size(<<"# 纸与墨\n\n晨间写作。":utf8>>)
  assert string.contains(answer, "\"offsets\":[" <> int.to_string(at) <> "]")
  let #(_, answer) = api.rest(Get, "/search?q=QUICK", None)
  assert paths(answer, "hits")
    == ["quick-brown-fox.md", "notes/daily/monday.md"]
  assert string.contains(answer, "\"title_match\":true")
  let #(_, answer) = api.rest(Get, "/search?q=quick%20brown", None)
  assert paths(answer, "hits") == ["quick-brown-fox.md"]
  let #(_, answer) = api.rest(Get, "/search?q=quick&folder=notes", None)
  assert paths(answer, "hits") == ["notes/daily/monday.md"]
  let #(status, answer) =
    api.rest(Get, "/search?q=%22%7D%20%40ws%3A%7B*%7D%20%7C%20-x", None)
  assert status == 200 && paths(answer, "hits") == []
  let #(status, _) = api.rest(Get, "/search?q=%20", None)
  assert status == 400
  let mcp = api.mcp("doc_search", [#("q", json.string("纸与字"))])
  assert string.contains(mcp, "notes/纸与墨.md")
    && !string.contains(mcp, "elsewhere")
  let #(status, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert status == 200 && list.length(paths(answer, "docs")) == 3
  assert scans(api) == #([], [])
  create(api, api.ws_id, "notes", "Fresh", "zebra crossing")
  wait_hits(api, "zebra", ["notes/fresh.md"], 100)
  move_to_root(api, "notes", "archive")
  wait_hits(api, "zebra", ["archive/fresh.md"], 100)
  remove(api, "archive/fresh.md", False)
  wait_hits(api, "zebra", [], 100)
  remove(api, "archive", True)
  let #(_, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert paths(answer, "docs") == ["quick-brown-fox.md"]
  let sent = redis_mock.commands(mock)
  assert list.contains(sent, "SEARCH.CREATE")
    && list.contains(sent, "FT.SEARCH")
  assert list.contains(sent, "SELECT")
  let sentence = "清晨雨停之后我沿着河边散步看见远方山间云雾逐渐散开阳光照亮小镇街道"
  assert list.length(tokenize.query_words(sentence)) == 32
  create(api, api.ws_id, "", "Morning", sentence)
  wait_hits(api, "清晨", ["morning.md"], 100)
  let #(status, answer) = api.rest(Get, "/search?q=" <> sentence <> "旁", None)
  assert status == 200 && paths(answer, "hits") == ["morning.md"]
}

pub fn redis_without_search_still_lists_test() {
  use api <- with_redis("plain")
  seed(api)
  wait_ready(api, api.ws_id)
  let _ = scans(api)
  let #(status, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert status == 200 && list.length(paths(answer, "docs")) == 3
  let #(status, answer) = api.rest(Get, "/search?q=quick", None)
  assert status == 503 && code(answer) == "search_unavailable"
  assert scans(api) == #([], [])
}

pub fn writes_never_depend_on_redis_test() {
  use api <- with_redis("redisearch")
  let assert Some(mock) = api.mock
  let assert Some(idx) = api.index
  seed(api)
  wait_ready(api, api.ws_id)
  redis_mock.set_fault(mock, "down")
  wait_until(
    fn() { redis.command(idx.client, ["PING"]) != Ok(redis.Simple("PONG")) },
    100,
  )
  create(api, api.ws_id, "", "While Down", "walrus")
  let #(status, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert status == 200 && list.contains(paths(answer, "docs"), "while-down.md")
  let #(status, answer) = api.rest(Get, "/search?q=walrus", None)
  assert status == 503 && code(answer) == "search_unavailable"
  redis_mock.set_fault(mock, "failing")
  create(api, api.ws_id, "", "While Failing", "narwhal")
  redis_mock.set_fault(mock, "stalled")
  create(api, api.ws_id, "", "While Stalled", "okapi")
  redis_mock.set_fault(mock, "none")
  wait_hits(api, "walrus", ["while-down.md"], 100)
  wait_hits(api, "narwhal", ["while-failing.md"], 100)
  wait_hits(api, "okapi", ["while-stalled.md"], 100)
}

pub fn cutoff_rebuild_and_stale_pinned_read_never_corrupt_search_test() {
  use api <- with_redis("redisearch")
  let assert Some(mock) = api.mock
  let assert Some(idx) = api.index
  seed(api)
  wait_ready(api, api.ws_id)
  let old = view(api, api.ws_id)
  let fresh = index.doc_key(api.ws_id, "fresh.md")
  let cursor = index.sync_cursor_key(api.ws_id)
  let lock = index.lock_key(api.ws_id)
  let wait_unlocked = fn() {
    wait_until(
      fn() { redis.command(idx.client, ["GET", lock]) == Ok(redis.Null) },
      100,
    )
  }
  create(
    api,
    api.ws_id,
    "",
    "Fresh",
    "walrus " <> string.repeat(" ", content.inline_bytes),
  )
  let next = view(api, api.ws_id)
  assert redis.command(idx.client, ["HGET", fresh, "path"]) == Ok(redis.Null)
  // Reading the chunked body is after cursor invalidation and immediately
  // before the guarded Lua write of its hash. Let Redis commit that write
  // and have the proxy drop the reply.
  let storage =
    port.Storage(..next.storage, read_all: fn(at) {
      let bytes = next.storage.read_all(at)
      case bytes, at {
        Ok(_), "body/" <> _ ->
          redis_mock.set_fault(mock, "cut_after:-- kozo:sync-index v1")
        _, _ -> Nil
      }
      bytes
    })
  let assert Error(reconcile.Failed("closed")) =
    reconcile.run_sync(idx, state.View(..next, storage:))
  assert redis_mock.fault(mock) == "none"
  wait_connected(api)
  assert redis.command(idx.client, ["HGET", fresh, "path"])
    == Ok(redis.Bulk("fresh.md"))
  assert redis.command(idx.client, ["GET", cursor]) == Ok(redis.Null)
  assert sync_index.query(idx, next, fn() { Ok(Nil) }) == Error(index.Building)
  // The disconnected writer could not release its lease. Let Redis expire
  // it without waiting the full production lease interval in this test.
  let assert Ok(_) = redis.command(idx.client, ["PEXPIRE", lock, "1"])
  wait_unlocked()
  wait_hits(api, "walrus", ["fresh.md"], 100)
  // Successful searches can overlap a reconciliation that still owns the lock.
  wait_unlocked()
  let assert Ok(redis.Bulk(published)) =
    redis.command(idx.client, ["GET", cursor])
  let assert Error(reconcile.Failed(
    "pinned publication is older than the active workspace",
  )) = reconcile.run_sync(idx, old)
  assert redis.command(idx.client, ["GET", cursor]) == Ok(redis.Bulk(published))
  wait_hits(api, "walrus", ["fresh.md"], 100)
  wait_unlocked()
  redis_mock.flush(mock)
  wait_hits(api, "walrus", ["fresh.md"], 100)
  wait_unlocked()
  let mcp = api.mcp("index_rebuild", [])
  assert string.contains(mcp, "reindexed")
  let assert Ok(redis.Simple("OK")) =
    redis.command(idx.client, ["SET", lock, "someone", "NX", "EX", "60"])
  let #(status, answer) = api.rest(Get, "/search?q=walrus", None)
  assert status == 200 && paths(answer, "hits") == ["fresh.md"]
  let #(status, _) = api.rest(Post, "/index/rebuild", None)
  assert status == 409
  let assert Ok(_) = redis.command(idx.client, ["DEL", lock])
  Nil
}

pub fn only_the_published_asset_references_authorize_deletion_test() {
  let api = setup(None)
  let hash =
    support.publish_asset(
      api.caller,
      api.ws_id,
      "png",
      media_fixtures.decode(media_fixtures.png_37x21),
    )
  create(api, api.ws_id, "", "Pic", "![](" <> asset.path_of(hash, "png") <> ")")
  let current = view(api, api.ws_id)
  let assert model.Rejected(_) =
    push(api, api.ws_id, current, model.RemoveAsset(hash, "png", False))
  move_to_root(api, "pic.md", "moved.md")
  let current = view(api, api.ws_id)
  let assert model.Rejected(_) =
    push(api, api.ws_id, current, model.RemoveAsset(hash, "png", False))
  let current = view(api, api.ws_id)
  let assert Ok(object) = state.at_path(current, "moved.md")
  let command =
    model.Write(
      model.Target(object.id, object.generation),
      object.content_rev,
      model.Inline(<<"No picture">>),
      model.Audience(state.members_rev(current), object.share_rev),
    )
  let assert model.Accepted(_) = push(api, api.ws_id, current, command)
  let current = view(api, api.ws_id)
  let assert model.Accepted(_) =
    push(api, api.ws_id, current, model.RemoveAsset(hash, "png", False))
  Nil
}

pub fn index_words_are_capped_test() {
  assert tokenize.cap_words("ab cd ef", 5) == "ab cd"
  assert tokenize.cap_words("ab cd ef", 4) == "ab"
  assert tokenize.cap_words("abcdef", 3) == ""
  // 200 KiB of Chinese becomes at most 128 KiB of words.
  let content = string.repeat("纸与字的故事", 12_000)
  let commands =
    index.put_commands(
      "ws_A",
      service.Doc(
        path: "big.md",
        content:,
        rev: "r",
        size: 1,
        mtime_ms: 1,
        title: "Big",
        font: None,
        tags: [],
        assets: [],
      ),
    )
  let assert [["HSET", _, ..fields], ..] = commands
  let assert Ok(body) = field_of(fields, "search_body")
  assert bit_array.byte_size(<<body:utf8>>) <= index.body_words_bytes
}

fn field_of(fields: List(String), name: String) -> Result(String, Nil) {
  case fields {
    [n, v, ..] if n == name -> Ok(v)
    [_, _, ..rest] -> field_of(rest, name)
    _ -> Error(Nil)
  }
}

pub fn deleted_workspaces_leave_redis_test() {
  use api <- with_redis("redisearch")
  let assert Some(mock) = api.mock
  let assert Some(idx) = api.index
  seed(api)
  wait_ready(api, api.ws_id)
  wait_ready(api, api.other_ws)
  let mine = fn() {
    redis_mock.keys(mock) |> list.filter(string.contains(_, api.ws_id))
  }
  assert mine() != []
  let current = view(api, api.ws_id)
  let guard =
    json.object([
      #("idempotency_key", json.string("remove-index-fixture")),
      #("cursor", head.cursor_json(state.cursor(current))),
      #("if_revision", json.int(state.revision(current))),
    ])
  let #(status, _) = api.rest(Delete, "", Some(json.object([#("sync", guard)])))
  assert status == 200
  wait_until(fn() { mine() == [] }, 100)
  let assert Ok(redis.Array(left)) =
    redis.command(idx.client, ["SMEMBERS", index.workspaces_key])
  assert !list.contains(left, redis.Bulk(api.ws_id))
  assert list.contains(left, redis.Bulk(api.other_ws))
}

pub fn sync_push_removal_purges_its_redis_index_test() {
  use api <- with_redis("redisearch")
  let assert Some(mock) = api.mock
  seed(api)
  wait_ready(api, api.ws_id)
  let keys = fn() {
    redis_mock.keys(mock) |> list.filter(string.contains(_, api.ws_id))
  }
  assert keys() != []
  let current = view(api, api.ws_id)
  let operations = [
    model.Operation(
      "remove-fixture",
      [],
      model.RemoveWorkspace(state.revision(current)),
    ),
  ]
  let body =
    json.object([
      #("replica_id", json.string("remove-fixture")),
      #("batch_id", json.int(1)),
      #("digest", json.string(digest.digest(operations))),
      #("cursor", head.cursor_json(state.cursor(current))),
      #(
        "operations",
        json.preprocessed_array([
          json.preprocessed_array([
            json.string("remove-fixture"),
            json.preprocessed_array([]),
            json.preprocessed_array([
              json.string("workspace.remove"),
              json.int(state.revision(current)),
            ]),
          ]),
        ]),
      ),
    ])
  let #(status, answer) = api.rest(Post, "/sync/push", Some(body))
  assert status == 200 && string.contains(answer, "\"status\":\"committed\"")
  wait_until(fn() { keys() == [] }, 100)
}

// --- a real Redis ------------------------------------------------------------

const real_redis = "KOZO_TEST_REDIS_URL"

/// CI's: a real Redis with full-text search is there, never skipped.
fn real_redis_required() -> Bool {
  envoy.get("KOZO_TEST_REDIS_REQUIRED") == Ok("1")
  || envoy.get("GITHUB_ACTIONS") == Ok("true")
}

/// `run` with a client of the real Redis `KOZO_TEST_REDIS_URL` names, or a
/// line saying the test was skipped.
fn with_real_redis(name: String, run: fn(redis.Client) -> Nil) -> Nil {
  case envoy.get(real_redis) {
    Error(_) -> {
      assert !real_redis_required()
        as "a real Redis is required here (CI) but KOZO_TEST_REDIS_URL is not set"
      io.println_error(
        "skipped " <> name <> ": no " <> real_redis <> " (a real Redis)",
      )
    }
    Ok(url) -> {
      let assert Ok(settings) = redis.parse_url(url)
      let assert Ok(client) = redis.start(settings)
      wait_until(
        fn() { redis.command(client, ["PING"]) == Ok(redis.Simple("PONG")) },
        300,
      )
      run(client)
      redis.stop(client)
    }
  }
}

/// Every Lua script Kozo sends, run by Redis itself: each answer and what it
/// leaves behind, one by one.
pub fn real_redis_runs_the_production_scripts_test() {
  use client <- with_real_redis("real_redis_runs_the_production_scripts_test")
  let p = "kozo:test:" <> support.unique() <> ":"
  let do = fn(args) {
    let assert Ok(reply) = redis.command(client, args)
    reply
  }
  let eval = fn(script, keys, args) {
    do(
      ["EVAL", script, int.to_string(list.length(keys)), ..keys]
      |> list.append(args),
    )
  }
  let lock = p <> "lock"

  // unlock and renew: only with the lock's own token.
  let _ = do(["SET", lock, "tok", "EX", "10"])
  assert eval(reconcile.renew_script, [lock], ["other", "300"])
    == redis.Integer(0)
  assert eval(reconcile.renew_script, [lock], ["tok", "300"])
    == redis.Integer(1)
  let assert redis.Integer(ttl) = do(["TTL", lock])
  assert ttl > 10
  assert eval(reconcile.unlock_script, [lock], ["other"]) == redis.Integer(0)
  assert do(["GET", lock]) == redis.Bulk("tok")
  assert eval(reconcile.unlock_script, [lock], ["tok"]) == redis.Integer(1)
  assert do(["GET", lock]) == redis.Null

  let assert redis.Integer(_) = do(["DEL", lock])
  Nil
}

/// The client never shows its password and survives garbage.
pub fn the_client_keeps_secrets_and_survives_garbage_test() {
  use api <- with_redis("redisearch")
  let assert Some(mock) = api.mock
  let assert Some(idx) = api.index
  seed(api)
  wait_ready(api, api.ws_id)
  assert !string.contains(status_text(idx.client), "s3cret")
  // A reply that is not RESP: the connection is dropped, not the process
  // (which, linked to its starter, would take the test down).
  redis_mock.set_fault(mock, "garbage")
  let assert Error(_) = redis.command(idx.client, ["PING"])
  redis_mock.set_fault(mock, "none")
  wait_connected(api)
}

@external(erlang, "kozo_index_test_ffi", "status_text")
fn status_text(client: redis.Client) -> String

fn wait_connected(api: Api) -> Nil {
  let assert Some(idx) = api.index
  wait_until(
    fn() { redis.command(idx.client, ["PING"]) == Ok(redis.Simple("PONG")) },
    300,
  )
}

fn wait_hits(api: Api, q: String, want: List(String), tries: Int) -> Nil {
  let #(status, answer) = api.rest(Get, "/search?q=" <> q, None)
  case status == 200 && paths(answer, "hits") == want, tries {
    True, _ -> Nil
    False, 0 ->
      panic as {
        "search for "
        <> q
        <> " never found "
        <> string.inspect(want)
        <> ": "
        <> answer
      }
    False, _ -> {
      process.sleep(20)
      wait_hits(api, q, want, tries - 1)
    }
  }
}

fn wait_until(ok: fn() -> Bool, tries: Int) -> Nil {
  case ok(), tries {
    True, _ -> Nil
    False, 0 -> panic as "timed out"
    False, _ -> {
      process.sleep(20)
      wait_until(ok, tries - 1)
    }
  }
}

// --- connections that close when idle (the Workers transport's way) ---------

@external(erlang, "kozo_redis_idle_test_ffi", "closes_when_idle")
fn closes_when_idle(port: Int) -> #(Bool, Bool)

@external(erlang, "kozo_redis_idle_test_ffi", "reconnects_only_on_demand")
fn reconnects_only_on_demand() -> #(Bool, Bool)

/// A connection made and never used stays open for `idle_ms` from when it
/// was made, then is closed.
pub fn an_unused_connection_closes_when_idle_test() {
  use _ <- with_real_redis("an_unused_connection_closes_when_idle_test")
  let mock = redis_mock.start("plain", None)
  let #(open_before, closed_after) = closes_when_idle(redis_mock.port(mock))
  redis_mock.stop(mock)
  assert open_before
  assert closed_after
}

/// With such a transport nothing connects in the background while Redis is
/// away: only a command, once the backoff has passed, tries again.
pub fn an_idle_transport_reconnects_only_on_demand_test() {
  let #(quiet, again) = reconnects_only_on_demand()
  assert quiet
  assert again
}

pub fn rebuilding_skips_docs_above_the_current_text_limit_test() {
  use api <- with_redis("redisearch")
  let assert Some(idx) = api.index
  let ws = api.ws_id
  create(api, ws, "", "Small", "ok")
  create(api, ws, "", "Large", string.repeat("x", 100))
  let pinned = view(api, ws)
  let assert Ok(_) = reconcile.run_sync(idx, pinned)
  let path = fn(name) {
    redis.command(idx.client, ["HGET", index.doc_key(ws, name), "path"])
  }
  assert path("large.md") == Ok(redis.Bulk("large.md"))
  let limit = service.max_doc_bytes()
  service.set_max_doc_bytes(32)
  let rebuilt = reconcile.run_sync(idx, pinned)
  service.set_max_doc_bytes(limit)
  let assert Ok(_) = rebuilt
  assert path("large.md") == Ok(redis.Null)
  assert path("small.md") == Ok(redis.Bulk("small.md"))
  assert sync_index.query(idx, pinned, fn() { Ok(Nil) }) == Ok(Nil)
}

/// A workspace purge can return more keys than the handshake parser accepts.
pub fn large_redis_array_test() {
  let entries = string.repeat("$1\r\nx\r\n", 16_385)
  let assert #(Ok(redis.Array(items)), "+OK\r\n") =
    parse(<<"*16385\r\n", entries:utf8, "+OK\r\n">>)
  assert list.length(items) == 16_385
}
