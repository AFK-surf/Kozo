//// The optional document index in Redis (`KOZO_REDIS_URL`): folder listings
//// and full-text search without reading the storage.
////
//// The storage (`KOZO_STORAGE`) stays the only source of truth.  Everything
//// here is derived from it: written after the storage took a change (best
//// effort, never failing or delaying the change), rebuilt from it on first
//// use or after a `FLUSHDB` and reconciled with it periodically
//// (`kozo/index/reconcile`, the only code that walks a whole workspace).
////
//// Keys (`<ws>` a workspace id, paths relative to its root):
////
//// - `kozo:idx:v1:doc:<ws>:<path>`: a hash per document: `ws`, `path`,
////   `folder`, `title`, `scope` (a word per folder it is in), `search_title`
////   and `search_body` (`kozo/index/tokenize` words), `snippet_src` (the
////   start of the file), `font`, `tags` (one per line), `rev`,
////   `updated_at`, `size`, `stamp` (new at each write: what a build's
////   writes compare);
//// - `kozo:idx:v1:<ws>:dir:<folder>:dirs` / `:docs`: sorted sets (all
////   scores 0, ordered by path) of a folder's own folders and documents
////   (`<folder>` empty for the top);
//// - `kozo:idx:v1:<ws>:all:dirs` / `:docs`: every folder and document;
//// - `kozo:idx:v1:<ws>:state` (`ready` once built), `:reconciled_at`,
////   `:lock` (the one replica building or reconciling it), `:gen` (how
////   often it lost updates), `:cooldown`;
//// - `kozo:idx:v1:workspaces`: the workspaces with an index.
////
//// Full-text search is the `kozo_docs_v1` index over the document hashes:
//// Upstash Redis Search (`SEARCH.*`) or RediSearch / Redis 8 (`FT.*`),
//// detected once (`KOZO_REDIS_FTS_DIALECT=auto`) or named.

import gleam/bit_array
import gleam/crypto
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import kozo/doc/markdown
import kozo/doc/path
import kozo/doc/service.{
  type Doc, type Folder, type Hit, type Page, type Summary,
}
import kozo/index/redis.{type Client, type Reply}
import kozo/index/tokenize

pub type Dialect {
  /// Upstash Redis Search: `SEARCH.CREATE` / `SEARCH.QUERY`.
  Upstash
  /// RediSearch, built into Redis 8: `FT.CREATE` / `FT.SEARCH`.
  RediSearch
}

pub type DialectSetting {
  Auto
  Fixed(Dialect)
}

pub type Index {
  Index(
    client: Client,
    dialect: DialectSetting,
    /// `KOZO_REDIS_RECONCILE_SECONDS` in ms; 0: no periodic reconciliation.
    reconcile_ms: Int,
  )
}

pub type IndexError {
  /// Redis cannot be reached, refused a command, or has no full-text search.
  Unavailable(String)
  /// The workspace's index is being built from the storage.
  Building
  Invalid(String)
}

/// `KOZO_REDIS_FTS_DIALECT`: `auto` (default), `upstash` or `redisearch`.
pub fn parse_dialect(name: Option(String)) -> Result(DialectSetting, String) {
  case option.map(name, string.lowercase) {
    None | Some("auto") -> Ok(Auto)
    Some("upstash") -> Ok(Fixed(Upstash))
    Some("redisearch") | Some("redis") -> Ok(Fixed(RediSearch))
    Some(other) ->
      Error(
        "KOZO_REDIS_FTS_DIALECT must be auto, upstash or redisearch, not "
        <> other,
      )
  }
}

pub const fts_name = "kozo_docs_v1"

pub const doc_prefix = "kozo:idx:v1:doc:"

pub const workspaces_key = "kozo:idx:v1:workspaces"

/// How much of a file the full-text index reads, and how much of its start
/// is kept for snippets.
pub const body_bytes = 262_144

pub const snippet_bytes = 16_384

/// The most `search_body` holds once tokenized (CJK pairs and characters
/// take about 3.7 times the text's bytes): one hash stays well under a
/// request size limit (Upstash's included).
pub const body_words_bytes = 131_072

