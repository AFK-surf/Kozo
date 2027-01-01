//// The event hub of one workspace: a small OTP process that numbers events
//// and sends each to every subscriber.  Subscribers are monitored, so one
//// that dies is forgotten.  Nothing is kept for later: a subscriber that
//// comes back (with a `Last-Event-ID`) is told to load again, as from any
//// other instance's hub, and every Kozo client loads again on reconnecting.

import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import kozo/events/event.{type Event}
import kozo/store/id

/// An event with its SSE id, its sequence number in this hub.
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
  Gone(process.Down)
  Count(reply: Subject(Int))
  Stop
}

type Subscriber {
  Subscriber(pid: Pid, send: fn(Delivery) -> Nil, monitor: process.Monitor)
}

type State {
  State(
    self: Hub,
    on_idle: fn(Hub) -> Nil,
    /// The sequence number of the last event published.
    last: Int,
    subscribers: List(Subscriber),
  )
}

/// Start a hub, linked to the caller.
pub fn start() -> Result(actor.Started(Hub), actor.StartError) {
  start_with_idle(fn(_) { Nil })
}

pub fn start_with_idle(
  on_idle: fn(Hub) -> Nil,
) -> Result(actor.Started(Hub), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(Gone)
    actor.initialised(State(Hub(self), on_idle, last: 0, subscribers: []))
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
/// only pass the delivery on).  With the id of an event the subscriber saw
/// (it is reconnecting and may have missed some), a single
/// `workspace.changed` with reason `resync` first says to load again.
/// The subscription ends when `pid` dies.
pub fn subscribe(
  hub: Hub,
  pid: Pid,
  send: fn(Delivery) -> Nil,
  last_event_id: Option(String),
) -> Nil {
  process.call(hub.subject, 5000, Subscribe(pid, send, last_event_id, _))
}

pub fn subscriber_count(hub: Hub) -> Int {
  process.call(hub.subject, 5000, Count)
}

pub fn stop(hub: Hub) -> Nil {
  process.send(hub.subject, Stop)
}

pub fn owner(hub: Hub) -> Result(Pid, Nil) {
  process.subject_owner(hub.subject)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Publish(event) -> {
      let sequence = state.last + 1
      let delivery = Delivery(int.to_string(sequence), event)
      list.each(state.subscribers, fn(s) { s.send(delivery) })
      actor.continue(State(..state, last: sequence))
    }
    Subscribe(pid:, send:, last_event_id:, done:) -> {
      let state = drop(state, pid)
      case last_event_id {
        None -> Nil
        Some(_) ->
          send(Delivery(
            int.to_string(state.last),
            event.WorkspaceChanged("resync", "", id.now_ms()),
          ))
      }
      let subscriber = Subscriber(pid:, send:, monitor: process.monitor(pid))
      process.send(done, Nil)
      actor.continue(
        State(..state, subscribers: [subscriber, ..state.subscribers]),
      )
    }
    Gone(process.ProcessDown(pid:, ..)) -> {
      let state = drop(state, pid)
      case state.subscribers {
        [] -> state.on_idle(state.self)
        _ -> Nil
      }
      actor.continue(state)
    }
    Gone(process.PortDown(..)) -> actor.continue(state)
    Stop -> actor.stop()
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
