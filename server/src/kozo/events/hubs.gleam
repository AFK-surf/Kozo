//// The event hubs of this server process, one per workspace, started when a
//// listener arrives and stopped when the last listener leaves.  They are not state to
//// keep: a hub holds only its current listeners, and a listener that
//// reconnects is told to resync.
////
//// With a relay (`KOZO_REDIS_URL`, `kozo/events/relay`), what is published
//// here also goes to the other instances, and while this process has
//// listeners one reader gives them what the others published.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import kozo/events/event.{type Event}
import kozo/events/hub.{type Delivery, type Hub}
import kozo/events/relay.{type Relay}

pub opaque type Hubs {
  Hubs(subject: Subject(Message), relay: Option(Relay))
}

type Message {
  Subscribe(
    workspace_id: String,
    pid: Pid,
    send: fn(Delivery) -> Nil,
    seen: Option(String),
    reply: Subject(Result(Hub, Nil)),
  )
  Idle(workspace_id: String, hub: Hub)
  /// An event for a hub that is here, never a new one.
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
  )
}

pub fn start(
  relay: Option(Relay),
) -> Result(actor.Started(Hubs), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    actor.initialised(State(self, dict.new(), relay, None))
    |> actor.returning(Hubs(self, relay))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Subscribe(workspace_id:, pid:, send:, seen:, reply:) -> {
      let #(state, found) = hub_of(state, workspace_id)
      case found {
        Ok(hub) -> hub.subscribe(hub, pid, send, seen)
        Error(_) -> Nil
      }
      process.send(reply, found)
      actor.continue(reading(state))
    }
    Idle(workspace_id:, hub: idle) ->
      case dict.get(state.hubs, workspace_id) {
        Ok(current) if current == idle -> {
          case hub.subscriber_count(current) {
            0 -> {
              hub.stop(current)
              actor.continue(
                State(..state, hubs: dict.delete(state.hubs, workspace_id)),
              )
            }
            _ -> actor.continue(state)
          }
        }
        _ -> actor.continue(state)
      }
    Forward(workspace_id:, event:) -> {
      case dict.get(state.hubs, workspace_id) {
        Ok(found) -> hub.publish(found, event)
        Error(_) -> Nil
      }
      actor.continue(state)
    }
    KeepGoing(reply:) -> {
      let going = dict.size(state.hubs) > 0
      process.send(reply, going)
      case going {
        True -> actor.continue(state)
        False -> actor.continue(State(..state, reader: None))
      }
    }
  }
}

fn hub_of(state: State, workspace_id: String) -> #(State, Result(Hub, Nil)) {
  case dict.get(state.hubs, workspace_id) {
    Ok(found) -> #(state, Ok(found))
    Error(_) ->
      case
        hub.start_with_idle(fn(hub) {
          process.send(state.self, Idle(workspace_id, hub))
        })
      {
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

/// Register the connection and start its hub in one coordinator message.
pub fn subscribe(
  hubs: Hubs,
  workspace_id: String,
  pid: Pid,
  send: fn(Delivery) -> Nil,
  seen: Option(String),
) -> Result(Hub, Nil) {
  process.call(hubs.subject, 5000, Subscribe(workspace_id, pid, send, seen, _))
}

/// Publish to a workspace's listeners in this process, and to the other
/// instances when there is a relay.  Never fails or waits for the caller: an
/// event that cannot be delivered is one a listener resyncs over.
pub fn publish(hubs: Hubs, workspace_id: String, event: Event) -> Nil {
  process.send(hubs.subject, Forward(workspace_id, event))
  case hubs.relay {
    Some(r) -> relay.publish(r, workspace_id, event)
    None -> Nil
  }
}

/// Whether any workspace still has a listener, asked by the relay reader.
pub fn listening(hubs: Hubs) -> Bool {
  process.call(hubs.subject, 5000, KeepGoing)
}