pub fn doc_key(ws: String, at: String) -> String {
  doc_prefix <> ws <> ":" <> at
}

fn ws_key(ws: String, rest: String) -> String {
  "kozo:idx:v1:" <> ws <> ":" <> rest
}

pub fn dirs_key(ws: String, folder: String) -> String {
  ws_key(ws, "dir:" <> folder <> ":dirs")
}

pub fn docs_key(ws: String, folder: String) -> String {
  ws_key(ws, "dir:" <> folder <> ":docs")
}

pub fn all_dirs_key(ws: String) -> String {
  ws_key(ws, "all:dirs")
}

pub fn all_docs_key(ws: String) -> String {
  ws_key(ws, "all:docs")
}

pub fn state_key(ws: String) -> String {
  ws_key(ws, "state")
}

pub fn reconciled_key(ws: String) -> String {
  ws_key(ws, "reconciled_at")
}

/// Set while a build may start, so that a failing build is not started again
/// by every request (`reconcile.ensure`).
pub fn cooldown_key(ws: String) -> String {
  ws_key(ws, "cooldown")
}

/// The documents that mention an asset (a set of paths), kept exactly in
/// step with the documents (not by the search engine): what `asset.delete`
/// asks.
pub fn asset_key(ws: String, hash: String) -> String {
  ws_key(ws, "asset:" <> hash)
}

/// Every asset hash some document of `ws` mentions or mentioned (to clean
/// the workspace's keys away).
pub fn assets_key(ws: String) -> String {
  ws_key(ws, "assets")
}

/// Incremented each time the index of `ws` is found to have lost updates
/// (with `state` deleted after it): a build that saw another value when it
/// started does not mark the index `ready`.
pub fn gen_key(ws: String) -> String {
  ws_key(ws, "gen")
}

pub fn lock_key(ws: String) -> String {
  ws_key(ws, "lock")
}

@external(erlang, "kozo_index_ffi", "sha1_hex")
fn sha1_hex(text: String) -> String

@external(erlang, "kozo_index_ffi", "ws_id_ok")
pub fn ws_id_ok(ws: String) -> Bool

/// The word that stands for "in folder `folder` or below" in `scope`.
pub fn scope_word(folder: String) -> String {
  "f" <> string.slice(sha1_hex(folder), 0, 16)
}

/// `a/b/c` → `[a, a/b, a/b/c]`.
fn ancestors(folder: String) -> List(String) {
  case folder {
    "" -> []
    _ ->
      string.split(folder, "/")
      |> list.scan("", fn(acc, part) { path.join(acc, part) })
  }
}

/// A folder of documents (not hidden, not `assets`).
fn listed_folder(folder: String) -> Bool {
  folder != "" && path.check_folder(folder) == Ok(folder)
}

// --- writing -----------------------------------------------------------------

/// The commands that make `folders` (and their parents) listed.
pub fn folder_commands(
  ws: String,
  folders: List(String),
) -> List(List(String)) {
  folders
  |> list.filter(listed_folder)
  |> list.flat_map(ancestors)
  |> list.unique
  |> list.flat_map(fn(f) {
    [
      ["ZADD", dirs_key(ws, path.split(f).0), "0", f],
      ["ZADD", all_dirs_key(ws), "0", f],
    ]
  })
}

/// Moves a document's path between the sets of the assets it mentions
/// (`asset_key`), from what its hash says it mentioned to `ARGV[3]`, in one
/// atomic step on the server.  The first line names it (the test server
/// knows the scripts by it).
pub const assets_script =
  "-- kozo:assets v1
local old = redis.call('HGET', KEYS[1], 'assets') or ''
for h in string.gmatch(old, '%S+') do redis.call('SREM', ARGV[1] .. h, ARGV[2]) end
for h in string.gmatch(ARGV[3], '%S+') do
  redis.call('SADD', ARGV[1] .. h, ARGV[2])
  redis.call('SADD', KEYS[2], h)
end
if ARGV[3] == '' then redis.call('HDEL', KEYS[1], 'assets') else redis.call('HSET', KEYS[1], 'assets', ARGV[3]) end
return 1"

