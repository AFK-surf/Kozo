//// Discovery records reserve a token permanently. An ordinary share can
//// retire its reservation, and a workspace determines the active target.

import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import kozo/auth/problem.{type Problem, Missing}
import kozo/store/control.{type Control}
import kozo/store/id
import kozo/store/model.{type Share, Share}
import kozo/sync/model as sync

type Locator {
  Locator(record: Share, claim: Option(String), retired: Bool)
}

fn valid(token: String) -> Bool {
  string.length(token) == 32
  && list.all(string.to_graphemes(token), string.contains(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_",
    _,
  ))
}

pub fn read(c: Control, token: String) -> Result(Share, Problem) {
  let gone = Missing("no such share")
  use _ <- result.try(case valid(token) {
    True -> Ok(Nil)
    False -> Error(gone)
  })
  use found <- result.try(
    control.read(c, model.share_path(token), decoder())
    |> result.map_error(problem.storage_problem),
  )
  case found {
    Some(found) if found.record.token == token && !found.retired ->
      Ok(found.record)
    _ -> Error(gone)
  }
}

pub fn reserve_ordinary(c: Control, record: Share) -> Result(Nil, Problem) {
  reserve(c, Locator(record, None, False))
}

/// Retire the link before removing it from the workspace list. A stale
/// list from an ordinary backend can no longer make the token work again.
pub fn retire_ordinary(
  c: Control,
  workspace_id: String,
  token: String,
) -> Result(Nil, Problem) {
  let gone = Missing("no such share")
  use _ <- result.try(case valid(token) {
    True -> Ok(Nil)
    False -> Error(gone)
  })
  control.update(
    c,
    model.share_path(token),
    decoder(),
    encode,
    problem.storage_problem,
    fn(found) {
      case found {
        None -> Ok(#(control.Keep, Nil))
        Some(current)
          if current.record.token == token
          && current.record.workspace_id == workspace_id
          && current.claim == None
        ->
          case current.retired {
            True -> Ok(#(control.Keep, Nil))
            False -> Ok(#(control.Put(Locator(..current, retired: True)), Nil))
          }
        _ -> Error(gone)
      }
    },
  )
}

pub fn sync_token(
  namespace: String,
  workspace_id: String,
  actor_id: String,
  target: sync.Target,
  op_id: String,
  nonce: String,
) -> String {
  let claim = creation_claim(workspace_id, actor_id, target, op_id, nonce)
  let mac = crypto.hmac(<<claim:utf8>>, crypto.Sha256, <<namespace:utf8>>)
  let assert Ok(bytes) = bit_array.slice(mac, 0, 24)
  bit_array.base64_url_encode(bytes, False)
}

pub fn reserve_sync(
  c: Control,
  namespace: String,
  workspace_id: String,
  actor_id: String,
  target: sync.Target,
  op_id: String,
  nonce: String,
) -> Result(String, Problem) {
  let token =
    sync_token(namespace, workspace_id, actor_id, target, op_id, nonce)
  let claim = creation_claim(workspace_id, actor_id, target, op_id, nonce)
  let record = Share(token, workspace_id, "", actor_id, id.now_ms())
  use _ <- result.map(reserve(c, Locator(record, Some(claim), False)))
  token
}

fn creation_claim(
  workspace_id: String,
  actor_id: String,
  target: sync.Target,
  op_id: String,
  nonce: String,
) -> String {
  json.array(
    [
      json.string("kozo.public-share.v1"),
      json.string(workspace_id),
      json.string(actor_id),
      json.string(target.id),
      json.int(target.generation),
      json.string(op_id),
      json.string(nonce),
    ],
    fn(value) { value },
  )
  |> json.to_string
  |> id.sha256_hex
}

fn reserve(c: Control, next: Locator) -> Result(Nil, Problem) {
  let record = next.record
  use _ <- result.try(
    case valid(record.token) && model.valid_workspace_id(record.workspace_id) {
      True -> Ok(Nil)
      False -> Error(problem.Invalid("invalid share locator"))
    },
  )
  control.update(
    c,
    model.share_path(record.token),
    decoder(),
    encode,
    problem.storage_problem,
    fn(found) {
      case found, next.claim {
        None, _ -> Ok(#(control.Put(next), Nil))
        Some(current), Some(claim)
          if current.claim == Some(claim)
          && !current.retired
          && current.record.token == record.token
          && current.record.workspace_id == record.workspace_id
          && current.record.created_by == record.created_by
        -> Ok(#(control.Keep, Nil))
        _, _ -> Error(problem.Conflict("share token was already reserved"))
      }
    },
  )
}

fn decoder() -> decode.Decoder(Locator) {
  use record <- decode.then(model.share_decoder())
  use claim <- decode.optional_field(
    "creation_claim",
    None,
    decode.map(decode.string, Some),
  )
  use retired <- decode.optional_field("retired", False, decode.bool)
  decode.success(Locator(record, claim, retired))
}

fn encode(locator: Locator) -> json.Json {
  case locator.retired, locator.claim {
    True, _ ->
      json.object([
        #("retired", json.bool(True)),
        ..model.share_fields(locator.record)
      ])
    False, None -> model.share_to_json(locator.record)
    False, Some(claim) ->
      json.object([
        #("creation_claim", json.string(claim)),
        ..model.share_fields(locator.record)
      ])
  }
}
