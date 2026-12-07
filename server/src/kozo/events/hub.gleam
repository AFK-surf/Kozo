//// The event hub of one workspace: a small OTP process that numbers events,
//// keeps the most recent ones for `Last-Event-ID`, and sends each to every
//// subscriber.  Subscribers are monitored, so one that dies is forgotten.

import gleam/bit_array
import gleam/crypto
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import kozo/events/event.{type Event}

/// An event with its SSE id, `<epoch>-<sequence>`.  The epoch is new every
/// time the hub starts, so an id from before a restart is never mistaken for
/// a current one.
pub type Delivery {
  Delivery(id: String, event: Event)
}

pub opaque type Hub {
  Hub(subject: Subject(Message))
}

pub opaque type Message {
  Publish(event: Event)
  Subscribe(
    pid: Pid,
    send: fn(Delivery) -> Nil,
    last_event_id: Option(String),
    done: Subject(Nil),
  )
  Unsubscribe(pid: Pid)
  Gone(process.Down)
  Count(reply: Subject(Int))
}

type Subscriber {
  Subscriber(pid: Pid, send: fn(Delivery) -> Nil, monitor: process.Monitor)
}

type State {
  State(
    epoch: String,
    /// The sequence number of the last event published.
    last: Int,
    capacity: Int,
    /// Newest first, at most `capacity`.
    recent: List(#(Int, Event)),
    subscribers: List(Subscriber),
    now_ms: fn() -> Int,
  )
}

pub const default_capacity = 256

@external(erlang, "kozo_doc_ffi", "now_ms")
fn system_now_ms() -> Int

/// Start a hub that remembers the last `capacity` events, linked to the
/// caller.
pub fn start(capacity: Int) -> Result(actor.Started(Hub), actor.StartError) {
  let epoch =
    crypto.strong_random_bytes(6)
    |> bit_array.base16_encode
    |> string.lowercase
  actor.new_with_initialiser(1000, fn(self) {
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(Gone)
    actor.initialised(State(
      epoch:,
      last: 0,
      capacity: int.max(capacity, 1),
      recent: [],
      subscribers: [],
      now_ms: system_now_ms,
    ))
    |> actor.selecting(selector)
    |> actor.returning(Hub(self))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

/// Never blocks: safe to call from the workspace process.
pub fn publish(hub: Hub, event: Event) -> Nil {
  process.send(hub.subject, Publish(event))
}

/// From now on `send` gets every event, called in the hub's process (it must
/// only pass the delivery on).  With the id of the last event the subscriber
/// saw, the ones after it are sent first; when they are no longer all there,
/// a single `workspace.changed` with reason `resync` says to load again.
/// The subscription ends when `pid` dies.
pub fn subscribe(
  hub: Hub,
  pid: Pid,
  send: fn(Delivery) -> Nil,
  last_event_id: Option(String),
) -> Nil {
  process.call(hub.subject, 5000, Subscribe(pid, send, last_event_id, _))
}

pub fn unsubscribe(hub: Hub, pid: Pid) -> Nil {
  process.send(hub.subject, Unsubscribe(pid))
}

pub fn subscriber_count(hub: Hub) -> Int {
  process.call(hub.subject, 5000, Count)
}

fn id_of(state: State, sequence: Int) -> String {
  state.epoch <> "-" <> int.to_string(sequence)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Publish(event) -> {
      let sequence = state.last + 1
      let delivery = Delivery(id_of(state, sequence), event)
      list.each(state.subscribers, fn(s) { s.send(delivery) })
      actor.continue(
        State(
          ..state,
          last: sequence,
          recent: list.take(
            [#(sequence, event), ..state.recent],
            state.capacity,
          ),
        ),
      )
    }
    Subscribe(pid:, send:, last_event_id:, done:) -> {
      let state = drop(state, pid)
      case last_event_id {
        None -> Nil
        Some(seen) -> list.each(missed(state, seen), send)
      }
      let subscriber = Subscriber(pid:, send:, monitor: process.monitor(pid))
      process.send(done, Nil)
      actor.continue(
        State(..state, subscribers: [subscriber, ..state.subscribers]),
      )
    }
    Unsubscribe(pid) -> actor.continue(drop(state, pid))
    Gone(process.ProcessDown(pid:, ..)) -> actor.continue(drop(state, pid))
    Gone(process.PortDown(..)) -> actor.continue(state)
    Count(reply) -> {
      process.send(reply, list.length(state.subscribers))
      actor.continue(state)
    }
  }
}

fn drop(state: State, pid: Pid) -> State {
  let #(gone, kept) = list.partition(state.subscribers, fn(s) { s.pid == pid })
  list.each(gone, fn(s) { process.demonitor_process(s.monitor) })
  State(..state, subscribers: kept)
}

/// What a subscriber that last saw `seen` has to be sent.
fn missed(state: State, seen: String) -> List(Delivery) {
  let sequence =
    string.split_once(seen, "-")
    |> result.try(fn(parts) {
      case parts.0 == state.epoch {
        True -> int.parse(parts.1)
        False -> Error(Nil)
      }
    })
  let oldest = case list.last(state.recent) {
    Ok(#(n, _)) -> n
    Error(_) -> state.last + 1
  }
  case sequence {
    // Everything after it is still here (or nothing happened since).
    Ok(n) if n <= state.last && n >= oldest - 1 ->
      state.recent
      |> list.filter(fn(e) { e.0 > n })
      |> list.reverse
      |> list.map(fn(e) { Delivery(id_of(state, e.0), e.1) })
    // Another epoch, an id from the future, or a gap: start over.
    _ -> [
      Delivery(
        id_of(state, state.last),
        event.WorkspaceChanged("resync", "", state.now_ms()),
      ),
    ]
  }
}
