//// Share records in the control plane (AGENTS.md §1.1): one entity per token
//// for the public routes, and one per workspace listing its shares.

import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import kozo/share/share.{type Shares, Shares}
import kozo/store/control.{type Control}
import kozo/store/model.{type Share}

/// Tokens name files: 32 URL-safe characters and nothing else.
fn valid(token: String) -> Bool {
  string.length(token) == 32
  && list.all(string.to_graphemes(token), string.contains(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
    _,
  ))
}

fn get(c: Control, token: String) -> Result(Share, Nil) {
  case valid(token) {
    False -> Error(Nil)
    True ->
      case control.read(c, model.share_path(token), model.share_decoder()) {
        Ok(Some(found)) -> Ok(found)
        _ -> Error(Nil)
      }
  }
}

/// Change a workspace's list of shares, one change at a time in this node.
fn update_list(
  c: Control,
  workspace_id: String,
  change: fn(List(Share)) -> List(Share),
) -> Result(Nil, String) {
  control.update(
    c,
    model.workspace_shares_path(workspace_id),
    model.shares_decoder(),
    model.shares_to_json,
    string.inspect,
    fn(current) { Ok(#(control.Put(change(option.unwrap(current, []))), Nil)) },
  )
}

pub fn shares(c: Control) -> Shares {
  Shares(
    // Listed first: a crash in between leaves a listed share that answers
    // 404 and can be revoked, never a live link that nobody can see.
    put: fn(new) {
      use _ <- result.try(
        update_list(c, new.workspace_id, fn(all) {
          [new, ..list.filter(all, fn(s) { s.token != new.token })]
        }),
      )
      control.write(c, model.share_path(new.token), model.share_to_json(new))
      |> result.map_error(string.inspect)
    },
    get: get(c, _),
    // The link dies first, then leaves the list.
    delete: fn(token) {
      case get(c, token) {
        Error(_) -> Ok(Nil)
        Ok(found) -> {
          use _ <- result.try(
            control.remove(c, model.share_path(token))
            |> result.map_error(string.inspect),
          )
          update_list(c, found.workspace_id, fn(all) {
            list.filter(all, fn(s) { s.token != token })
          })
        }
      }
    },
    of_workspace: fn(workspace_id) {
      case
        control.read(
          c,
          model.workspace_shares_path(workspace_id),
          model.shares_decoder(),
        )
      {
        Ok(Some(all)) ->
          list.sort(all, fn(a, b) { string.compare(a.path, b.path) })
        Ok(None) | Error(_) -> []
      }
    },
  )
}
