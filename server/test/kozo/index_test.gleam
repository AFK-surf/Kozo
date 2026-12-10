//// The optional Redis index (`kozo/index`): the tokenizer, the RESP client,
//// both full-text dialects end to end through REST and MCP against the
//// loopback RESP2 server (`redis_mock`), with the storage counted so that
//// no request scans it, and the storage staying the source of truth when
//// Redis is down, failing, stalled or flushed.  With `KOZO_TEST_REDIS_URL`
//// set (CI's server lane), the production Lua scripts and the main path also
//// run on that real Redis; without it those tests say they were skipped,
//// unless `KOZO_TEST_REDIS_REQUIRED=1` (CI): then they fail, and the real
//// Redis must have full-text search.

import envoy
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{type Method, Delete, Get, Post, Put}
import gleam/http/request
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import kozo/app
import kozo/auth/context
import kozo/auth/session
import kozo/config
import kozo/doc/service
import kozo/http/router
import kozo/index/index.{type Index}
import kozo/index/reconcile
import kozo/index/redis
import kozo/index/tokenize
import kozo/redis_mock.{type Mock}
import kozo/sim as simulate
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/support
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
    /// Every directory listed and every `.md` read under a workspace.
    lists: Subject(String),
    reads: Subject(String),
    index: Option(Index),
    mock: Option(Mock),
    /// The owner's web access token.
    access: String,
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
      let #(mock, url) = case m {
        "real" -> {
          let assert Ok(url) = envoy.get(real_redis)
          #(None, url)
        }
        _ -> {
          // A password of its own: a client another test left behind cannot
          // talk to this test's server, even on the same port.
          let password = "s3cret-" <> support.unique()
          let mock = redis_mock.start(m, Some(password))
          #(
            Some(mock),
            "redis://default:"
              <> password
              <> "@127.0.0.1:"
              <> int.to_string(redis_mock.port(mock))
              <> "/2",
          )
        }
      }
      let cfg =
        config.Config(
          ..config.load(),
          redis_url: Some(url),
          redis_reconcile_seconds: 0,
        )
      let assert Ok(Some(r)) = app.start_redis(cfg, root, services.control)
      #(mock, Some(r.index))
    }
  }
  let services = context.Services(..services, index: idx)
  let lin = support.sign_in(services, 1, "lin")
  let assert Ok(ws) = workspace.create(support.ctx(services, lin), "Index")
  let assert Ok(other) = workspace.create(support.ctx(services, lin), "Other")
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
    root: base,
    lists:,
    reads:,
    index: idx,
    mock:,
    access: lin.access,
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

fn create(api: Api, ws: String, folder: String, title: String, body: String) {
  let #(status, answer) =
    api.rest_in(
      ws,
      Post,
      "/docs",
      Some(
        json.object([
          #("folder", json.string(folder)),
          #("title", json.string(title)),
          #("content", json.string(body)),
        ]),
      ),
    )
  assert status == 200 || status == 201
  answer
}

/// Until the workspace's index is built (a build starts on first use) and
/// no build holds its lock: a request that found it not ready just before
/// may start one more, which finds it ready and lets go.
fn wait_ready(api: Api, ws: String) -> Nil {
  let assert Some(idx) = api.index
  wait_ready_for(idx, api, ws, 300)
}

