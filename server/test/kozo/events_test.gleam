//// The workspace event hub and its SSE stream.

import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/auth/context
import kozo/auth/session
import kozo/events/event.{DocChanged, DocDeleted, WorkspaceChanged}
import kozo/events/hub.{type Delivery, type Hub, Delivery}
import kozo/events/hubs
import kozo/events/sse
import kozo/http/mist_adapter
import kozo/http/router
import kozo/http/transport
import kozo/sim
import kozo/store/id
import kozo/store/model as account
import kozo/support
import kozo/sync/head
import kozo/sync/state
import kozo/workspace/workspace
import mist

fn hub() -> Hub {
  let assert Ok(started) = hub.start()
  started.data
}

fn changed(n: Int) -> event.Event {
  DocChanged("d" <> int.to_string(n) <> ".md", "rev", "u", n)
}

fn listen(h: Hub, last: option.Option(String)) -> Subject(Delivery) {
  let inbox = process.new_subject()
  hub.subscribe(h, process.self(), process.send(inbox, _), last)
  inbox
}

fn drain(inbox: Subject(Delivery)) -> List(Delivery) {
  case process.receive(inbox, 50) {
    Ok(d) -> [d, ..drain(inbox)]
    Error(_) -> []
  }
}

pub fn every_subscriber_gets_every_event_in_order_test() {
  let h = hub()
  let a = listen(h, None)
  // A second subscriber in a process of its own.
  let relay = process.new_subject()
  let other =
    process.spawn(fn() {
      let inbox = listen(h, None)
      process.send(relay, drain_until(inbox, 3))
    })
  wait_for(fn() { hub.subscriber_count(h) == 2 })
  hub.publish(h, changed(1))
  hub.publish(h, DocDeleted("d1.md", "u", 2))
  hub.publish(h, WorkspaceChanged("doc.deleted", "u", 3))

  let got = drain(a)
  assert list.map(got, fn(d) { d.event })
    == [
      changed(1),
      DocDeleted("d1.md", "u", 2),
      WorkspaceChanged("doc.deleted", "u", 3),
    ]
  assert list.map(got, fn(d) { d.id }) == ["1", "2", "3"]
  let assert Ok(theirs) = process.receive(relay, 2000)
  assert theirs == got
  // A subscriber that dies is forgotten.
  wait_for(fn() { !process.is_alive(other) && hub.subscriber_count(h) == 1 })
}

fn drain_until(inbox: Subject(Delivery), n: Int) -> List(Delivery) {
  case n {
    0 -> []
    _ -> {
      let assert Ok(d) = process.receive(inbox, 2000)
      [d, ..drain_until(inbox, n - 1)]
    }
  }
}

fn wait_for(condition: fn() -> Bool) -> Nil {
  wait_loop(condition, 200)
}

fn wait_loop(condition: fn() -> Bool, tries: Int) -> Nil {
  case condition() {
    True -> Nil
    False -> {
      assert tries > 0
      process.sleep(10)
      wait_loop(condition, tries - 1)
    }
  }
}

pub fn a_reconnecting_listener_is_told_to_resync_test() {
  let h = hub()
  let first = listen(h, None)
  list.each([1, 2], fn(n) { hub.publish(h, changed(n)) })
  let assert [_, d2] = drain(first)
  // Any last id, current or not: nothing replayed, one resync with the
  // current id.
  list.each([d2.id, "1", "garbage"], fn(seen) {
    let assert [Delivery(id, WorkspaceChanged("resync", "", _))] =
      drain(listen(h, Some(seen)))
    assert id == d2.id
  })
  // No last id means only what comes next.
  let fresh = listen(h, None)
  assert drain(fresh) == []
  hub.publish(h, changed(3))
  let assert [Delivery("3", DocChanged("d3.md", ..))] = drain(fresh)
}

