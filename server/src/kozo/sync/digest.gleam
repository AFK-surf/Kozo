//// v1 semantic batch digest. Positional arrays avoid object member ordering.
//// Strings are UTF-8 JSON with only the required escapes; no whitespace is
//// inserted between JSON tokens. The two batch identity fields are stored
//// separately from this immutable digest.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/sync/data
import kozo/sync/model

fn array(items: List(String)) -> String {
  "[" <> string.join(items, ",") <> "]"
}

pub fn encode(operations: List(model.Operation)) -> BitArray {
  let text =
    operations
    |> list.map(fn(op) {
      array([
        quote(op.op_id),
        array(list.map(op.dependencies, dependency)),
        command(op.command),
      ])
    })
    |> array
  <<text:utf8>>
}

pub fn digest(operations: List(model.Operation)) -> String {
  encode(operations) |> data.hash
}

fn dependency(value: model.Dependency) -> String {
  case value {
    model.Earlier(op_id) -> array([quote("op"), quote(op_id)])
    model.Revoked(key, digest, target) ->
      array([
        quote("revoked"),
        key_json(key),
        quote(digest),
        target_json(target),
      ])
  }
}

fn body(value: model.Body) -> String {
  case value {
    model.Inline(bytes) ->
      case bit_array.to_string(bytes) {
        Ok(text) -> array([quote("inline"), quote(text)])
        Error(_) ->
          array([
            quote("binary"),
            quote(bit_array.base64_encode(bytes, True)),
          ])
      }
    model.Staged(upload_id, sha256, size) ->
      array([
        quote("staged"),
        quote(upload_id),
        quote(sha256),
        int.to_string(size),
      ])
  }
}

fn target(value: model.Target) -> String {
  array([quote(value.id), int.to_string(value.generation)])
}

fn audience(value: model.Audience) -> String {
  array([int.to_string(value.members_rev), int.to_string(value.share_rev)])
}

fn command(value: model.Command) -> String {
  array(case value {
    model.CreateDocument(id, parent, name, bytes, visible) -> [
      quote("doc.create"),
      quote(id),
      target(parent),
      quote(name),
      body(bytes),
      audience(visible),
    ]
    model.CreateFolder(id, parent, name, visible) -> [
      quote("folder.create"),
      quote(id),
      target(parent),
      quote(name),
      audience(visible),
    ]
    model.Write(object, rev, bytes, visible) -> [
      quote("doc.write"),
      target(object),
      int.to_string(rev),
      body(bytes),
      audience(visible),
    ]
    model.WriteRenaming(object, rev, bytes, visible, location, name) -> [
      quote("doc.write"),
      target(object),
      int.to_string(rev),
      body(bytes),
      audience(visible),
      array([int.to_string(location), quote(name)]),
    ]
    model.ImportManifest(upload, key, sha256, parent, visible) -> [
      quote("import.manifest"),
      quote(upload),
      quote(key),
      quote(sha256),
      target(parent),
      audience(visible),
    ]
    model.Move(object, rev, parent, name, visible) -> [
      quote("move"),
      target(object),
      int.to_string(rev),
      target(parent),
      quote(name),
      audience(visible),
    ]
    model.Delete(object, location, content, tree, recursive) -> [
      quote("delete"),
      target(object),
      int.to_string(location),
      int.to_string(content),
      int.to_string(tree),
      boolean(recursive),
    ]
    model.Restore(object, parent, name, visible) -> [
      quote("restore"),
      target(object),
      target(parent),
      quote(name),
      audience(visible),
    ]
    model.Purge(object, rev) -> [
      quote("purge"),
      target(object),
      int.to_string(rev),
    ]
    model.PublishAsset(upload, sha256, ext, document, visible) -> [
      quote("asset.publish"),
      quote(upload),
      quote(sha256),
      quote(ext),
      case document {
        None -> "null"
        Some(item) -> target(item)
      },
      audience(visible),
    ]
    model.RemoveAsset(sha256, ext, force) -> [
      quote("asset.remove"),
      quote(sha256),
      quote(ext),
      boolean(force),
    ]
    model.OpenShare(object, token, rev, visible) -> [
      quote("share.create"),
      target(object),
      quote(token),
      int.to_string(rev),
      audience(visible),
    ]
    model.RevokeShare(token, object, rev) -> [
      quote("share.revoke"),
      quote(token),
      target(object),
      int.to_string(rev),
    ]
    model.RenameWorkspace(name, rev) -> [
      quote("workspace.rename"),
      quote(name),
      int.to_string(rev),
    ]
    model.RemoveWorkspace(rev) -> [
      quote("workspace.remove"),
      int.to_string(rev),
    ]
  })
}

fn key_json(key: model.BatchKey) -> String {
  case key {
    model.Replica(id, number) ->
      "{\"replica_id\":"
      <> quote(id)
      <> ",\"batch_id\":"
      <> int.to_string(number)
      <> "}"
    model.Idempotent(key) -> "{\"key\":" <> quote(key) <> "}"
  }
}

fn target_json(target: model.Target) -> String {
  "{\"id\":"
  <> quote(target.id)
  <> ",\"generation\":"
  <> int.to_string(target.generation)
  <> "}"
}

fn boolean(value: Bool) -> String {
  case value {
    True -> "true"
    False -> "false"
  }
}

/// Mirror the shared client's byte-level JSON spelling. Use lowercase
/// Unicode escapes for the ASCII controls other than LF, CR and TAB.
fn quote(value: String) -> String {
  let bytes = <<value:utf8>>
  let pieces = escape(bytes, bytes, 0, 0, [<<"\"">>])
  let assert Ok(quoted) =
    bit_array.to_string(bit_array.concat(list.reverse(pieces)))
  quoted
}

fn escape(
  bytes: BitArray,
  remaining: BitArray,
  start: Int,
  index: Int,
  acc: List(BitArray),
) -> List(BitArray) {
  case remaining {
    <<>> -> {
      let assert Ok(final) = bit_array.slice(bytes, start, index - start)
      [<<"\"">>, final, ..acc]
    }
    <<byte:8, rest:bits>> ->
      case byte {
        34 -> add_escape(bytes, rest, start, index, <<"\\\"">>, acc)
        92 -> add_escape(bytes, rest, start, index, <<"\\\\">>, acc)
        10 -> add_escape(bytes, rest, start, index, <<"\\n">>, acc)
        13 -> add_escape(bytes, rest, start, index, <<"\\r">>, acc)
        9 -> add_escape(bytes, rest, start, index, <<"\\t">>, acc)
        control if control < 32 -> {
          let hex = bit_array.base16_encode(<<control:8>>) |> string.lowercase
          add_escape(bytes, rest, start, index, <<"\\u00", hex:utf8>>, acc)
        }
        _ -> escape(bytes, rest, start, index + 1, acc)
      }
    _ -> acc
  }
}

fn add_escape(
  bytes: BitArray,
  rest: BitArray,
  start: Int,
  index: Int,
  escaped: BitArray,
  acc: List(BitArray),
) -> List(BitArray) {
  let assert Ok(piece) = bit_array.slice(bytes, start, index - start)
  escape(bytes, rest, index + 1, index + 1, [escaped, piece, ..acc])
}
