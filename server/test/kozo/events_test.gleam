//// The workspace event hub and its SSE stream.

import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/doc/service
import kozo/events/event.{DocChanged, DocDeleted, WorkspaceChanged}
import kozo/events/hub.{type Delivery, type Hub, Delivery}
import kozo/events/sse
import kozo/http/mist_adapter
import kozo/http/transport
import kozo/mem_storage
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

/// The document service publishes through the hub.
pub fn document_changes_reach_subscribers_test() {
  let h = hub()
  let #(_, storage) = mem_storage.new()
  let ws =
    service.workspace("events-test", storage, hub.publish(h, _), fn(_) {
      Ok(Nil)
    })
  let inbox = listen(h, None)
  let assert Ok(doc) =
    service.create(ws, "", "Live", "one\n", None, [], "user:1")
  let assert Ok(edited) =
    service.edit(ws, doc.path, [service.Edit("one", "two")], None, "agent:7")
  let assert Ok(_) = service.move(ws, doc.path, "kept/", "user:1")
  let assert Ok(_) = service.delete(ws, "kept/live.md", "user:1")
  let assert [
    DocChanged("live.md", rev1, "user:1", _),
    WorkspaceChanged("doc.created", "user:1", _),
    DocChanged("live.md", rev2, "agent:7", _),
    event.DocMoved("live.md", "kept/live.md", rev3, "user:1", _),
    WorkspaceChanged("doc.moved", "user:1", _),
    DocDeleted("kept/live.md", "user:1", _),
    WorkspaceChanged("doc.deleted", "user:1", _),
  ] = list.map(drain(inbox), fn(d) { d.event })
  assert rev1 == doc.rev && rev2 == edited.rev && rev3 == edited.rev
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
          ["events"] -> sse.stream(req, h, 40)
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
