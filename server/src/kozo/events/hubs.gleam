//// The event hubs of this server process, one per workspace, started when a
//// workspace is first published to or listened on.  They are not state to
//// keep: a hub holds only what its current listeners may have missed, and a
//// listener that reconnects to a process without its hub is told to resync.

import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import kozo/events/event.{type Event}
import kozo/events/hub.{type Hub}

pub opaque type Hubs {
  Hubs(subject: Subject(Message))
}

type Message {
  Get(workspace_id: String, reply: Subject(Result(Hub, Nil)))
}

pub fn start() -> Result(actor.Started(Hubs), actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    actor.initialised(dict.new())
    |> actor.returning(Hubs(self))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
}

fn handle(
  hubs: Dict(String, Hub),
  message: Message,
) -> actor.Next(Dict(String, Hub), Message) {
  let Get(workspace_id:, reply:) = message
  case dict.get(hubs, workspace_id) {
    Ok(found) -> {
      process.send(reply, Ok(found))
      actor.continue(hubs)
    }
    Error(_) ->
      case hub.start(hub.default_capacity) {
        Ok(started) -> {
          process.send(reply, Ok(started.data))
          actor.continue(dict.insert(hubs, workspace_id, started.data))
        }
        Error(_) -> {
          process.send(reply, Error(Nil))
          actor.continue(hubs)
        }
      }
  }
}

/// The hub of a workspace.
pub fn of(hubs: Hubs, workspace_id: String) -> Result(Hub, Nil) {
  process.call(hubs.subject, 5000, Get(workspace_id, _))
}

/// Publish to a workspace's listeners in this process.  Never fails the
/// caller: an event that cannot be delivered is one a listener resyncs over.
pub fn publish(hubs: Hubs, workspace_id: String, event: Event) -> Nil {
  case of(hubs, workspace_id) {
    Ok(found) -> hub.publish(found, event)
    Error(_) -> Nil
  }
}
