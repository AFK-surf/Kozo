//// Folders as first-class things and the paged listing of one folder:
//// `doc.list` with `recursive=false`, `limit` and `cursor`, and
//// `folder.create`, `folder.move` and `folder.delete`, over the in-memory
//// storage (counted) and end to end through REST and MCP.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{Delete, Get, Post}
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/string
import kozo/auth/session
import kozo/doc/path
import kozo/doc/service.{type Workspace, Workspace}
import kozo/events/event.{type Event}
import kozo/http/router
import kozo/mem_storage.{type Tree}
import kozo/sim as simulate
import kozo/storage/local_fs
import kozo/storage/port.{type Storage}
import kozo/support
import kozo/workspace/workspace

type World {
  World(
    tree: Tree,
    ws: Workspace,
    events: Subject(Event),
    moves: Subject(#(String, String)),
    /// Every `list` of the storage, by directory.
    lists: Subject(String),
    /// Every `read_range` and `read_all`, by path.
    reads: Subject(String),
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

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

fn world() -> World {
  let #(tree, storage) = mem_storage.new()
  let events = process.new_subject()
  let moves = process.new_subject()
  let lists = process.new_subject()
  let reads = process.new_subject()
  let ws =
    Workspace(
      key: "folders-" <> int.to_string(unique()),
      storage: counted(storage, lists, reads),
      notify: process.send(events, _),
      moved: fn(all) {
        list.each(all, process.send(moves, _))
        Ok(Nil)
      },
      now_ms: fn() { 1_796_627_045_123 },
      index: service.no_index,
    )
  World(tree:, ws:, events:, moves:, lists:, reads:)
}

fn drain(inbox: Subject(a)) -> List(a) {
  case process.receive(inbox, 0) {
    Ok(e) -> [e, ..drain(inbox)]
    Error(_) -> []
  }
}

fn plant(w: World, at: String, content: String) -> Nil {
  mem_storage.plant(w.tree, at, content)
}

fn exists(w: World, at: String) -> Bool {
  case w.ws.storage.stat(at) {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn pad(n: Int) -> String {
  string.pad_start(int.to_string(n), 3, "0")
}

/// `big/` holds 23 documents, 6 folders (one with 40 documents below it,
/// one empty but for its marker), a hidden folder, a file that is not a
/// document and Finder's litter.
fn big(w: World) -> #(List(String), List(String)) {
  let docs = list.map(support.seq(1, 23), fn(i) { "big/n" <> pad(i) <> ".md" })
  list.each(docs, plant(w, _, "# note\n"))
  let folders =
    list.map(support.seq(1, 5), fn(i) { "big/f" <> int.to_string(i) })
  list.each(folders, fn(f) {
    plant(w, f <> "/inside.md", "# inside\n")
    plant(w, f <> "/deeper/more.md", "# more\n")
  })
  list.each(support.seq(1, 40), fn(i) {
    plant(w, "big/f1/many/m" <> pad(i) <> ".md", "# m\n")
  })
  let assert Ok(empty) =
    service.create_folder(w.ws, at: "big/Empty", actor: "t")
  assert empty == service.Folder("big/empty", "empty")
  plant(w, "big/.git/HEAD", "ref")
  plant(w, "big/photo.png", "png")
  plant(w, "big/.DS_Store", "")
  #(list.append(folders, ["big/empty"]) |> list.sort(string.compare), docs)
}

pub fn pages_of_one_folder_are_complete_and_disjoint_test() {
  let w = world()
  let #(folders, docs) = big(w)
  let _ = drain(w.lists)
  let _ = drain(w.reads)
  let pages = pages(w, "big", 4, None, [])
  // Each page one listing of `big` alone, no file read, at most 4 items.
  assert list.length(drain(w.lists)) == list.length(pages)
  assert list.unique(drain(w.lists)) == []
  assert drain(w.reads) == []
  list.each(pages, fn(p: service.Page) {
    assert list.length(p.folders) + list.length(p.docs) <= 4
  })
  let got_folders = list.flat_map(pages, fn(p) { p.folders })
  let got_docs =
    list.flat_map(pages, fn(p) { list.map(p.docs, fn(e) { e.path }) })
  // Folders first, then documents, each by path: nothing twice, nothing left.
  assert list.map(got_folders, fn(f) { f.path }) == folders
  assert got_docs == docs
  assert list.map(got_folders, fn(f) { f.name })
    == ["empty", "f1", "f2", "f3", "f4", "f5"]
  assert list.length(pages) == 8
  let assert Ok(last) = list.last(pages)
  assert !last.has_more && last.next_cursor == None
}

fn pages(
  w: World,
  folder: String,
  limit: Int,
  cursor: option.Option(String),
  acc: List(service.Page),
) -> List(service.Page) {
  let assert Ok(page) =
    service.list_page(w.ws, folder:, limit: Some(limit), cursor:)
  let acc = [page, ..acc]
  case page.has_more, page.next_cursor {
    True, Some(next) -> pages(w, folder, limit, Some(next), acc)
    True, None -> panic as "a page with more and no cursor"
    False, _ -> list.reverse(acc)
  }
}

pub fn a_page_survives_changes_between_pages_test() {
  let w = world()
  let _ = big(w)
  let assert Ok(first) =
    service.list_page(w.ws, folder: "big", limit: Some(10), cursor: None)
  let assert Some(cursor) = first.next_cursor
  // A document before the cursor goes, one after it comes: the next page
  // starts right after the last item it saw.
  let assert Ok(_) = w.ws.storage.delete("big/n001.md")
  plant(w, "big/n0045.md", "# new\n")
  let assert Ok(second) =
    service.list_page(
      w.ws,
      folder: "big",
      limit: Some(10),
      cursor: Some(cursor),
    )
  let assert Ok(seen) = list.last(first.docs)
  let assert [next, ..] = second.docs
  assert string.compare(next.path, seen.path) == order.Gt
  assert list.any(second.docs, fn(e) { e.path == "big/n0045.md" })
}

/// The whole tree is only ever walked to build or reconcile the index
/// (`kozo/index/reconcile`) or to export the workspace.
pub fn the_whole_tree_and_bad_arguments_test() {
  let w = world()
  let #(_, _) = big(w)
  plant(w, "top.md", "# top\n")
  let assert Ok(#(folders, docs)) = service.scan_all(w.ws)
  assert list.length(docs) == 1 + 23 + 10 + 40
  // Every folder below, hidden ones and their files left out.
  let names = list.map(folders, fn(f) { f.path })
  assert list.contains(names, "big/f1/many")
    && list.contains(names, "big/empty")
  assert !list.any(names, string.contains(_, ".git"))
  let assert Error(service.Invalid(_)) =
    service.list_page(w.ws, folder: "", limit: Some(0), cursor: None)
  let assert Error(service.Invalid(_)) =
    service.list_page(w.ws, folder: "", limit: Some(501), cursor: None)
  let assert Error(service.Invalid(_)) =
    service.list_page(w.ws, folder: "", limit: None, cursor: Some("x"))
  let assert Error(service.Invalid(_)) =
    service.list_page(w.ws, folder: ".trash", limit: None, cursor: None)
  // A folder that is not there holds nothing.
  let assert Ok(service.Page([], [], None, False)) =
    service.list_page(w.ws, folder: "nowhere", limit: None, cursor: None)
}

pub fn creating_folders_test() {
  let w = world()
  plant(w, "Inbox/a.md", "# a\n")
  // New parts are slugified, parts that are there kept as they are named.
  let assert Ok(f) =
    service.create_folder(w.ws, at: "Inbox/Sub Folder", actor: "lin")
  assert f == service.Folder("Inbox/sub-folder", "sub-folder")
  let assert Ok(deep) =
    service.create_folder(w.ws, at: "Projects/2026/Q1 Plans", actor: "lin")
  assert deep.path == "projects/2026/q1-plans"
  assert exists(w, "projects/2026/q1-plans/" <> service.folder_marker)
  // An empty folder is listed as one, its marker never as a document.
  let assert Ok(page) =
    service.list_page(w.ws, folder: "projects/2026", limit: None, cursor: None)
  assert page.folders == [service.Folder("projects/2026/q1-plans", "q1-plans")]
  let assert Ok(inside) =
    service.list_page(
      w.ws,
      folder: "projects/2026/q1-plans",
      limit: None,
      cursor: None,
    )
  assert inside == service.Page([], [], None, False)
  // There already: 409.
  let assert Error(service.Exists("Inbox")) =
    service.create_folder(w.ws, at: "Inbox", actor: "lin")
  let assert Error(service.Exists(_)) =
    service.create_folder(w.ws, at: "Inbox/Sub Folder", actor: "lin")
  // Never hidden, outside, the media store or the top.
  use bad <- list.each([
    "",
    "/",
    ".trash",
    "a/.hidden",
    "../x",
    "a/../b",
    "assets",
    "Assets",
  ])
  let assert Error(service.Invalid(_)) =
    service.create_folder(w.ws, at: bad, actor: "lin")
}

pub fn folders_nest_only_so_deep_test() {
  let w = world()
  let deep = string.join(list.repeat("d", 32), "/")
  let assert Error(service.Invalid(_)) =
    service.create_folder(w.ws, at: deep, actor: "t")
  let ok = string.join(list.repeat("d", 31), "/")
  let assert Ok(_) = service.create_folder(w.ws, at: ok, actor: "t")
}

pub fn moving_a_folder_moves_everything_below_it_test() {
  let w = world()
  plant(w, "a/one.md", "# one\n")
  plant(w, "a/b/two.md", "# two\n")
  plant(w, "a/b/c/three.md", "# three\n")
  plant(w, "a/b/photo.png", "png bytes")
  plant(w, "a/.hidden/x", "x")
  let assert Ok(_) = service.create_folder(w.ws, at: "a/empty", actor: "t")
  plant(w, "elsewhere.md", "# stays\n")
  let _ = drain(w.events)
  let assert Ok(moved) =
    service.move_folder(w.ws, from: "a", to: "Archive/A Two", actor: "lin")
  assert moved == service.FolderMoved("a", "archive/a-two", 3)
  // Byte for byte, the empty folder with its marker, other files too.
  let file = fn(at) {
    let assert Ok(bytes) = w.ws.storage.read_all(at)
    let assert Ok(text) = bit_array.to_string(bytes)
    text
  }
  assert file("archive/a-two/one.md") == "# one\n"
  assert file("archive/a-two/b/c/three.md") == "# three\n"
  assert file("archive/a-two/b/photo.png") == "png bytes"
  assert file("archive/a-two/.hidden/x") == "x"
  assert exists(w, "archive/a-two/empty/" <> service.folder_marker)
  assert !exists(w, "a")
  assert exists(w, "elsewhere.md")
  // Shares follow every document, told once.
  assert list.sort(drain(w.moves), fn(x, y) { string.compare(x.0, y.0) })
    == [
      #("a/b/c/three.md", "archive/a-two/b/c/three.md"),
      #("a/b/two.md", "archive/a-two/b/two.md"),
      #("a/one.md", "archive/a-two/one.md"),
    ]
  let assert [
    event.FolderMoved("a", "archive/a-two", "lin", _),
    event.WorkspaceChanged("folder.moved", "lin", _),
  ] = drain(w.events)
}

pub fn a_folder_never_moves_into_itself_or_over_another_test() {
  let w = world()
  plant(w, "a/b/x.md", "# x\n")
  plant(w, "other/y.md", "# y\n")
  let assert Error(service.Invalid(_)) =
    service.move_folder(w.ws, from: "a", to: "a", actor: "t")
  let assert Error(service.Invalid(_)) =
    service.move_folder(w.ws, from: "a", to: "a/b/c", actor: "t")
  let assert Error(service.Invalid(_)) =
    service.move_folder(w.ws, from: "a", to: "a/new", actor: "t")
  let assert Error(service.Exists("other")) =
    service.move_folder(w.ws, from: "a", to: "other", actor: "t")
  let assert Error(service.NotFound) =
    service.move_folder(w.ws, from: "nowhere", to: "z", actor: "t")
  let assert Error(service.Invalid(_)) =
    service.move_folder(w.ws, from: "", to: "z", actor: "t")
  let assert Error(service.Invalid(_)) =
    service.move_folder(w.ws, from: "a", to: ".trash/a", actor: "t")
  // Nothing moved.
  assert exists(w, "a/b/x.md") && exists(w, "other/y.md")
  assert drain(w.moves) == []
  // Into a sibling's inside, under a new name: fine.
  let assert Ok(service.FolderMoved("a/b", "other/b", 1)) =
    service.move_folder(w.ws, from: "a/b", to: "other/b", actor: "t")
  assert exists(w, "other/b/x.md") && !exists(w, "a/b")
}

pub fn deleting_folders_test() {
  let w = world()
  let assert Ok(_) = service.create_folder(w.ws, at: "empty", actor: "t")
  plant(w, "empty/.DS_Store", "")
  plant(w, "full/a.md", "# a\n")
  plant(w, "full/sub/b.md", "# b\n")
  let assert Ok(_) =
    service.create_folder(w.ws, at: "full/sub/void", actor: "t")
  plant(w, "mixed/c.md", "# c\n")
  plant(w, "mixed/report.pdf", "%PDF")
  plant(w, "nested/inner/.keep", "")
  // Without `recursive`: only a folder with nothing in it.
  let assert Error(service.NotEmpty("full", 4)) =
    service.delete_folder(w.ws, at: "full", recursive: False, actor: "t")
  let assert Error(service.NotEmpty("nested", 1)) =
    service.delete_folder(w.ws, at: "nested", recursive: False, actor: "t")
  let _ = drain(w.events)
  let assert Ok(#(_, 0)) =
    service.delete_folder(w.ws, at: "empty", recursive: False, actor: "lin")
  assert !exists(w, "empty")
  let assert [
    event.FolderDeleted("empty", "lin", _),
    event.WorkspaceChanged("folder.deleted", _, _),
  ] = drain(w.events)
  // Recursively, its documents go to the trash, never lost.
  let assert Ok(#(_, 2)) =
    service.delete_folder(w.ws, at: "full", recursive: True, actor: "lin")
  assert !exists(w, "full")
  let assert Ok(trash) = service.trash_list(w.ws)
  assert list.map(trash, fn(t) { t.original_path })
    |> list.sort(fn(a, b) {
      string.compare(option.unwrap(a, ""), option.unwrap(b, ""))
    })
    == [Some("full/a.md"), Some("full/sub/b.md")]
  // And come back to their folder.
  let assert Ok([first, ..]) = service.trash_list(w.ws)
  let assert Ok(back) = service.trash_restore(w.ws, first.name, "lin")
  assert path.split(back.path).0
    == path.split(option.unwrap(first.original_path, "")).0
  // A folder holding other files than documents is refused, nothing trashed.
  let assert Error(service.NotEmpty("mixed", 1)) =
    service.delete_folder(w.ws, at: "mixed", recursive: True, actor: "t")
  assert exists(w, "mixed/c.md") && exists(w, "mixed/report.pdf")
  let assert Error(service.NotFound) =
    service.delete_folder(w.ws, at: "nowhere", recursive: True, actor: "t")
  let assert Error(service.Invalid(_)) =
    service.delete_folder(w.ws, at: "", recursive: True, actor: "t")
}

// --- end to end --------------------------------------------------------------

/// The real router over a local storage whose reads of documents are told.
pub fn rest_and_mcp_folders_and_pages_test() {
  let lists = process.new_subject()
  let reads = process.new_subject()
  let assert Ok(root) = local_fs.open(support.tmp_dir())
  let services =
    support.services_on(counted(root, lists, reads), "http://127.0.0.1:9")
  let lin = support.sign_in(services, 1, "lin")
  let assert Ok(ws) = workspace.create(support.ctx(services, lin), "Folders")
  let base = "/api/v1/workspaces/" <> ws.id
  let as_lin = fn(req) {
    request.set_header(
      req,
      "cookie",
      session.access_cookie <> "=" <> lin.access,
    )
  }
  let rest = fn(method, at, body) {
    let req = simulate.request(method, base <> at) |> as_lin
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
  // folder.create over REST, then again: 409.
  let assert #(201, created) =
    rest(Post, "/folders", Some(json.object([#("path", json.string("Notes"))])))
    |> fix_created
  assert string.contains(created, "\"path\":\"notes\"")
  let assert #(409, _) =
    rest(Post, "/folders", Some(json.object([#("path", json.string("notes"))])))
    |> fix_created
  // and over MCP.
  let made = mcp("folder_create", [#("path", json.string("Notes/Daily"))])
  assert string.contains(made, "notes/daily")
  // Documents, one shared.
  list.each(support.seq(1, 7), fn(i) {
    let #(status, _) =
      rest(
        Post,
        "/docs",
        Some(
          json.object([
            #("folder", json.string("notes/daily")),
            #("title", json.string("Day " <> int.to_string(i))),
          ]),
        ),
      )
    assert status == 200 || status == 201
  })
  let #(_, shared) =
    rest(
      Post,
      "/shares",
      Some(json.object([#("path", json.string("notes/daily/day-3.md"))])),
    )
  assert string.contains(shared, "notes/daily/day-3.md")
  // A page of one folder: one listing of it, no document read.
  let _ = drain(lists)
  let _ = drain(reads)
  let assert #(200, page) =
    rest(Get, "/docs?folder=notes/daily&recursive=false&limit=3", None)
  let doc_reads = fn() {
    drain(reads) |> list.filter(string.ends_with(_, ".md"))
  }
  assert doc_reads() == []
  let workspace_lists =
    drain(lists) |> list.filter(string.contains(_, "/notes"))
  assert workspace_lists == ["workspaces/" <> ws.id <> "/notes/daily"]
  let page_of =
    decode.field(
      "docs",
      decode.list(decode.at(["path"], decode.string)),
      fn(docs) {
        decode.field("has_more", decode.bool, fn(more) {
          decode.field("next_cursor", decode.optional(decode.string), fn(next) {
            decode.success(#(docs, more, next))
          })
        })
      },
    )
  let assert Ok(#(
    ["notes/daily/day-1.md", "notes/daily/day-2.md", "notes/daily/day-3.md"],
    True,
    Some(next),
  )) = json.parse(page, page_of)
  // With `detail`, only the page's documents are read.
  let assert #(200, detailed) =
    rest(
      Get,
      "/docs?folder=notes/daily&recursive=false&limit=3&detail=true&cursor="
        <> encode(next),
      None,
    )
  let assert Ok(#(
    ["notes/daily/day-4.md", "notes/daily/day-5.md", "notes/daily/day-6.md"],
    True,
    Some(_),
  )) = json.parse(detailed, page_of)
  assert list.length(doc_reads()) == 3
  assert string.contains(detailed, "\"title\":\"Day 4\"")
  // The top: its folder, no document.
  let assert #(200, top) = rest(Get, "/docs?recursive=false", None)
  assert string.contains(
    top,
    "\"folders\":[{\"path\":\"notes\",\"name\":\"notes\"}]",
  )
  assert string.contains(top, "\"docs\":[]")
  // folder.move over MCP: the share follows.
  let moved =
    mcp("folder_move", [
      #("from", json.string("notes")),
      #("to", json.string("Archive/Old Notes")),
    ])
  assert string.contains(moved, "\"docs\":7")
  let assert #(200, shares) = rest(Get, "/shares", None)
  assert string.contains(shares, "archive/old-notes/daily/day-3.md")
  // A cycle is refused.
  let assert #(400, _) =
    rest(
      Post,
      "/folders/move",
      Some(
        json.object([
          #("from", json.string("archive")),
          #("to", json.string("archive/old-notes/x")),
        ]),
      ),
    )
  // folder.delete over REST: not empty, then into the trash.
  let assert #(409, refused) = rest(Delete, "/folders?path=archive", None)
  assert string.contains(refused, "folder_not_empty")
  let assert #(200, gone) =
    rest(Delete, "/folders?path=%2Farchive%2F&recursive=true", None)
  assert string.contains(gone, "\"trashed\":7")
  // The folder as checked, not as it was written.
  assert string.contains(gone, "\"path\":\"archive\"")
  let assert #(200, trash) = rest(Get, "/trash", None)
  assert string.contains(trash, "archive/old-notes/daily/day-1.md")
}

/// `doc.create` answers 201 or 200 whichever the router uses for a POST; so
/// does `folder.create`: compare as created.
fn fix_created(r: #(Int, String)) -> #(Int, String) {
  case r.0 {
    200 -> #(201, r.1)
    _ -> r
  }
}

fn encode(s: String) -> String {
  string.replace(s, "/", "%2F") |> string.replace(":", "%3A")
}

pub fn marker_is_hidden_and_not_reserved_test() {
  assert string.starts_with(service.folder_marker, ".")
  assert !string.starts_with(service.folder_marker, ".kozo-")
  assert !path.is_doc("a/" <> service.folder_marker)
}

/// Shares follow as soon as every copy is there: an original that cannot be
/// removed afterwards never leaves a link on a path that is gone.
pub fn shares_follow_before_the_originals_go_test() {
  let w = world()
  plant(w, "a/one.md", "# one\n")
  plant(w, "a/two.md", "# two\n")
  let stuck =
    Workspace(
      ..w.ws,
      storage: port.Storage(..w.ws.storage, delete: fn(at) {
        case at {
          "a/two.md" -> Error(port.IoError("refused"))
          _ -> w.ws.storage.delete(at)
        }
      }),
    )
  let assert Error(service.Storage(_)) =
    service.move_folder(stuck, from: "a", to: "b", actor: "t")
  // The copies are there and the shares point at them.
  assert exists(w, "b/one.md") && exists(w, "b/two.md")
  assert list.sort(drain(w.moves), fn(x, y) { string.compare(x.0, y.0) })
    == [#("a/one.md", "b/one.md"), #("a/two.md", "b/two.md")]
}

/// Another replica took `a/gone.md` away after the folder was listed: the
/// rest of the folder still goes, and nothing answers 404.
pub fn a_file_that_goes_meanwhile_does_not_stop_a_folder_test() {
  let raced = fn(w: World) {
    plant(w, "a/gone.md", "# gone\n")
    plant(w, "a/one.md", "# one\n")
    plant(w, "a/zwei.md", "# zwei\n")
    let storage = w.ws.storage
    let gone = fn(at) {
      case at {
        "a/gone.md" -> {
          let _ = storage.delete(at)
          True
        }
        _ -> False
      }
    }
    Workspace(
      ..w.ws,
      storage: port.Storage(
        ..storage,
        stat: fn(at) {
          case gone(at) {
            True -> Error(port.NotFound)
            False -> storage.stat(at)
          }
        },
        read_all: fn(at) {
          case gone(at) {
            True -> Error(port.NotFound)
            False -> storage.read_all(at)
          }
        },
      ),
    )
  }
  let w = world()
  let assert Ok(service.FolderMoved("a", "b", 2)) =
    service.move_folder(raced(w), from: "a", to: "b", actor: "t")
  assert exists(w, "b/one.md") && exists(w, "b/zwei.md")
  assert !exists(w, "b/gone.md") && !exists(w, "a/one.md")
  assert list.sort(drain(w.moves), fn(x, y) { string.compare(x.0, y.0) })
    == [#("a/one.md", "b/one.md"), #("a/zwei.md", "b/zwei.md")]

  let w = world()
  let assert Ok(#("a", 2)) =
    service.delete_folder(raced(w), at: "a", recursive: True, actor: "t")
  assert !exists(w, "a/one.md") && !exists(w, "a/zwei.md")
  let assert Ok([_, _]) = service.trash_list(w.ws)
}
