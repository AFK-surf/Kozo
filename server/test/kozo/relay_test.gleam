//// Live events between instances through Redis (`kozo/events/relay`): two
//// sets of hubs, as two replicas have, on a real Redis (`KOZO_TEST_REDIS_URL`,
//// required in CI), and what happens without one.

import envoy
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/events/event.{type Event, DocChanged, DocMoved, WorkspaceChanged}
import kozo/events/hub.{type Delivery}
import kozo/events/hubs.{type Hubs}
import kozo/events/relay.{type Relay}
import kozo/index/redis
import kozo/store/id
import kozo/support

fn replica(settings: redis.Settings) -> #(Hubs, Relay) {
  let assert Ok(client) = redis.start(settings)
  let r = relay.new(client, fn() { redis.start(settings) })
  let assert Ok(started) = hubs.start(Some(r))
  #(started.data, r)
}

fn listen(h: Hubs, ws: String) -> Subject(Delivery) {
  let inbox = process.new_subject()
  let assert Ok(_) =
    hubs.subscribe(h, ws, process.self(), process.send(inbox, _), None)
  inbox
}

fn next(inbox: Subject(Delivery)) -> Event {
  let assert Ok(d) = process.receive(inbox, 5000)
  d.event
}

fn with_real_redis(name: String, run: fn(redis.Settings) -> Nil) -> Nil {
  case envoy.get("KOZO_TEST_REDIS_URL") {
    Error(_) -> {
      assert envoy.get("KOZO_TEST_REDIS_REQUIRED") != Ok("1")
        && envoy.get("GITHUB_ACTIONS") != Ok("true")
        as "a real Redis is required here (CI) but KOZO_TEST_REDIS_URL is not set"
      io.println_error("skipped " <> name <> ": no KOZO_TEST_REDIS_URL")
    }
    Ok(url) -> {
      let assert Ok(settings) = redis.parse_url(url)
      run(settings)
    }
  }
}

/// Whether the reader of `r` has its connection (named after it).
fn reading(r: Relay) -> Bool {
  wait_until(
    fn() { redis.command(r.client, ["PING"]) == Ok(redis.Simple("PONG")) },
    300,
  )
  let assert Ok(redis.Bulk(clients)) =
    redis.command(r.client, ["CLIENT", "LIST"])
  string.contains(clients, "name=kozo-relay-" <> r.origin <> " ")
}

pub fn events_reach_the_other_instance_once_test() {
  use settings <- with_real_redis("events_reach_the_other_instance_once_test")
  let ws = "ws_relay_" <> support.unique()
  let #(a, a_relay) = replica(settings)
  let #(b, _) = replica(settings)
  assert !reading(a_relay)

  // A listens: its reader starts; anything published after it is read.
  let inbox = listen(a, ws)
  // Named once it knows where it starts: anything added after is read.
  wait_until(fn() { reading(a_relay) }, 250)

  // B's events reach A, in order.
  let changed = DocChanged("notes/a.md", "r1", "lin", 1)
  let moved = DocMoved("notes/a.md", "notes/b.md", "r2", "lin", 2)
  hubs.publish(b, ws, changed)
  hubs.publish(b, ws, moved)
  assert next(inbox) == changed
  assert next(inbox) == moved

  // A's own event reaches its listener once: B's marker, added to the stream
  // after it, comes next, so no copy of A's own was read in between.
  let own = DocChanged("notes/own.md", "r3", "lin", 3)
  let marker = WorkspaceChanged("marker", "lin", 4)
  hubs.publish(a, ws, own)
  hubs.publish(b, ws, marker)
  assert next(inbox) == own
  assert next(inbox) == marker

  // Another workspace's event, for which A has no hub: dropped, and A's
  // listener of `ws` hears nothing of it.
  hubs.publish(b, ws <> "_other", changed)
  hubs.publish(b, ws, marker)
  assert next(inbox) == marker
}

pub fn the_reader_ends_with_its_last_listener_test() {
  use settings <- with_real_redis("the_reader_ends_with_its_last_listener_test")
  let ws = "ws_relay_" <> support.unique()
  let #(a, a_relay) = replica(settings)
  let done = process.new_subject()
  let listener =
    process.spawn_unlinked(fn() {
      let _ = listen(a, ws)
      process.send(done, Nil)
      process.sleep_forever()
    })
  let assert Ok(Nil) = process.receive(done, 6000)
  wait_until(fn() { reading(a_relay) }, 250)
  process.kill(listener)
  // The reader notices within one blocking read (3 s), and ends its client.
  wait_until(fn() { !reading(a_relay) }, 300)
}

pub fn a_workspace_hub_is_reclaimed_and_recreated_test() {
  let assert Ok(started) = hubs.start(None)
  let h = started.data
  let ws = "ws_relay_fixture"
  let ready = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      let assert Ok(old) =
        hubs.subscribe(h, ws, process.self(), fn(_) { Nil }, None)
      let done = process.new_subject()
      process.send(ready, #(old, done))
      process.receive_forever(done)
    })
  let assert Ok(#(old, done)) = process.receive(ready, 2000)
  let assert Ok(pid) = hub.owner(old)
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  assert hubs.listening(h)
  process.send(done, Nil)
  assert process.selector_receive(selector, 2000) == Ok(Nil)
  assert !hubs.listening(h)
  let inbox = listen(h, ws)
  let changed = WorkspaceChanged("new", "", 42)
  hubs.publish(h, ws, changed)
  assert next(inbox) == changed
}

pub fn a_redis_that_is_away_never_holds_up_publishing_test() {
  // Nothing listens on this port.
  let assert Ok(settings) = redis.parse_url("redis://127.0.0.1:1")
  let #(a, _) = replica(settings)
  let ws = "ws_relay_" <> support.unique()
  let inbox = listen(a, ws)
  let changed = DocChanged("notes/a.md", "r1", "lin", 1)
  let t = id.now_ms()
  list.each(support.seq(1, 100), fn(_) { hubs.publish(a, ws, changed) })
  assert id.now_ms() - t < 1000
  assert next(inbox) == changed
}

pub fn without_redis_there_is_no_relay_test() {
  let assert Ok(started) = hubs.start(None)
  let ws = "ws_relay_" <> support.unique()
  let inbox = listen(started.data, ws)
  hubs.publish(started.data, ws, WorkspaceChanged("x", "lin", 1))
  assert next(inbox) == WorkspaceChanged("x", "lin", 1)
}

pub fn events_round_trip_as_json_test() {
  [
    DocChanged("a.md", "r", "u", 1),
    DocMoved("a.md", "b.md", "r", "u", 2),
    event.DocDeleted("a.md", "u", 3),
    event.FolderMoved("x", "y", "u", 4),
    event.FolderDeleted("x", "u", 5),
    WorkspaceChanged("import", "u", 6),
  ]
  |> list.each(fn(e) {
    let data = event.to_json(e) |> json_string
    assert event.from_json(event.name(e), data) == Ok(e)
  })
  assert event.from_json("doc.unknown", "{}") == Error(Nil)
  assert event.from_json("doc.changed", "{\"path\":1}") == Error(Nil)
}

fn json_string(j: json.Json) -> String {
  json.to_string(j)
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
