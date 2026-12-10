//// The event hubs of this server process, one per workspace, started when a
//// workspace is first published to or listened on.  They are not state to
//// keep: a hub holds only what its current listeners may have missed, and a
//// listener that reconnects to a process without its hub is told to resync.
////
//// With a relay (`KOZO_REDIS_URL`, `kozo/events/relay`), what is published
//// here also goes to the other instances, and while this process has
//// listeners one reader gives them what the others published.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import kozo/events/event.{type Event}
import kozo/events/hub.{type Hub}
import kozo/events/relay.{type Relay}

pub opaque type Hubs {
  Hubs(subject: Subject(Message), relay: Option(Relay))
}

type Message {
  Get(workspace_id: String, reply: Subject(Result(Hub, Nil)))
  /// `Get`, and the reader started if there is none.
  Listen(workspace_id: String, reply: Subject(Result(Hub, Nil)))
  /// Another instance's event: for a hub that is here, never a new one.
  Forward(workspace_id: String, event: Event)
  /// The reader asks whether anyone still listens; it ends on `False`.
  KeepGoing(reply: Subject(Bool))
}

type State {
  State(
    self: Subject(Message),
    hubs: Dict(String, Hub),
    relay: Option(Relay),
    reader: Option(Pid),
    /// A `Listen` since the reader last asked: its listener may not have
    /// subscribed yet (the SSE response is still being started).
    listened: Bool,
  )
}

pub fn start(
  relay: Option(Relay),
) -> Result(actor.Started(Hubs), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    actor.initialised(State(self, dict.new(), relay, None, False))
    |> actor.returning(Hubs(self, relay))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Get(workspace_id:, reply:) -> {
      let #(state, found) = hub_of(state, workspace_id)
      process.send(reply, found)
      actor.continue(state)
    }
    Listen(workspace_id:, reply:) -> {
      let #(state, found) = hub_of(state, workspace_id)
      process.send(reply, found)
      actor.continue(reading(State(..state, listened: True)))
    }
    Forward(workspace_id:, event:) -> {
      case dict.get(state.hubs, workspace_id) {
        Ok(found) -> hub.publish(found, event)
        Error(_) -> Nil
      }
      actor.continue(state)
    }
    KeepGoing(reply:) -> {
      let listeners =
        dict.values(state.hubs)
        |> list.fold(0, fn(n, h) { n + hub.subscriber_count(h) })
      let going = listeners > 0 || state.listened
      process.send(reply, going)
      case going {
        True -> actor.continue(State(..state, listened: False))
        False -> actor.continue(State(..state, reader: None))
      }
    }
  }
}

fn hub_of(state: State, workspace_id: String) -> #(State, Result(Hub, Nil)) {
  case dict.get(state.hubs, workspace_id) {
    Ok(found) -> #(state, Ok(found))
    Error(_) ->
      case hub.start(hub.default_capacity) {
        Ok(started) -> #(
          State(
            ..state,
            hubs: dict.insert(state.hubs, workspace_id, started.data),
          ),
          Ok(started.data),
        )
        Error(_) -> #(state, Error(Nil))
      }
  }
}

/// The reader running, when there is a relay: one per process, ended by
/// itself once no one listens (`KeepGoing`).
fn reading(state: State) -> State {
  let alive = case state.reader {
    Some(pid) -> process.is_alive(pid)
    None -> False
  }
  case state.relay, alive {
    Some(r), False -> {
      let self = state.self
      let pid =
        process.spawn_unlinked(fn() {
          relay.read(
            r,
            fn(ws, ev) { process.send(self, Forward(ws, ev)) },
            fn() { listening(Hubs(self, None)) },
          )
        })
      State(..state, reader: Some(pid))
    }
    _, _ -> state
  }
}

/// The hub of a workspace.
pub fn of(hubs: Hubs, workspace_id: String) -> Result(Hub, Nil) {
  process.call(hubs.subject, 5000, Get(workspace_id, _))
}

/// The hub of a workspace for a listener: with a relay, this process reads
/// what the other instances publish while it has listeners.
pub fn listen(hubs: Hubs, workspace_id: String) -> Result(Hub, Nil) {
  process.call(hubs.subject, 5000, Listen(workspace_id, _))
}

/// Publish to a workspace's listeners in this process, and to the other
/// instances when there is a relay.  Never fails or waits for the caller: an
/// event that cannot be delivered is one a listener resyncs over.
pub fn publish(hubs: Hubs, workspace_id: String, event: Event) -> Nil {
  case of(hubs, workspace_id) {
    Ok(found) -> hub.publish(found, event)
    Error(_) -> Nil
  }
  case hubs.relay {
    Some(r) -> relay.publish(r, workspace_id, event)
    None -> Nil
  }
}

/// Whether anyone listens in this process, or has just asked to (`listen`,
/// whose listener may not have subscribed yet); asked by the reader, at most
/// every 3 s, which ends on `False`.
pub fn listening(hubs: Hubs) -> Bool {
  process.call(hubs.subject, 5000, KeepGoing)
}