fn wait_ready_for(idx: Index, api: Api, ws: String, tries: Int) -> Nil {
  // Asking starts the build.
  let _ = api.rest_in(ws, Get, "/search?q=x", None)
  case index.ready(idx, ws), tries {
    Ok(True), _ ->
      wait_until(
        fn() {
          redis.command(idx.client, ["GET", index.lock_key(ws)])
          == Ok(redis.Null)
        },
        300,
      )
    _, 0 -> panic as "the index never became ready"
    _, _ -> {
      process.sleep(20)
      wait_ready_for(idx, api, ws, tries - 1)
    }
  }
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

pub fn without_redis_search_is_503_and_scans_nothing_test() {
  let api = setup(None)
  seed(api)
  let _ = scans(api)
  let #(status, answer) = api.rest(Get, "/search?q=quick", None)
  assert status == 503
  assert code(answer) == "search_unavailable"
  assert string.contains(answer, "Full-text search requires KOZO_REDIS_URL")
  // The whole tree is not walked either.
  let #(status, answer) = api.rest(Get, "/docs", None)
  assert status == 503 && code(answer) == "search_unavailable"
  let #(status, _) = api.rest(Get, "/docs?recursive=true&limit=10", None)
  assert status == 503
  assert scans(api) == #([], [])
  // One folder at a time still works, from one listing.
  let #(status, answer) =
    api.rest(Get, "/docs?folder=notes&recursive=false", None)
  assert status == 200
  assert paths(answer, "docs") == ["notes/纸与墨.md"]
  let #(lists, reads) = scans(api)
  assert lists == ["workspaces/" <> api.ws_id <> "/notes"] && reads == []
  // An asset's users come from the index: only `force` deletes without it.
  let #(status, _) = api.rest(Post, "/index/rebuild", None)
  assert status == 503
  let mcp = api.mcp("doc_search", [#("q", json.string("quick"))])
  assert string.contains(mcp, "search_unavailable")
}

pub fn upstash_search_and_listing_test() {
  search_and_listing("upstash", "SEARCH.QUERY")
}

pub fn redisearch_search_and_listing_test() {
  search_and_listing("redisearch", "FT.SEARCH")
}

fn search_and_listing(mode: String, query_command: String) {
  let api = setup(Some(mode))
  let assert Some(mock) = api.mock
  seed(api)
  // The first use builds the index in the background: 503 meanwhile.
  let #(status, answer) = api.rest(Get, "/search?q=quick", None)
  assert status == 503 || status == 200
  assert status == 200 || code(answer) == "index_building"
  wait_ready(api, api.ws_id)
  wait_ready(api, api.other_ws)
  let _ = scans(api)
  // CJK by pairs: the offsets are byte offsets into the file.
  let #(status, answer) = api.rest(Get, "/search?q=纸与字", None)
  assert status == 200
  assert paths(answer, "hits") == ["notes/纸与墨.md"]
  assert string.contains(answer, "\"folder\":\"notes\"")
  assert string.contains(answer, "\"count\":1")
  let at = bit_array.byte_size(<<"# 纸与墨\n\n晨间写作。":utf8>>)
  assert string.contains(answer, "\"offsets\":[" <> int.to_string(at) <> "]")
  assert string.contains(answer, "\"snippet_offset\":")
  // Titles first; case does not matter; every word must be there.
  let #(_, answer) = api.rest(Get, "/search?q=QUICK", None)
  assert paths(answer, "hits")
    == ["quick-brown-fox.md", "notes/daily/monday.md"]
  assert string.contains(answer, "\"title_match\":true")
  let #(_, answer) = api.rest(Get, "/search?q=quick%20brown", None)
  assert paths(answer, "hits") == ["quick-brown-fox.md"]
  let #(_, answer) = api.rest(Get, "/search?q=elsewhere", None)
  assert paths(answer, "hits") == []
  // Only one folder (and below).
  let #(_, answer) = api.rest(Get, "/search?q=quick&folder=notes", None)
  assert paths(answer, "hits") == ["notes/daily/monday.md"]
  // Nothing a query holds is syntax, and nothing leaks across workspaces.
  let #(status, answer) =
    api.rest(Get, "/search?q=%22%7D%20%40ws%3A%7B*%7D%20%7C%20-x", None)
  assert status == 200 && paths(answer, "hits") == []
  let #(status, _) = api.rest(Get, "/search?q=%20", None)
  assert status == 400
  // MCP answers what REST does.
  let mcp = api.mcp("doc_search", [#("q", json.string("纸与字"))])
  assert string.contains(mcp, "notes/纸与墨.md")
  assert !string.contains(mcp, "elsewhere")
  // A page of a folder from Redis: real titles, nothing listed or read.
  let #(status, answer) =
    api.rest(Get, "/docs?folder=notes&recursive=false&limit=1", None)
  assert status == 200
  assert string.contains(
    answer,
    "\"folders\":[{\"path\":\"notes/daily\",\"name\":\"daily\"}]",
  )
  assert paths(answer, "docs") == []
  assert string.contains(answer, "\"has_more\":true")
  let #(_, answer) =
    api.rest(
      Get,
      "/docs?folder=notes&recursive=false&limit=1&cursor=f%3Anotes%2Fdaily",
      None,
    )
  assert paths(answer, "docs") == ["notes/纸与墨.md"]
  assert string.contains(answer, "\"has_more\":false")
  let #(_, answer) =
    api.rest(Get, "/docs?folder=notes/daily&recursive=false", None)
  assert string.contains(answer, "\"title\":\"Real Monday\"")
  assert string.contains(answer, "\"tags\":[\"day\",\"周一\"]")
  // The whole tree, a page at a time.
  let #(_, answer) = api.rest(Get, "/docs?limit=2", None)
  assert paths(answer, "docs") == []
  let #(_, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert paths(answer, "docs")
    == ["notes/daily/monday.md", "notes/纸与墨.md", "quick-brown-fox.md"]
  let #(_, answer) =
    api.rest(Get, "/docs?folder=notes&recursive=true&limit=10", None)
  assert paths(answer, "docs") == ["notes/daily/monday.md", "notes/纸与墨.md"]
  assert scans(api) == #([], [])
  // Changes reach the index: write, move, delete, folders.
  let #(status, _) =
    api.rest(
      Put,
      "/doc",
      Some(
        json.object([
          #("path", json.string("notes/fresh.md")),
          #("content", json.string("# Fresh\n\nzebra crossing\n")),
        ]),
      ),
    )
  assert status == 200 || status == 201
  let #(_, answer) = api.rest(Get, "/search?q=zebra", None)
  assert paths(answer, "hits") == ["notes/fresh.md"]
  let #(status, _) =
    api.rest(
      Post,
      "/folders/move",
      Some(
        json.object([
          #("from", json.string("notes")),
          #("to", json.string("archive")),
        ]),
      ),
    )
  assert status == 200
  let #(_, answer) = api.rest(Get, "/search?q=zebra", None)
  assert paths(answer, "hits") == ["archive/fresh.md"]
  let #(_, answer) = api.rest(Get, "/docs?recursive=false", None)
  assert string.contains(
    answer,
    "\"folders\":[{\"path\":\"archive\",\"name\":\"archive\"}]",
  )
  let #(status, _) = api.rest(Delete, "/doc?path=archive/fresh.md", None)
  assert status == 200
  let #(_, answer) = api.rest(Get, "/search?q=zebra", None)
  assert paths(answer, "hits") == []
  let #(status, _) =
    api.rest(Delete, "/folders?path=archive&recursive=true", None)
  assert status == 200
  let #(_, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert paths(answer, "docs") == ["quick-brown-fox.md"]
  // The dialect was found by asking.
  let sent = redis_mock.commands(mock)
  assert list.contains(sent, query_command)
  // Signed in (the server refuses anything else before AUTH), database 2.
  assert list.contains(sent, "SELECT")
  stop(api)
}

pub fn redis_without_search_still_lists_test() {
  let api = setup(Some("plain"))
  seed(api)
  wait_ready(api, api.ws_id)
  let _ = scans(api)
  let #(status, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert status == 200 && list.length(paths(answer, "docs")) == 3
  let #(status, answer) = api.rest(Get, "/search?q=quick", None)
  assert status == 503 && code(answer) == "search_unavailable"
  assert scans(api) == #([], [])
  stop(api)
}

pub fn writes_never_depend_on_redis_test() {
  let api = setup(Some("redisearch"))
  let assert Some(mock) = api.mock
  seed(api)
  wait_ready(api, api.ws_id)
  // Down: every change still lands in the storage.
  redis_mock.set_fault(mock, "down")
  process.sleep(50)
  let _ = create(api, api.ws_id, "", "While Down", "walrus\n")
  let #(status, _) =
    api.rest(
      Post,
      "/folders",
      Some(json.object([#("path", json.string("offline"))])),
    )
  assert status == 200 || status == 201
  let #(status, _) =
    api.rest(
      Post,
      "/folders/move",
      Some(
        json.object([
          #("from", json.string("offline")),
          #("to", json.string("gone")),
        ]),
      ),
    )
  assert status == 200
  let #(status, _) = api.rest(Delete, "/folders?path=gone", None)
  assert status == 200
  let assert Ok(_) =
    api.root.stat("workspaces/" <> api.ws_id <> "/while-down.md")
  // Search says so; one folder falls back to its listing.
  let #(status, answer) = api.rest(Get, "/search?q=walrus", None)
  assert status == 503 && code(answer) == "search_unavailable"
  let #(status, answer) = api.rest(Get, "/docs?recursive=false", None)
  assert status == 200
  assert list.contains(paths(answer, "docs"), "while-down.md")
  // Failing and stalled: still written, and at once.
  redis_mock.set_fault(mock, "none")
  wait_connected(api)
  redis_mock.set_fault(mock, "failing")
  let _ = create(api, api.ws_id, "", "While Failing", "narwhal\n")
  redis_mock.set_fault(mock, "stalled")
  let started = now_ms()
  let _ = create(api, api.ws_id, "", "While Stalled", "okapi\n")
  assert now_ms() - started < 1000
  let assert Ok(_) =
    api.root.stat("workspaces/" <> api.ws_id <> "/while-stalled.md")
  // Back: what was lost is rebuilt from the storage.
  redis_mock.set_fault(mock, "none")
  wait_hits(api, "walrus", ["while-down.md"], 300)
  wait_hits(api, "narwhal", ["while-failing.md"], 300)
  wait_hits(api, "okapi", ["while-stalled.md"], 300)
  stop(api)
}

// --- a build and the writes around it -----------------------------------------

/// `files` running `hook` once for each token in `fire` right after a read
/// of `at` (the build has the file's bytes from before the hook).
fn on_read(files: Storage, at: String, fire: Subject(Nil), hook: fn() -> Nil) {
  let after = fn(read) {
    case process.receive(fire, 0) {
      Ok(_) -> hook()
      Error(_) -> Nil
    }
    read
  }
  port.Storage(
    ..files,
    read_all: fn(p) {
      case p == at {
        True -> after(files.read_all(p))
        False -> files.read_all(p)
      }
    },
    read_range: fn(p, offset, length) {
      case p == at {
        True -> after(files.read_range(p, offset, length))
        False -> files.read_range(p, offset, length)
      }
    },
  )
}

/// `files` running `hook` once for each token in `fire` right after the
/// workspace's top folder is listed (a build has its listing from before).
fn on_list(files: Storage, fire: Subject(Nil), hook: fn() -> Nil) {
  port.Storage(..files, list: fn(dir) {
    let listed = files.list(dir)
    case dir == "" {
      True ->
        case process.receive(fire, 0) {
          Ok(_) -> hook()
          Error(_) -> Nil
        }
      False -> Nil
    }
    listed
  })
}

type Race {
  Race(
    api: Api,
    mock: Mock,
    idx: Index,
    /// The workspace's files, and the workspace as Kozo's writes see it
    /// (indexed as they go).
    files: Storage,
    writer: service.Workspace,
    /// The workspace as a build sees it: `hook` after each read of `a.md`,
    /// as many times as `times`.
    build: fn(Int, fn() -> Nil) ->
      Result(reconcile.Outcome, reconcile.ReconcileError),
  )
}

/// An index built and ready, `a.md` changed behind it (so that a build reads
/// it again).
fn race() -> Race {
  let api = setup(Some("redisearch"))
  let assert Some(mock) = api.mock
  let assert Some(idx) = api.index
  seed(api)
  wait_ready(api, api.ws_id)
  let files = context.workspace_storage(api.root, api.ws_id)
  let assert Ok(_) = files.write_atomic("a.md", <<"old words\n":utf8>>)
  let writer =
    service.Workspace(
      ..service.workspace(api.ws_id, files, fn(_) { Nil }, fn(_) { Nil }),
      index: index.indexer(idx, api.ws_id),
    )
  let build = fn(times, hook) {
    let fire = process.new_subject()
    list.each(support.seq(1, times), fn(_) { process.send(fire, Nil) })
    let ws =
      service.workspace(
        api.ws_id,
        on_read(files, "a.md", fire, hook),
        fn(_) { Nil },
        fn(_) { Nil },
      )
    reconcile.run(idx, ws)
  }
  Race(api:, mock:, idx:, files:, writer:, build:)
}

fn rewrite(r: Race, at: String, content: String) -> String {
  let rev = case service.get(r.writer, at) {
    Ok(doc) -> Some(doc.rev)
    Error(_) -> None
  }
  let assert Ok(doc) = service.write(r.writer, at, content, rev, "lin")
  doc.rev
}

fn state_gone(r: Race) -> Bool {
  redis.command(r.idx.client, ["GET", index.state_key(r.api.ws_id)])
  == Ok(redis.Null)
}

/// An update Redis refuses while a build runs: the build does not mark the
/// index `ready` with it missing; it gives up, and the next use builds again.
pub fn an_update_refused_during_a_build_is_not_hidden_test() {
  let r = race()
  let assert Error(reconcile.Failed("superseded")) =
    r.build(1, fn() {
      redis_mock.set_fault(r.mock, "refuse:a.md")
      let _ = rewrite(r, "a.md", "aardvark\n")
      // Counted as lost, and `state` deleted.
      wait_until(fn() { state_gone(r) }, 300)
      redis_mock.set_fault(r.mock, "none")
    })
  wait_hits(r.api, "aardvark", ["a.md"], 300)
  stop(r.api)
}

/// The connection drops between two of a build's round trips and is back
/// before the next: the build never sees it, but updates were lost while it
/// was away.
pub fn an_update_lost_with_the_connection_during_a_build_is_not_hidden_test() {
  let r = race()
  let assert Error(reconcile.Failed("superseded")) =
    r.build(1, fn() {
      redis_mock.set_fault(r.mock, "down")
      wait_until(
        fn() {
          redis.command(r.idx.client, ["PING"]) != Ok(redis.Simple("PONG"))
        },
        300,
      )
      let _ = rewrite(r, "bobcat.md", "bobcat\n")
      redis_mock.set_fault(r.mock, "none")
      wait_connected(r.api)
      wait_until(fn() { state_gone(r) }, 300)
    })
  wait_hits(r.api, "bobcat", ["bobcat.md"], 300)
  stop(r.api)
}

/// A write that reaches the index after a build read the file, before the
/// build writes what it read: the newer one stays, even when it is as long
/// as the older text (and, on a storage counting seconds, as old).
pub fn a_build_does_not_write_over_a_newer_update_test() {
  let r = race()
  let assert Ok(_) =
    r.build(1, fn() {
      let rev = rewrite(r, "a.md", "zebra one\n")
      wait_until(
        fn() {
          redis.command(r.idx.client, [
            "HGET",
            index.doc_key(r.api.ws_id, "a.md"),
            "rev",
          ])
          == Ok(redis.Bulk(rev))
        },
        300,
      )
    })
  wait_hits(r.api, "zebra", ["a.md"], 300)
  // Changed behind Kozo's back, so the next build reads it; the write that
  // beats it is as long as what it read (and may be as old, to the second):
  // still the newer one stays.
  let assert Ok(_) = r.files.write_atomic("a.md", <<"zebra 1111\n":utf8>>)
  let assert Ok(_) =
    r.build(1, fn() {
      let rev = rewrite(r, "a.md", "zebra 2222\n")
      wait_until(
        fn() {
          redis.command(r.idx.client, [
            "HGET",
            index.doc_key(r.api.ws_id, "a.md"),
            "rev",
          ])
          == Ok(redis.Bulk(rev))
        },
        300,
      )
    })
  let assert Ok(doc) = service.get(r.writer, "a.md")
  let assert Ok(redis.Bulk(indexed)) =
    redis.command(r.idx.client, [
      "HGET",
      index.doc_key(r.api.ws_id, "a.md"),
      "rev",
    ])
  assert indexed == doc.rev
  stop(r.api)
}

/// A document gone from the storage (behind Kozo's back) and written again,
/// word for word, after a build listed the storage: the build, which saw
/// it gone, does not drop it (its text, `rev`, is the same as before; its
/// `stamp` is not).
pub fn a_build_does_not_drop_a_document_restored_meanwhile_test() {
  let r = race()
  let _ = rewrite(r, "a.md", "kept as it was\n")
  wait_hits(r.api, "kept", ["a.md"], 300)
  let assert Ok(_) = r.files.delete("a.md")
  let fire = process.new_subject()
  process.send(fire, Nil)
  let ws =
    service.workspace(
      r.api.ws_id,
      on_list(r.files, fire, fn() {
        let stamp = fn() {
          redis.command(r.idx.client, [
            "HGET",
            index.doc_key(r.api.ws_id, "a.md"),
            "stamp",
          ])
        }
        let before = stamp()
        let _ = rewrite(r, "a.md", "kept as it was\n")
        wait_until(fn() { stamp() != before }, 300)
      }),
      fn(_) { Nil },
      fn(_) { Nil },
    )
  let assert Ok(_) = reconcile.run(r.idx, ws)
  let #(status, answer) = r.api.rest(Get, "/search?q=kept", None)
  assert status == 200 && paths(answer, "hits") == ["a.md"]
  stop(r.api)
}

/// A document whose hash is in the index but whose path is not in its sets
/// (its write cut off after the `HSET`, or a set lost) and whose file
/// changed since: a build takes over the hash it finds, and indexes the file.
pub fn a_build_takes_over_a_hash_its_sets_do_not_list_test() {
  let r = race()
  let assert Ok(_) =
    redis.command(r.idx.client, [
      "HSET",
      index.doc_key(r.api.ws_id, "orphan.md"),
      "ws",
      r.api.ws_id,
      "path",
      "orphan.md",
      "folder",
      "",
      "title",
      "orphan",
      "search_title",
      "orphan",
      "search_body",
      "stale",
      "rev",
      "0",
      "size",
      "1",
      "updated_at",
      "1",
      "stamp",
      "an-old-write",
    ])
  let assert Ok(_) = r.files.write_atomic("orphan.md", <<"fresh\n":utf8>>)
  let assert Ok(_) =
    reconcile.run(
      r.idx,
      service.workspace(r.api.ws_id, r.files, fn(_) { Nil }, fn(_) { Nil }),
    )
  let #(_, answer) = r.api.rest(Get, "/search?q=fresh", None)
  assert paths(answer, "hits") == ["orphan.md"]
  stop(r.api)
}

/// The same, as it happens: a write cut off after its `HSET`, then a later
/// one lost with the connection; the rebuild indexes the later text.
pub fn a_write_cut_off_midway_is_rebuilt_test() {
  let r = race()
  redis_mock.set_fault(r.mock, "cut_after:HSET")
  let _ = rewrite(r, "cut.md", "first\n")
  wait_until(fn() { redis_mock.fault(r.mock) == "none" }, 300)
  wait_connected(r.api)
  redis_mock.set_fault(r.mock, "down")
  wait_until(
    fn() { redis.command(r.idx.client, ["PING"]) != Ok(redis.Simple("PONG")) },
    300,
  )
  let _ = rewrite(r, "cut.md", "second\n")
  redis_mock.set_fault(r.mock, "none")
  wait_connected(r.api)
  wait_hits(r.api, "second", ["cut.md"], 300)
  stop(r.api)
}

pub fn flushdb_rebuild_and_orphans_test() {
  let api = setup(Some("upstash"))
  let assert Some(mock) = api.mock
  seed(api)
  wait_ready(api, api.ws_id)
  // FLUSHDB: rebuilt on next use, full-text index included.
  redis_mock.flush(mock)
  let #(status, answer) = api.rest(Get, "/search?q=quick", None)
  assert status == 503 && code(answer) == "index_building"
  wait_hits(api, "quick", ["quick-brown-fox.md", "notes/daily/monday.md"], 300)
  // A file removed behind Kozo's back is a ghost until reconciled.
  let assert Ok(_) =
    api.root.delete("workspaces/" <> api.ws_id <> "/quick-brown-fox.md")
  let assert Ok(_) =
    api.root.write_atomic("workspaces/" <> api.ws_id <> "/rsynced.md", <<
      "# Rsynced\n\nquick arrival\n",
    >>)
  let #(_, answer) = api.rest(Get, "/search?q=quick", None)
  assert list.contains(paths(answer, "hits"), "quick-brown-fox.md")
  let #(status, answer) = api.rest(Post, "/index/rebuild", None)
  assert status == 200
  assert string.contains(answer, "\"removed\":1")
  assert string.contains(answer, "\"reindexed\":1")
  assert string.contains(answer, "\"docs\":3")
  let #(_, answer) = api.rest(Get, "/search?q=quick", None)
  assert paths(answer, "hits") == ["notes/daily/monday.md", "rsynced.md"]
  let #(_, answer) = api.rest(Get, "/docs?recursive=false", None)
  assert paths(answer, "docs") == ["rsynced.md"]
  // Reconciling again reads nothing that did not change.
  let _ = scans(api)
  let #(_, answer) = api.rest(Post, "/index/rebuild", None)
  assert string.contains(answer, "\"reindexed\":0")
  assert string.contains(answer, "\"removed\":0")
  assert scans(api).1 == []
  // Over MCP too.
  let mcp = api.mcp("index_rebuild", [])
  assert string.contains(mcp, "reindexed")
  // One rebuild at a time per workspace.
  let assert Some(idx) = api.index
  let lock = index.lock_key(api.ws_id)
  let assert Ok(_) =
    redis.command(idx.client, ["SET", lock, "someone", "NX", "EX", "60"])
  let #(status, _) = api.rest(Post, "/index/rebuild", None)
  assert status == 409
  let assert Ok(_) = redis.command(idx.client, ["DEL", lock])
  stop(api)
}

pub fn assets_in_use_come_from_the_index_test() {
  let api = setup(Some("redisearch"))
  let hash = "ab" <> string.repeat("0", 62)
  let assert Ok(_) =
    api.root.mkdir_p("workspaces/" <> api.ws_id <> "/assets/ab")
  let assert Ok(_) =
    api.root.write_atomic(
      "workspaces/" <> api.ws_id <> "/assets/ab/" <> hash <> ".png",
      <<"png">>,
    )
  let _ =
    create(api, api.ws_id, "", "Pic", "![](assets/ab/" <> hash <> ".png)\n")
  wait_ready(api, api.ws_id)
  let #(status, answer) = api.rest(Delete, "/assets/" <> hash, None)
  assert status == 409
  assert string.contains(answer, "\"paths\":[\"pic.md\"]")
  // The set follows the document: moved, then no longer mentioning it.
  let #(status, _) =
    api.rest(
      Post,
      "/doc/move",
      Some(
        json.object([
          #("from", json.string("pic.md")),
          #("to", json.string("pics/")),
        ]),
      ),
    )
  assert status == 200
  let #(status, answer) = api.rest(Delete, "/assets/" <> hash, None)
  assert status == 409
  assert string.contains(answer, "\"paths\":[\"pics/pic.md\"]")
  let #(status, _) =
    api.rest(
      Post,
      "/doc/edit",
      Some(
        json.object([
          #("path", json.string("pics/pic.md")),
          #(
            "edits",
            json.preprocessed_array([
              json.object([
                #("old_text", json.string("![](assets/ab/" <> hash <> ".png)")),
                #("new_text", json.string("no picture")),
              ]),
            ]),
          ),
        ]),
      ),
    )
  assert status == 200
  let #(status, _) = api.rest(Delete, "/assets/" <> hash, None)
  assert status == 200
  stop(api)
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
  let assert [_, ["HSET", _, ..fields], ..] = commands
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

/// A document created while the storage is being listed is not a ghost; one
/// deleted between the listing and its read is dropped, never indexed empty.
pub fn reconcile_races_with_writes_test() {
  let api = setup(Some("redisearch"))
  let assert Some(idx) = api.index
  seed(api)
  wait_ready(api, api.ws_id)
  let files = context.workspace_storage(api.root, api.ws_id)
  let plain = service.workspace(api.ws_id, files, fn(_) { Nil }, fn(_) { Nil })
  // Not indexed yet: the rebuild will read it, and it vanishes right then.
  let assert Ok(_) = files.write_atomic("vanish.md", <<"# Vanish\n":utf8>>)
  let once = process.new_subject()
  process.send(once, Nil)
  let racing =
    service.Workspace(
      ..plain,
      storage: port.Storage(
        ..files,
        list: fn(dir) {
          let listed = files.list(dir)
          case dir, process.receive(once, 0) {
            "", Ok(_) -> {
              // A request creates a document right after the root was listed.
              let assert Ok(_) =
                files.write_atomic("late.md", <<"# Late\n\nlatecomer\n":utf8>>)
              let assert Ok(doc) = service.get(plain, "late.md")
              index.indexer(idx, api.ws_id).put(doc)
              process.sleep(50)
              Nil
            }
            _, _ -> Nil
          }
          listed
        },
        read_all: fn(at) {
          case at {
            "vanish.md" -> {
              let _ = files.delete(at)
              Error(port.NotFound)
            }
            _ -> files.read_all(at)
          }
        },
      ),
    )
  let assert Ok(outcome) = reconcile.run(idx, racing)
  assert outcome.removed == 0
  wait_hits(api, "latecomer", ["late.md"], 50)
  let assert Ok(redis.Array([])) =
    redis.command(idx.client, ["HGETALL", index.doc_key(api.ws_id, "vanish.md")])
  let #(_, answer) = api.rest(Get, "/docs?recursive=false", None)
  assert !string.contains(answer, "vanish.md")
  assert string.contains(answer, "late.md")
  stop(api)
}

pub fn one_refused_document_does_not_stop_the_rest_test() {
  let api = setup(Some("upstash"))
  let assert Some(mock) = api.mock
  seed(api)
  wait_ready(api, api.ws_id)
  let files = context.workspace_storage(api.root, api.ws_id)
  let assert Ok(_) = files.write_atomic("bad.md", <<"# Bad\n\nunlucky\n":utf8>>)
  let assert Ok(_) = files.write_atomic("good.md", <<"# Good\n\nlucky\n":utf8>>)
  redis_mock.set_fault(mock, "refuse:bad.md")
  let #(status, answer) = api.rest(Post, "/index/rebuild", None)
  assert status == 200
  assert string.contains(answer, "\"skipped\":1")
  redis_mock.set_fault(mock, "none")
  let #(_, answer) = api.rest(Get, "/search?q=lucky", None)
  assert paths(answer, "hits") == ["good.md"]
  stop(api)
}

/// A build that cannot run is not started again by every request.
pub fn failed_builds_cool_down_test() {
  let api = setup(Some("redisearch"))
  let assert Some(idx) = api.index
  seed(api)
  let lock = index.lock_key(api.ws_id)
  let assert Ok(_) = redis.command(idx.client, ["SET", lock, "someone"])
  let #(status, _) = api.rest(Get, "/search?q=quick", None)
  assert status == 503
  process.sleep(100)
  let assert Ok(redis.Bulk("1")) =
    redis.command(idx.client, ["GET", index.cooldown_key(api.ws_id)])
  let assert Ok(_) = redis.command(idx.client, ["DEL", lock])
  // Still cooling down: no build, however many requests.
  let #(status, _) = api.rest(Get, "/search?q=quick", None)
  assert status == 503
  process.sleep(100)
  let assert Ok(False) = index.ready(idx, api.ws_id)
  let assert Ok(_) =
    redis.command(idx.client, ["DEL", index.cooldown_key(api.ws_id)])
  wait_ready(api, api.ws_id)
  // A replica that finds the workspace freshly reconciled leaves it.
  let ws =
    service.workspace(
      api.ws_id,
      context.workspace_storage(api.root, api.ws_id),
      fn(_) { Nil },
      fn(_) { Nil },
    )
  let slow = index.Index(..idx, reconcile_ms: 3_600_000)
  let assert Ok(None) = reconcile.run_periodic(slow, ws)
  stop(api)
}

/// A deleted workspace's text does not stay in Redis.
pub fn deleted_workspaces_leave_redis_test() {
  let api = setup(Some("redisearch"))
  let assert Some(mock) = api.mock
  let assert Some(idx) = api.index
  seed(api)
  let hash = "ef" <> string.repeat("2", 62)
  let _ =
    create(api, api.ws_id, "", "Pic", "![](assets/ef/" <> hash <> ".png)\n")
  wait_ready(api, api.ws_id)
  wait_ready(api, api.other_ws)
  let mine = fn() {
    redis_mock.keys(mock) |> list.filter(string.contains(_, api.ws_id))
  }
  assert mine() != []
  let req =
    simulate.request(Delete, "/api/v1/workspaces/" <> api.ws_id)
    |> request.set_header("cookie", session.access_cookie <> "=" <> api.access)
  assert router.handle(req, api.services).status == 200
  assert mine() == []
  let assert Ok(redis.Array(left)) =
    redis.command(idx.client, ["SMEMBERS", index.workspaces_key])
  assert !list.contains(left, redis.Bulk(api.ws_id))
  // The periodic pass removes a workspace that is gone however it went.
  let theirs = fn() {
    redis_mock.keys(mock) |> list.filter(string.contains(_, api.other_ws))
  }
  assert theirs() != []
  reconcile.sweep(idx, fn(_) { Error(Nil) })
  assert theirs() == []
  stop(api)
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
/// leaves behind (the mock knows them only by name).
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

  // finish: 0 without the lock, 2 when updates were lost, else all at once.
  let #(state, gen, cooldown) = #(p <> "state", p <> "gen", p <> "cooldown")
  let workspaces = p <> "workspaces"
  let keys = [lock, state, p <> "reconciled", workspaces, cooldown, gen]
  let _ = do(["SET", lock, "tok"])
  let _ = do(["SET", cooldown, "1"])
  assert eval(reconcile.finish_script, keys, ["other", "5", "ws", "0"])
    == redis.Integer(0)
  let _ = do(["SET", gen, "1"])
  assert eval(reconcile.finish_script, keys, ["tok", "5", "ws", "0"])
    == redis.Integer(2)
  assert do(["GET", state]) == redis.Null
  assert do(["GET", lock]) == redis.Bulk("tok")
  assert eval(reconcile.finish_script, keys, ["tok", "5", "ws", "1"])
    == redis.Integer(1)
  assert do(["GET", state]) == redis.Bulk("ready")
  assert do(["GET", p <> "reconciled"]) == redis.Bulk("5")
  assert do(["SISMEMBER", workspaces, "ws"]) == redis.Integer(1)
  assert do(["GET", cooldown]) == redis.Null
  assert do(["GET", lock]) == redis.Null
  // No `gen` yet reads as 0.
  let _ = do(["DEL", gen])
  let _ = do(["SET", lock, "tok"])
  assert eval(reconcile.finish_script, keys, ["tok", "6", "ws", "0"])
    == redis.Integer(1)

  // assets: a document's path moves between its assets' sets.
  let #(doc, assets, asset) = #(p <> "doc", p <> "assets", p <> "asset:")
  assert eval(index.assets_script, [doc, assets], [asset, "a.md", "h1 h2"])
    == redis.Integer(1)
  assert do(["SISMEMBER", asset <> "h1", "a.md"]) == redis.Integer(1)
  assert do(["SISMEMBER", assets, "h2"]) == redis.Integer(1)
  assert do(["HGET", doc, "assets"]) == redis.Bulk("h1 h2")
  assert eval(index.assets_script, [doc, assets], [asset, "a.md", "h2"])
    == redis.Integer(1)
  assert do(["SISMEMBER", asset <> "h1", "a.md"]) == redis.Integer(0)
  assert do(["SISMEMBER", asset <> "h2", "a.md"]) == redis.Integer(1)
  assert eval(index.assets_script, [doc, assets], [asset, "a.md", ""])
    == redis.Integer(1)
  assert do(["SISMEMBER", asset <> "h2", "a.md"]) == redis.Integer(0)
  assert do(["HEXISTS", doc, "assets"]) == redis.Integer(0)

  // reindex: only while the stamp is the one the build saw.
  let #(folder, all) = #(p <> "dir", p <> "all")
  let doc = p <> "doc2"
  let reindex = fn(seen, stamp) {
    eval(index.reindex_script, [doc, folder, all, assets], [
      asset,
      "b.md",
      seen,
      "h3",
      "stamp",
      stamp,
      "title",
      "B " <> stamp,
    ])
  }
  assert reindex("", "s1") == redis.Integer(1)
  assert do(["HGET", doc, "stamp"]) == redis.Bulk("s1")
  assert do(["HGET", doc, "title"]) == redis.Bulk("B s1")
  assert do(["ZSCORE", folder, "b.md"]) == redis.Bulk("0")
  assert do(["ZSCORE", all, "b.md"]) == redis.Bulk("0")
  assert do(["SISMEMBER", asset <> "h3", "b.md"]) == redis.Integer(1)
  // A newer write is there: the build's read leaves it.
  assert reindex("", "s9") == redis.Integer(0)
  assert reindex("s0", "s9") == redis.Integer(0)
  assert do(["HGET", doc, "stamp"]) == redis.Bulk("s1")
  assert reindex("s1", "s2") == redis.Integer(1)
  assert do(["HGET", doc, "stamp"]) == redis.Bulk("s2")
  assert do(["SISMEMBER", assets, "h3"]) == redis.Integer(1)
  // Its assets change: out of the old set, into the new one; none at all.
  let reindex_with = fn(seen, stamp, hashes) {
    eval(index.reindex_script, [doc, folder, all, assets], [
      asset, "b.md", seen, hashes, "stamp", stamp,
    ])
  }
  assert reindex_with("s2", "s3", "h4") == redis.Integer(1)
  assert do(["SISMEMBER", asset <> "h3", "b.md"]) == redis.Integer(0)
  assert do(["SISMEMBER", asset <> "h4", "b.md"]) == redis.Integer(1)
  assert do(["SISMEMBER", assets, "h4"]) == redis.Integer(1)
  assert reindex_with("s3", "s4", "") == redis.Integer(1)
  assert do(["SISMEMBER", asset <> "h4", "b.md"]) == redis.Integer(0)
  assert do(["HEXISTS", doc, "assets"]) == redis.Integer(0)
  assert reindex_with("s4", "s5", "h3") == redis.Integer(1)

  // drop-if: only while the stamp is the one the build saw.
  let drop = fn(seen) {
    eval(index.drop_if_script, [doc, folder, all], [asset, "b.md", seen])
  }
  assert drop("s1") == redis.Integer(0)
  // `''` (none seen) leaves one that has a stamp now.
  assert drop("") == redis.Integer(0)
  assert do(["EXISTS", doc]) == redis.Integer(1)
  assert drop("s5") == redis.Integer(1)
  assert do(["EXISTS", doc]) == redis.Integer(0)
  assert do(["ZSCORE", folder, "b.md"]) == redis.Null
  assert do(["ZSCORE", all, "b.md"]) == redis.Null
  assert do(["SISMEMBER", asset <> "h3", "b.md"]) == redis.Integer(0)

  // `''` for one that is not there (nor its hash): dropped from the sets.
  let _ = do(["ZADD", folder, "0", "b.md"])
  assert drop("") == redis.Integer(1)
  assert do(["ZSCORE", folder, "b.md"]) == redis.Null

  // invalidate: an update Redis refused counts in the workspace's `gen`
  // and takes its `state` away.
  let ws = "test" <> support.unique()
  let _ = do(["SET", index.state_key(ws), "ready"])
  let _ = do(["SET", p <> "string", "x"])
  redis.send(client, ws, [["HSET", p <> "string", "f", "v"]])
  wait_until(
    fn() {
      redis.command(client, ["GET", index.state_key(ws)]) == Ok(redis.Null)
      && redis.command(client, ["GET", index.gen_key(ws)])
      == Ok(redis.Bulk("1"))
    },
    300,
  )
  let _ = do(["DEL", index.gen_key(ws)])
  let assert redis.Integer(_) =
    do([
      "DEL",
      ..[
        lock,
        state,
        gen,
        cooldown,
        workspaces,
        doc,
        assets,
        folder,
        all,
        p <> "reconciled",
        p <> "string",
        asset <> "h1",
        asset <> "h2",
        asset <> "h3",
        asset <> "h4",
        p <> "doc",
      ]
    ])
  Nil
}

/// The main path on a real Redis: first build, writes, a move and a delete
/// reach the listings (and the search, when that Redis has one), and no
/// request reads the storage.
pub fn real_redis_builds_and_lists_test() {
  use _ <- with_real_redis("real_redis_builds_and_lists_test")
  let api = setup(Some("real"))
  seed(api)
  wait_ready(api, api.ws_id)
  wait_ready(api, api.other_ws)
  let _ = scans(api)
  let #(status, answer) = api.rest(Get, "/docs?recursive=true", None)
  assert status == 200
  assert paths(answer, "docs")
    == ["notes/daily/monday.md", "notes/纸与墨.md", "quick-brown-fox.md"]
  let #(_, answer) =
    api.rest(Get, "/docs?folder=notes/daily&recursive=false", None)
  assert string.contains(answer, "\"title\":\"Real Monday\"")
  assert scans(api) == #([], [])
  let #(status, answer) = api.rest(Get, "/search?q=QUICK", None)
  io.println_error(case status {
    200 -> "real_redis_builds_and_lists_test: searched on the real Redis"
    _ -> "real_redis_builds_and_lists_test: that Redis has no full-text search"
  })
  assert case status {
    200 ->
      paths(answer, "hits") == ["quick-brown-fox.md", "notes/daily/monday.md"]
    _ ->
      !real_redis_required()
      && status == 503
      && code(answer) == "search_unavailable"
  }
  let #(status, _) =
    api.rest(
      Put,
      "/doc",
      Some(
        json.object([
          #("path", json.string("notes/fresh.md")),
          #("content", json.string("# Fresh\n\nzebra crossing\n")),
        ]),
      ),
    )
  assert status == 200 || status == 201
  let #(status, _) =
    api.rest(
      Post,
      "/folders/move",
      Some(
        json.object([
          #("from", json.string("notes")),
          #("to", json.string("archive")),
        ]),
      ),
    )
  assert status == 200
  let #(status, _) = api.rest(Delete, "/doc?path=archive/daily/monday.md", None)
  assert status == 200
  let _ = scans(api)
  let listed = fn() {
    let #(_, answer) = api.rest(Get, "/docs?recursive=true", None)
    paths(answer, "docs")
  }
  wait_until(
    fn() {
      listed() == ["archive/fresh.md", "archive/纸与墨.md", "quick-brown-fox.md"]
    },
    300,
  )
  assert scans(api) == #([], [])
  let assert Some(idx) = api.index
  forget(idx.client, api.ws_id)
  forget(idx.client, api.other_ws)
  stop(api)
}

/// Every key of `ws`'s index (a real Redis is shared: nothing is left).
fn forget(client: redis.Client, ws: String) -> Nil {
  let _ = redis.command(client, ["SREM", index.workspaces_key, ws])
  forget_from(client, index.doc_prefix <> ws <> ":*", "0")
  forget_from(client, "kozo:idx:v1:" <> ws <> ":*", "0")
}

fn forget_from(client: redis.Client, pattern: String, cursor: String) -> Nil {
  let assert Ok(redis.Array([redis.Bulk(next), redis.Array(found)])) =
    redis.command(client, ["SCAN", cursor, "MATCH", pattern, "COUNT", "1000"])
  case list.filter_map(found, fn(k) { option.to_result(redis.text(k), Nil) }) {
    [] -> Nil
    keys -> {
      let assert Ok(_) = redis.command(client, ["DEL", ..keys])
      Nil
    }
  }
  case next {
    "0" -> Nil
    _ -> forget_from(client, pattern, next)
  }
}

/// The client never shows its password and survives garbage.
pub fn the_client_keeps_secrets_and_survives_garbage_test() {
  let api = setup(Some("upstash"))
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
  stop(api)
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

@external(erlang, "kozo_doc_ffi", "now_ms")
fn now_ms() -> Int

// --- connections that close when idle (the Workers transport's way) ---------

@external(erlang, "kozo_redis_idle_test_ffi", "closes_when_idle")
fn closes_when_idle(port: Int) -> #(Bool, Bool)

@external(erlang, "kozo_redis_idle_test_ffi", "reconnects_only_on_demand")
fn reconnects_only_on_demand() -> #(Bool, Bool)

/// A connection made and never used stays open for `idle_ms` from when it
/// was made, then is closed.
pub fn an_unused_connection_closes_when_idle_test() {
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