fn assets_command(
  ws: String,
  at: String,
  hashes: List(String),
) -> List(String) {
  [
    "EVAL",
    assets_script,
    "2",
    doc_key(ws, at),
    assets_key(ws),
    ws_key(ws, "asset:"),
    at,
    string.join(list.unique(hashes), " "),
  ]
}

/// A document's hash fields (all but `assets`) and the asset hashes it
/// mentions.
fn doc_fields(ws: String, doc: Doc) -> #(List(String), List(String)) {
  let folder = path.split(doc.path).0
  let hashes = list.map(doc.assets, fn(a) { a.0 })
  // The asset hashes first, so the cut never drops them.
  let body =
    tokenize.cap_words(
      string.join(hashes, " ")
        <> " "
        <> tokenize.index_words(doc.content, body_bytes),
      body_words_bytes,
    )
  #(
    [
      "ws",
      ws,
      "path",
      doc.path,
      "folder",
      folder,
      "title",
      doc.title,
      "scope",
      string.join(list.map(ancestors(folder), scope_word), " "),
      "search_title",
      tokenize.index_words(doc.title <> " " <> path.stem(doc.path), 4096),
      "search_body",
      body,
      "snippet_src",
      tokenize.utf8_prefix(doc.content, snippet_bytes),
      "font",
      option.map(doc.font, markdown.font_name) |> option.unwrap(""),
      "tags",
      string.join(doc.tags, "\n"),
      "rev",
      doc.rev,
      "updated_at",
      int.to_string(doc.mtime_ms),
      "size",
      int.to_string(doc.size),
      "stamp",
      new_stamp(),
    ],
    hashes,
  )
}

/// A value of its own for each write of a document's hash (`stamp`): a
/// build writes over, or drops, only the hash it saw, even when the
/// document's text (`rev`) came back to what it was.  A hash written before
/// stamps has none, and a build takes it over as one with no hash.
fn new_stamp() -> String {
  crypto.strong_random_bytes(8) |> bit_array.base16_encode
}

/// The commands that index one document (a write: it is the newest).
pub fn put_commands(ws: String, doc: Doc) -> List(List(String)) {
  case path.is_doc(doc.path) {
    False -> []
    True -> {
      let folder = path.split(doc.path).0
      let #(fields, hashes) = doc_fields(ws, doc)
      [
        assets_command(ws, doc.path, hashes),
        ["HSET", doc_key(ws, doc.path), ..fields],
        ["ZADD", docs_key(ws, folder), "0", doc.path],
        ["ZADD", all_docs_key(ws), "0", doc.path],
        ..folder_commands(ws, [folder])
      ]
    }
  }
}

/// Indexes a document read by a build, only if its hash's `stamp`
/// (`KEYS[1]`) is still `ARGV[3]` (`''`: none) as the build saw it before
/// reading the file: a write that reached the index meanwhile is newer, and
/// stays.  Its
/// assets as `assets_script` moves them, its fields (`ARGV[5..]`), and its
/// path in its folder's set and the workspace's.  0 when it left it.
pub const reindex_script =
  "-- kozo:reindex v1
local cur = redis.call('HGET', KEYS[1], 'stamp')
if ARGV[3] == '' then
  if cur then return 0 end
elseif cur ~= ARGV[3] then return 0 end
local old = redis.call('HGET', KEYS[1], 'assets') or ''
for h in string.gmatch(old, '%S+') do redis.call('SREM', ARGV[1] .. h, ARGV[2]) end
for h in string.gmatch(ARGV[4], '%S+') do
  redis.call('SADD', ARGV[1] .. h, ARGV[2])
  redis.call('SADD', KEYS[4], h)
end
if ARGV[4] == '' then redis.call('HDEL', KEYS[1], 'assets') else redis.call('HSET', KEYS[1], 'assets', ARGV[4]) end
redis.call('HSET', KEYS[1], unpack(ARGV, 5))
redis.call('ZADD', KEYS[2], 0, ARGV[2])
redis.call('ZADD', KEYS[3], 0, ARGV[2])
return 1"

/// Removes a document a build found gone, only if its hash's `stamp` is
/// still `ARGV[3]` (`''`: none) as the build saw it: one written meanwhile
/// (created again, restored as it was) stays.  0 when it left it.
pub const drop_if_script =
  "-- kozo:drop-if v1
