//// The optional document index in Redis (`KOZO_REDIS_URL`): folder listings
//// and full-text search without reading the storage.
////
//// The storage (`KOZO_STORAGE`) stays the only source of truth.  Everything
//// here is derived from a pinned publication. Reconciliation advances the
//// cursor from committed document changes or rebuilds from the published
//// tree when the cursor is missing. The event relay only wakes readers.
//// Full-text search is the `kozo_docs_v1` index over the document hashes:
//// Upstash Redis Search (`SEARCH.*`) or RediSearch / Redis 8 (`FT.*`),
//// detected once.

import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import kozo/doc/path
import kozo/doc/service.{type Doc, type Hit}
import kozo/index/redis.{type Client, type Reply}
import kozo/index/tokenize

pub type Dialect {
  /// Upstash Redis Search: `SEARCH.CREATE` / `SEARCH.QUERY`.
  Upstash
  /// RediSearch, built into Redis 8: `FT.CREATE` / `FT.SEARCH`.
  RediSearch
}

pub type Index {
  Index(
    client: Client,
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

fn legacy_dirs_key(ws: String, folder: String) -> String {
  ws_key(ws, "dir:" <> folder <> ":dirs")
}

fn legacy_docs_key(ws: String, folder: String) -> String {
  ws_key(ws, "dir:" <> folder <> ":docs")
}

pub fn all_dirs_key(ws: String) -> String {
  ws_key(ws, "all:dirs")
}

pub fn all_docs_key(ws: String) -> String {
  ws_key(ws, "all:docs")
}

fn legacy_state_key(ws: String) -> String {
  ws_key(ws, "state")
}

pub fn sync_cursor_key(ws: String) -> String {
  ws_key(ws, "sync_cursor")
}

fn legacy_reconciled_key(ws: String) -> String {
  ws_key(ws, "reconciled_at")
}

/// Set while a build may start, so that a failing build is not started again
/// by every request (`reconcile.ensure_sync`).
pub fn cooldown_key(ws: String) -> String {
  ws_key(ws, "cooldown")
}

/// The retired reverse index keys are only addressed when purging old rows.
fn legacy_asset_key(ws: String, hash: String) -> String {
  ws_key(ws, "asset:" <> hash)
}

fn legacy_assets_key(ws: String) -> String {
  ws_key(ws, "assets")
}

fn legacy_gen_key(ws: String) -> String {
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

/// Count published folders and their parents in a reconciliation result.
pub fn folder_commands(
  ws: String,
  folders: List(String),
) -> List(List(String)) {
  folders
  |> list.filter(listed_folder)
  |> list.flat_map(ancestors)
  |> list.unique
  |> list.map(fn(f) { ["ZADD", all_dirs_key(ws), "0", f] })
}

fn doc_fields(ws: String, doc: Doc) -> List(String) {
  let folder = path.split(doc.path).0
  let body =
    tokenize.cap_words(
      tokenize.index_words(doc.content, body_bytes),
      body_words_bytes,
    )
  [
    "ws",
    ws,
    "path",
    doc.path,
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
  ]
}

/// The commands that index one document while holding the index lease.
pub fn put_commands(ws: String, doc: Doc) -> List(List(String)) {
  case path.is_doc(doc.path) {
    False -> []
    True -> {
      let folder = path.split(doc.path).0
      [
        ["HSET", doc_key(ws, doc.path), ..doc_fields(ws, doc)],
        ["ZADD", all_docs_key(ws), "0", doc.path],
        ..folder_commands(ws, [folder])
      ]
    }
  }
}

pub fn drop_commands(ws: String, paths: List(String)) -> List(List(String)) {
  list.flat_map(paths, fn(p) {
    [
      ["DEL", doc_key(ws, p)],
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
      ["ZREM", all_dirs_key(ws), f],
      ["DEL", legacy_dirs_key(ws, f), legacy_docs_key(ws, f)],
    ]
  })
}

const dialect_memo = "fts_dialect"

/// Create the full-text index if it is not there, and learn the dialect.
/// `Error` when the server has no full-text search.
pub fn ensure_fts(index: Index) -> Result(Dialect, String) {
  let created = case create_fts(index.client, Upstash) {
    Ok(_) -> Ok(Upstash)
    Error(why) ->
      case unknown_command(why) {
        False -> Error(why)
        True ->
          create_fts(index.client, RediSearch) |> result.replace(RediSearch)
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
  let words = tokenize.query_words(query)
  // Bound the size of the expression sent to either Redis search backend.
  use _ <- result.try(case list.length(words) <= 32 {
    True -> Ok(Nil)
    False -> Error(Invalid("Search accepts at most 32 terms."))
  })
  use found <- result.map(find(index, ws, words, folder, limit))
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
  use hashes <- result.try(all(["SMEMBERS", legacy_assets_key(ws)]))
  let keys =
    list.flatten([
      list.map(docs, doc_key(ws, _)),
      list.flat_map(["", ..dirs], fn(d) {
        [legacy_dirs_key(ws, d), legacy_docs_key(ws, d)]
      }),
      list.map(hashes, legacy_asset_key(ws, _)),
      [
        all_docs_key(ws),
        all_dirs_key(ws),
        legacy_assets_key(ws),
        legacy_state_key(ws),
        sync_cursor_key(ws),
        legacy_reconciled_key(ws),
        cooldown_key(ws),
        legacy_gen_key(ws),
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
  use d <- result.try(dialect(index) |> result.map_error(Unavailable))
  case words {
    [] -> Ok([])
    _ -> {
      let command =
        query_command(d, ws, folder, words, int.clamp(limit, 1, 200))
      use reply <- result.try(
        redis.command(index.client, command) |> result.map_error(Unavailable),
      )
      parse_results(d, reply) |> result.map_error(Unavailable)
    }
  }
}