pub fn frames_are_sse_test() {
  assert sse.frame(Delivery(
      "ab12-7",
      DocChanged("笔记/a.md", "f00d", "user:1", 42),
    ))
    == "id: ab12-7\nevent: doc.changed\ndata: {\"path\":\"笔记/a.md\",\"rev\":\"f00d\",\"actor\":\"user:1\",\"ts\":42}\n\n"
  assert sse.frame(Delivery("ab12-8", DocDeleted("a.md", "u", 43)))
    == "id: ab12-8\nevent: doc.deleted\ndata: {\"path\":\"a.md\",\"actor\":\"u\",\"ts\":43}\n\n"
  assert sse.frame(Delivery(
      "ab12-9",
      event.DocMoved("a.md", "b/a.md", "f00d", "u", 44),
    ))
    == "id: ab12-9\nevent: doc.moved\ndata: {\"from\":\"a.md\",\"to\":\"b/a.md\",\"rev\":\"f00d\",\"actor\":\"u\",\"ts\":44}\n\n"
  // A line break in a value cannot split the frame.
  let frame =
    sse.frame(Delivery("ab12-9", WorkspaceChanged("a\nb", "u\r\n\r\nid: x", 44)))
  assert list.length(string.split(frame, "\n")) == 5
  assert sse.keepalive == ": keepalive\n\n"
  let req = request.new() |> request.set_header("last-event-id", " ab12-7 ")
  assert sse.last_event_id(req) == Some("ab12-7")
  assert sse.last_event_id(
      request.new() |> request.set_query([#("last_event_id", "q-1")]),
    )
    == Some("q-1")
  assert sse.last_event_id(request.new()) == None
}

/// A successful document commit wakes a subscriber so it can read the root.
pub fn published_document_changes_reach_subscribers_test() {
  let services = support.services()
  let login = support.sign_in(services, 1, "lin")
  let ctx = support.ctx(services, login)
  let assert Ok(ws) = workspace.create_sync(ctx, "Live", "live_workspace")
  let assert Ok(actor) = context.sync_actor(ctx)
  let inbox = process.new_subject()
  let assert Ok(_) =
    hubs.subscribe(
      services.events,
      ws.id,
      process.self(),
      process.send(inbox, _),
      None,
    )
  let current = fn() {
    let assert Ok(view) =
      state.current(services.storage, ws.id, actor, account.Member)
    view
  }
  let write = fn(view, key, body, versions) {
    sim.request(http.Put, "/api/v1/workspaces/" <> ws.id <> "/doc")
    |> sim.header("cookie", session.access_cookie <> "=" <> login.access)
    |> sim.json_body(
      json.object([
        #("path", json.string("live.md")),
        #("content", json.string(body)),
        #(
          "sync",
          json.object([
            #("cursor", head.cursor_json(state.cursor(view))),
            #("idempotency_key", json.string(key)),
            #("object_id", json.string("live_note")),
            #("parent_id", json.null()),
            #("members_rev", json.int(state.members_rev(view))),
            ..versions
          ]),
        ),
      ]),
    )
    |> router.handle(services)
  }

  let initial = current()
  let created = write(initial, "create", "one\r\n", [])
  assert created.status == 200 || created.status == 201
  let assert Ok(Delivery(event: WorkspaceChanged("sync", _, _), ..)) =
    process.receive(inbox, 2000)
  let first = current()
  let assert Ok(doc) = state.at_path(first, "live.md")
  assert state.body(first, doc.id) == Ok(<<"one\r\n">>)

  let versions = [
    #("generation", json.int(doc.generation)),
    #("content_rev", json.int(doc.content_rev)),
    #("share_rev", json.int(doc.share_rev)),
  ]
  assert write(first, "edit", "two\n", versions).status == 200
  let assert Ok(Delivery(event: WorkspaceChanged("sync", _, _), ..)) =
    process.receive(inbox, 2000)
  assert state.body(current(), doc.id) == Ok(<<"two\n">>)
  assert write(first, "stale", "stale\n", versions).status == 409
  assert drain(inbox) == []
  assert state.body(current(), doc.id) == Ok(<<"two\n">>)
}

// --- over a real socket --------------------------------------------------------

@external(erlang, "kozo_events_test_ffi", "open")
fn open(port: Int, request: String) -> Socket

@external(erlang, "kozo_events_test_ffi", "read_until")
fn read_until(
  socket: Socket,
  marker: String,
  timeout_ms: Int,
) -> Result(String, String)

@external(erlang, "kozo_events_test_ffi", "close")
fn close(socket: Socket) -> Nil

type Socket

pub fn the_stream_carries_events_keepalives_and_resyncs_test() {
  let h = hub()
  let port_inbox = process.new_subject()
  let assert Ok(_) =
    mist.new(
      mist_adapter.handler(fn(req) {
        case request.path_segments(req) {
          ["short"] ->
            sse.stream(
              req,
              fn(pid, send, seen) { hub.subscribe(h, pid, send, seen) },
              15_000,
              id.now_ms() + 50,
            )
          ["events"] ->
            sse.stream(
              req,
              fn(pid, send, seen) { hub.subscribe(h, pid, send, seen) },
              40,
              id.now_ms() + 60_000,
            )
          _ ->
            response.new(404)
            |> response.set_body(transport.Bytes(bytes_tree.new()))
        }
      }),
    )
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(port_inbox, port) })
    |> mist.start
  let assert Ok(port) = process.receive(port_inbox, 2000)

  let short = open(port, "GET /short HTTP/1.1\r\nhost: localhost\r\n\r\n")
  let assert Ok(ended) = read_until(short, "\r\n0\r\n\r\n", 2000)
  assert string.starts_with(ended, "HTTP/1.1 200")
  close(short)
  wait_for(fn() { hub.subscriber_count(h) == 0 })

  let client =
    open(
      port,
      "GET /events HTTP/1.1\r\nhost: localhost\r\naccept: text/event-stream\r\n\r\n",
    )
  let assert Ok(head) = read_until(client, ": keepalive\n\n", 2000)
  assert string.starts_with(head, "HTTP/1.1 200")
  assert string.contains(
    string.lowercase(head),
    "content-type: text/event-stream",
  )
  wait_for(fn() { hub.subscriber_count(h) == 1 })
  hub.publish(h, changed(1))
  hub.publish(h, changed(2))
  let assert Ok(body) =
    read_until(client, "event: doc.changed\ndata: {\"path\":\"d2.md\"", 2000)
  assert string.contains(body, "event: doc.changed\ndata: {\"path\":\"d1.md\"")
  let assert Ok(#(_, after)) = string.split_once(body, "id: ")
  let assert Ok(#(first_id, _)) = string.split_once(after, "\n")
  // Keepalives keep coming while nothing happens.
  let assert Ok(_) = read_until(client, ": keepalive\n\n", 2000)
  // The client goes away: the hub notices at the next write.
  close(client)
  wait_for(fn() { hub.subscriber_count(h) == 0 })

  // Reconnecting with Last-Event-ID gets a resync, not what was missed, then
  // what is new.
  hub.publish(h, changed(3))
  let client =
    open(
      port,
      "GET /events HTTP/1.1\r\nhost: localhost\r\nlast-event-id: "
        <> first_id
        <> "\r\n\r\n",
    )
  let assert Ok(resync) =
    read_until(
      client,
      "event: workspace.changed\ndata: {\"reason\":\"resync\"",
      2000,
    )
  assert !string.contains(resync, "\"path\":\"d")
  hub.publish(h, changed(4))
  let assert Ok(_) = read_until(client, "\"path\":\"d4.md\"", 2000)
  close(client)
}