local cur = redis.call('HGET', KEYS[1], 'stamp')
if ARGV[3] == '' then
  if cur then return 0 end
elseif cur ~= ARGV[3] then return 0 end
local old = redis.call('HGET', KEYS[1], 'assets') or ''
for h in string.gmatch(old, '%S+') do redis.call('SREM', ARGV[1] .. h, ARGV[2]) end
redis.call('DEL', KEYS[1])
redis.call('ZREM', KEYS[2], ARGV[2])
redis.call('ZREM', KEYS[3], ARGV[2])
return 1"

/// A build's indexing of `doc`, if the index still holds `seen` (its
/// `stamp`, `None`: none) for it: one script, and the folder sets.
pub fn reindex_commands(
  ws: String,
  doc: Doc,
  seen: Option(String),
) -> List(List(String)) {
  case path.is_doc(doc.path) {
    False -> []
    True -> {
      let folder = path.split(doc.path).0
      let #(fields, hashes) = doc_fields(ws, doc)
      [
        [
          "EVAL",
          reindex_script,
          "4",
          doc_key(ws, doc.path),
          docs_key(ws, folder),
          all_docs_key(ws),
          assets_key(ws),
          ws_key(ws, "asset:"),
          doc.path,
          option.unwrap(seen, ""),
          string.join(list.unique(hashes), " "),
          ..fields
        ],
        ..folder_commands(ws, [folder])
      ]
    }
  }
}

/// A build's removal of the document at `at`, if the index still holds
/// `seen` (its `stamp`, `None`: none) for it.
pub fn drop_if_commands(
  ws: String,
  at: String,
  seen: Option(String),
) -> List(List(String)) {
  [
    [
      "EVAL",
      drop_if_script,
      "3",
      doc_key(ws, at),
      docs_key(ws, path.split(at).0),
      all_docs_key(ws),
      ws_key(ws, "asset:"),
      at,
      option.unwrap(seen, ""),
    ],
  ]
}

pub fn drop_commands(ws: String, paths: List(String)) -> List(List(String)) {
  list.flat_map(paths, fn(p) {
    [
      assets_command(ws, p, []),
      ["DEL", doc_key(ws, p)],
      ["ZREM", docs_key(ws, path.split(p).0), p],
      ["ZREM", all_docs_key(ws), p],
    ]
  })
}

pub fn drop_folder_commands(
  ws: String,
  folders: List(String),
) -> List(List(String)) {
  list.flat_map(folders, fn(f) {
    [
      ["ZREM", dirs_key(ws, path.split(f).0), f],
      ["ZREM", all_dirs_key(ws), f],
      ["DEL", dirs_key(ws, f), docs_key(ws, f)],
    ]
  })
}

/// The hooks that keep a workspace's index in step with its storage: each
/// sends its commands without waiting (`redis.send`).
pub fn indexer(index: Index, ws: String) -> service.Indexer {
  let send = fn(commands) { redis.send(index.client, ws, commands) }
  service.Indexer(
    enabled: True,
    put: fn(doc) { send(put_commands(ws, doc)) },
    drop: fn(paths) { send(drop_commands(ws, paths)) },
    folders: fn(folders) { send(folder_commands(ws, folders)) },
    drop_folders: fn(folders) { send(drop_folder_commands(ws, folders)) },
  )
}

// --- state -------------------------------------------------------------------

/// Whether the workspace's index has been built.
pub fn ready(index: Index, ws: String) -> Result(Bool, IndexError) {
  case redis.command(index.client, ["GET", state_key(ws)]) {
    Ok(reply) -> Ok(redis.text(reply) == Some("ready"))
    Error(why) -> Error(Unavailable(why))
  }
}

// --- full-text index ---------------------------------------------------------

const dialect_memo = "fts_dialect"

/// Create the full-text index if it is not there, and learn the dialect.
/// `Error` when the server has no full-text search.
pub fn ensure_fts(index: Index) -> Result(Dialect, String) {
  let created = case index.dialect {
    Fixed(d) -> create_fts(index.client, d) |> result.replace(d)
    Auto ->
      case create_fts(index.client, Upstash) {
        Ok(_) -> Ok(Upstash)
        Error(why) ->
          case unknown_command(why) {
            False -> Error(why)
            True ->
              create_fts(index.client, RediSearch) |> result.replace(RediSearch)
          }
      }
  }
  case created {
    Ok(d) -> {
      redis.remember(index.client, dialect_memo, dialect_name(d))
      Ok(d)
    }
    Error(why) -> Error(why)
  }
}

/// The dialect, created and learnt on first use.
pub fn dialect(index: Index) -> Result(Dialect, String) {
  case redis.recall(index.client, dialect_memo) {
    Ok("upstash") -> Ok(Upstash)
    Ok("redisearch") -> Ok(RediSearch)
    _ -> ensure_fts(index)
  }
}

pub fn dialect_name(d: Dialect) -> String {
  case d {
    Upstash -> "upstash"
    RediSearch -> "redisearch"
  }
}

fn unknown_command(why: String) -> Bool {
  let w = string.lowercase(why)
  string.contains(w, "unknown command")
  || string.contains(w, "unknown subcommand")
}

fn create_fts(client: Client, d: Dialect) -> Result(Nil, String) {
  let command = case d {
    Upstash -> [
      "SEARCH.CREATE", fts_name, "ON", "HASH", "PREFIX", "1", doc_prefix,
      "EXISTSOK", "SCHEMA", "ws", "KEYWORD", "scope", "TEXT", "NOSTEM",
      "search_title", "TEXT", "NOSTEM", "search_body", "TEXT", "NOSTEM",
    ]
    RediSearch -> [
      "FT.CREATE", fts_name, "ON", "HASH", "PREFIX", "1", doc_prefix,
      "STOPWORDS", "0", "SCHEMA", "ws", "TAG", "CASESENSITIVE", "scope", "TEXT",
      "NOSTEM", "search_title", "TEXT", "NOSTEM", "WEIGHT", "5", "search_body",
      "TEXT", "NOSTEM",
    ]
  }
  case redis.command(client, command) {
    Ok(_) -> Ok(Nil)
    Error(why) ->
      case string.contains(string.lowercase(why), "already exists") {
        True -> Ok(Nil)
        False -> Error(why)
      }
  }
}

/// RediSearch query syntax: every character but letters and digits is
/// escaped, so a value is always one literal term.
pub fn escape_term(text: String) -> String {
  string.to_graphemes(text)
  |> list.map(fn(g) {
    case is_plain(g) {
      True -> g
      False -> "\\" <> g
    }
  })
  |> string.concat
}

fn is_plain(g: String) -> Bool {
  case string.to_utf_codepoints(g) {
    [c] -> {
      let n = string.utf_codepoint_to_int(c)
      { n >= 48 && n <= 57 }
      || { n >= 65 && n <= 90 }
      || { n >= 97 && n <= 122 }
      || n >= 128
    }
    _ -> False
  }
}

/// The search command of a dialect: documents of `ws` (in `folder` or below)
/// holding every one of `words` in their title or text.
pub fn query_command(
  d: Dialect,
  ws: String,
  folder: Option(String),
  words: List(String),
  limit: Int,
) -> List(String) {
  let scope = case folder {
    None | Some("") -> []
    Some(f) -> [scope_word(f)]
  }
  case d {
    Upstash -> {
      let filter =
        json.object([
          #(
            "$must",
            json.preprocessed_array(
              list.flatten([
                [eq_json("ws", ws)],
                list.map(scope, eq_json("scope", _)),
                list.map(words, fn(w) {
                  json.object([
                    #(
                      "$should",
                      json.preprocessed_array([
                        eq_json("search_title", w),
                        eq_json("search_body", w),
                      ]),
                    ),
                  ])
                }),
              ]),
            ),
          ),
        ])
      [
        "SEARCH.QUERY",
        fts_name,
        json.to_string(filter),
        "LIMIT",
        int.to_string(limit),
        "SELECT",
        "3",
        "path",
        "title",
        "snippet_src",
      ]
    }
    RediSearch -> {
      let q =
        string.join(
          list.flatten([
            ["@ws:{" <> escape_term(ws) <> "}"],
            list.map(scope, fn(s) { "@scope:" <> escape_term(s) }),
            list.map(words, fn(w) {
              "@search_title|search_body:" <> escape_term(w)
            }),
          ]),
          " ",
        )
      [
        "FT.SEARCH",
        fts_name,
        q,
        "RETURN",
        "3",
        "path",
        "title",
        "snippet_src",
        "LIMIT",
        "0",
        int.to_string(limit),
      ]
    }
  }
}

fn eq_json(field: String, value: String) -> json.Json {
  json.object([#(field, json.object([#("$eq", json.string(value))]))])
}

/// The documents a search answered, as `#(key, fields)`.
pub fn parse_results(
  d: Dialect,
  reply: Reply,
) -> Result(List(dict.Dict(String, String)), String) {
  case d, reply {
    _, redis.Null -> Ok([])
    Upstash, redis.Array(items) ->
      list.try_map(items, fn(item) {
        case item {
          redis.Array([_key, _score, redis.Array(fields), ..]) ->
            Ok(
              list.filter_map(fields, fn(pair) {
                case pair {
                  redis.Array([name, value]) ->
                    case redis.text(name), redis.text(value) {
                      Some(n), Some(v) -> Ok(#(n, v))
                      _, _ -> Error(Nil)
                    }
                  _ -> Error(Nil)
                }
              })
              |> dict.from_list,
            )
          redis.Array([_key, _score]) -> Ok(dict.new())
          _ -> Error("unexpected SEARCH.QUERY reply")
        }
      })
    RediSearch, redis.Array([redis.Integer(_), ..rest]) -> Ok(pairs(rest, []))
    _, _ -> Error("unexpected search reply")
  }
}

fn pairs(rest: List(Reply), acc: List(dict.Dict(String, String))) {
  case rest {
    [_key, redis.Array(fields), ..more] ->
      pairs(more, [dict.from_list(flat_pairs(fields, [])), ..acc])
    [_key, ..more] -> pairs(more, [dict.new(), ..acc])
    [] -> list.reverse(acc)
  }
}

fn flat_pairs(fields: List(Reply), acc: List(#(String, String))) {
  case fields {
    [name, value, ..more] ->
      case redis.text(name), redis.text(value) {
        Some(n), Some(v) -> flat_pairs(more, [#(n, v), ..acc])
        _, _ -> flat_pairs(more, acc)
      }
    _ -> list.reverse(acc)
  }
}

/// The documents of `ws` (in `folder` and below) holding every word of
/// `query`: title matches first, then by how often the text occurs in the
/// start of the file, then as the search engine ranked them.  Reads nothing
/// from the storage.
pub fn search(
  index: Index,
  ws: String,
  query: String,
  folder: Option(String),
  limit: Int,
) -> Result(List(Hit), IndexError) {
  use folder <- result.try(case folder {
    None -> Ok(None)
    Some(f) ->
      path.check_folder(f)
      |> result.map(Some)
      |> result.map_error(Invalid)
  })
  use found <- result.map(find(
    index,
    ws,
    tokenize.query_words(query),
    folder,
    limit,
  ))
  found
  |> list.map(fn(fields) {
    let at = dict.get(fields, "path") |> result.unwrap("")
    service.hit_of(
      at,
      dict.get(fields, "title") |> result.unwrap(path.stem(at)),
      dict.get(fields, "snippet_src") |> result.unwrap(""),
      query,
    )
  })
  |> list.filter(fn(hit) { hit.path != "" })
  |> list.sort(fn(a, b) {
    case a.title_match, b.title_match {
      True, False -> order.Lt
      False, True -> order.Gt
      _, _ -> int.compare(b.count, a.count)
    }
  })
}

/// The paths of the documents of `ws` that mention an asset, from the
/// asset's own set (`asset_key`): exact, never the search engine's guess.
pub fn mentions(
  index: Index,
  ws: String,
  hash: String,
) -> Result(List(String), IndexError) {
  case
    redis.command(index.client, [
      "SMEMBERS",
      asset_key(ws, string.lowercase(hash)),
    ])
  {
    Ok(redis.Array(items)) ->
      Ok(
        list.filter_map(items, fn(i) { redis.text(i) |> option.to_result(Nil) })
        |> list.sort(string.compare),
      )
    Ok(_) -> Ok([])
    Error(why) -> Error(Unavailable(why))
  }
}

/// Remove every key of a workspace (it was deleted): its documents' text
/// must not stay in Redis.  `Error` when Redis could not be reached; the
/// periodic reconciliation tries again for the workspaces it still lists.
pub fn purge(index: Index, ws: String) -> Result(Nil, String) {
  let all = fn(command) {
    case redis.command(index.client, command) {
      Ok(redis.Array(items)) ->
        Ok(
          list.filter_map(items, fn(i) {
            redis.text(i) |> option.to_result(Nil)
          }),
        )
      Ok(_) -> Ok([])
      Error(why) -> Error(why)
    }
  }
  use docs <- result.try(all(["ZRANGEBYLEX", all_docs_key(ws), "-", "+"]))
  use dirs <- result.try(all(["ZRANGEBYLEX", all_dirs_key(ws), "-", "+"]))
  use hashes <- result.try(all(["SMEMBERS", assets_key(ws)]))
  let keys =
    list.flatten([
      list.map(docs, doc_key(ws, _)),
      list.flat_map(["", ..dirs], fn(d) { [dirs_key(ws, d), docs_key(ws, d)] }),
      list.map(hashes, asset_key(ws, _)),
      [
        all_docs_key(ws),
        all_dirs_key(ws),
        assets_key(ws),
        state_key(ws),
        reconciled_key(ws),
        cooldown_key(ws),
        gen_key(ws),
      ],
    ])
  list.sized_chunk(keys, 500)
  |> list.try_each(fn(part) {
    redis.command(index.client, ["DEL", ..part]) |> result.replace(Nil)
  })
  |> result.try(fn(_) {
    redis.command(index.client, ["SREM", workspaces_key, ws])
    |> result.replace(Nil)
  })
}

fn find(
  index: Index,
  ws: String,
  words: List(String),
  folder: Option(String),
  limit: Int,
) -> Result(List(dict.Dict(String, String)), IndexError) {
  use _ <- result.try(case ws_id_ok(ws) {
    True -> Ok(Nil)
    False -> Error(Invalid("not a workspace id: " <> ws))
  })
  use is_ready <- result.try(ready(index, ws))
  use d <- result.try(dialect(index) |> result.map_error(Unavailable))
  case is_ready, words {
    False, _ -> Error(Building)
    True, [] -> Ok([])
    True, _ -> {
      let command =
        query_command(d, ws, folder, words, int.clamp(limit, 1, 200))
      use reply <- result.try(
        redis.command(index.client, command) |> result.map_error(Unavailable),
      )
      parse_results(d, reply) |> result.map_error(Unavailable)
    }
  }
}

// --- listing -----------------------------------------------------------------

/// A page of `folder` (with `recursive`, of every folder and document below
/// it), as `service.list_page` pages it, with each document's title, font
/// and tags: `O(log N + limit)` in Redis, nothing read from the storage.
pub fn list_page(
  index: Index,
  ws: String,
  folder folder: String,
  recursive recursive: Bool,
  limit limit: Option(Int),
  cursor cursor: Option(String),
) -> Result(#(Page, List(Summary)), IndexError) {
  let invalid = fn(e) {
    case e {
      service.Invalid(m) -> Invalid(m)
      other -> Invalid(string.inspect(other))
    }
  }
  use folder <- result.try(
    path.check_folder(folder) |> result.map_error(Invalid),
  )
  use after <- result.try(
    service.parse_cursor(cursor) |> result.map_error(invalid),
  )
  use limit <- result.try(
    service.check_limit(limit) |> result.map_error(invalid),
  )
  let #(dirs, docs, low, high) = case recursive, folder {
    True, "" -> #(all_dirs_key(ws), all_docs_key(ws), "-", "+")
    True, _ -> #(
      all_dirs_key(ws),
      all_docs_key(ws),
      "[" <> folder <> "/",
      "(" <> folder <> "0",
    )
    False, _ -> #(dirs_key(ws, folder), docs_key(ws, folder), "-", "+")
  }
  let range = fn(key, from, count: Option(Int)) {
    let base = ["ZRANGEBYLEX", key, from, high]
    case count {
      None -> base
      Some(n) -> list.append(base, ["LIMIT", "0", int.to_string(n)])
    }
  }
  let plus_one = option.map(limit, fn(n) { n + 1 })
  // Folders first (unless the cursor is past them), then documents.
  use folder_paths <- result.try(case after {
    Some(#(1, _)) -> Ok([])
    Some(#(_, at)) -> members(index, range(dirs, "(" <> at, plus_one))
    None -> members(index, range(dirs, low, plus_one))
  })
  let #(folder_page, folders_more) = cut(folder_paths, limit)
  let room = option.map(limit, fn(n) { n - list.length(folder_page) })
  use doc_paths <- result.try(case folders_more {
    True -> Ok([])
    False ->
      case after {
        Some(#(1, at)) ->
          members(
            index,
            range(docs, "(" <> at, option.map(room, fn(n) { n + 1 })),
          )
        _ -> members(index, range(docs, low, option.map(room, fn(n) { n + 1 })))
      }
  })
  let #(doc_page, docs_more) = cut(doc_paths, room)
  let more = folders_more || docs_more
  use summaries <- result.map(summaries(index, ws, doc_page))
  let next = case more {
    False -> None
    True ->
      case list.last(doc_page), list.last(folder_page) {
        Ok(d), _ -> Some(service.cursor_of(#(1, d)))
        Error(_), Ok(f) -> Some(service.cursor_of(#(0, f)))
        Error(_), Error(_) -> None
      }
  }
  #(
    service.Page(
      folders: list.map(folder_page, fn(f) {
        service.Folder(f, path.split(f).1)
      }),
      docs: list.map(summaries, fn(s) {
        service.Entry(s.path, s.size, s.mtime_ms)
      }),
      next_cursor: next,
      has_more: more,
    ),
    summaries,
  )
}

fn cut(items: List(String), limit: Option(Int)) -> #(List(String), Bool) {
  case limit {
    None -> #(items, False)
    Some(n) -> {
      let #(page, rest) = list.split(items, n)
      #(page, rest != [])
    }
  }
}

fn members(
  index: Index,
  command: List(String),
) -> Result(List(String), IndexError) {
  case redis.command(index.client, command) {
    Ok(redis.Array(items)) ->
      Ok(
        list.filter_map(items, fn(i) { redis.text(i) |> option.to_result(Nil) }),
      )
    Ok(_) -> Ok([])
    Error(why) -> Error(Unavailable(why))
  }
}

/// Titles, fonts and tags of documents, from their hashes in one round trip.
fn summaries(
  index: Index,
  ws: String,
  paths: List(String),
) -> Result(List(Summary), IndexError) {
  let commands =
    list.map(paths, fn(p) {
      ["HMGET", doc_key(ws, p), "size", "updated_at", "title", "font", "tags"]
    })
  use replies <- result.map(
    redis.pipeline(index.client, commands) |> result.map_error(Unavailable),
  )
  list.map2(paths, replies, fn(p, reply) {
    let fields = case reply {
      redis.Array(items) -> list.map(items, redis.text)
      _ -> []
    }
    let field = fn(i) {
      list.drop(fields, i) |> list.first |> result.unwrap(None)
    }
    let number = fn(i) {
      field(i)
      |> option.then(fn(s) { int.parse(s) |> option.from_result })
      |> option.unwrap(0)
    }
    service.Summary(
      path: p,
      size: number(0),
      mtime_ms: number(1),
      title: case field(2) {
        Some(t) if t != "" -> t
        _ -> path.stem(p)
      },
      font: field(3)
        |> option.then(fn(f) {
          markdown.font_from_name(f) |> option.from_result
        }),
      tags: case field(4) {
        Some(t) -> string.split(t, "\n") |> list.filter(fn(t) { t != "" })
        None -> []
      },
    )
  })
}

/// A folder as the listing shows it.
pub fn folder(at: String) -> Folder {
  service.Folder(at, path.split(at).1)
}
