//// Decode the exact positional representation used for v1 batch digests.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import kozo/auth/problem.{type Problem}
import kozo/sync/model
import kozo/sync/records

pub fn from(value: Dynamic) -> Result(List(model.Operation), Problem) {
  use rows <- result.try(read(value, decode.list(decode.dynamic)))
  list.try_map(rows, operation)
}

fn operation(row: Dynamic) -> Result(model.Operation, Problem) {
  use fields <- result.try(read(row, decode.list(decode.dynamic)))
  case fields {
    [op_id, deps, command] -> {
      use op_id <- result.try(read(op_id, decode.string))
      use deps <- result.try(read(deps, decode.list(decode.dynamic)))
      use deps <- result.try(list.try_map(deps, dependency))
      use command <- result.map(command_from(command))
      model.Operation(op_id, deps, command)
    }
    _ -> invalid()
  }
}

fn invalid() -> Result(a, Problem) {
  Error(problem.Invalid("invalid v1 sync operation array"))
}

fn read(value: Dynamic, decoder: Decoder(a)) -> Result(a, Problem) {
  decode.run(value, decoder)
  |> result.replace_error(problem.Invalid("invalid v1 sync operation field"))
}

fn dependency(value: Dynamic) -> Result(model.Dependency, Problem) {
  use parts <- result.try(read(value, decode.list(decode.dynamic)))
  case parts {
    [tag, op_id] -> {
      use tag <- result.try(read(tag, decode.string))
      case tag {
        "op" -> read(op_id, decode.string) |> result.map(model.Earlier)
        _ -> invalid()
      }
    }
    [tag, key, digest, target] -> {
      use tag <- result.try(read(tag, decode.string))
      case tag {
        "revoked" -> {
          use key <- result.try(read(key, records.key_decoder()))
          use digest <- result.try(read(digest, decode.string))
          use target <- result.map(read(target, records.target_decoder()))
          model.Revoked(key, digest, target)
        }
        _ -> invalid()
      }
    }
    _ -> invalid()
  }
}

fn target(value: Dynamic) -> Result(model.Target, Problem) {
  use parts <- result.try(read(value, decode.list(decode.dynamic)))
  case parts {
    [id, generation] -> {
      use id <- result.try(read(id, decode.string))
      use generation <- result.map(read(generation, decode.int))
      model.Target(id, generation)
    }
    _ -> invalid()
  }
}

fn audience(value: Dynamic) -> Result(model.Audience, Problem) {
  use parts <- result.try(read(value, decode.list(decode.int)))
  case parts {
    [members, shares] -> Ok(model.Audience(members, shares))
    _ -> invalid()
  }
}

fn body(value: Dynamic) -> Result(model.Body, Problem) {
  use parts <- result.try(read(value, decode.list(decode.dynamic)))
  case parts {
    [tag, text] -> {
      use tag <- result.try(read(tag, decode.string))
      case tag {
        "inline" ->
          read(text, decode.string)
          |> result.map(fn(text) { model.Inline(bit_array.from_string(text)) })
        _ -> invalid()
      }
    }
    [tag, upload, hash, size] -> {
      use tag <- result.try(read(tag, decode.string))
      case tag {
        "staged" -> {
          use upload <- result.try(read(upload, decode.string))
          use hash <- result.try(read(hash, decode.string))
          use size <- result.map(read(size, decode.int))
          model.Staged(upload, hash, size)
        }
        _ -> invalid()
      }
    }
    _ -> invalid()
  }
}

fn maybe_target(value: Dynamic) -> Result(Option(model.Target), Problem) {
  use value <- result.try(read(value, decode.optional(decode.dynamic)))
  case value {
    None -> Ok(None)
    Some(value) -> target(value) |> result.map(Some)
  }
}

fn command_from(value: Dynamic) -> Result(model.Command, Problem) {
  use parts <- result.try(read(value, decode.list(decode.dynamic)))
  case parts {
    [name, ..args] -> {
      use name <- result.try(read(name, decode.string))
      command(name, args)
    }
    [] -> invalid()
  }
}

fn command(
  name: String,
  args: List(Dynamic),
) -> Result(model.Command, Problem) {
  case name, args {
    "doc.create", [id, dest, name, source, visible] -> {
      use id <- result.try(read(id, decode.string))
      use dest <- result.try(target(dest))
      use name <- result.try(read(name, decode.string))
      use body <- result.try(body(source))
      use visible <- result.map(audience(visible))
      model.CreateDocument(id, dest, name, body, visible)
    }
    "folder.create", [id, dest, name, visible] -> {
      use id <- result.try(read(id, decode.string))
      use dest <- result.try(target(dest))
      use name <- result.try(read(name, decode.string))
      use visible <- result.map(audience(visible))
      model.CreateFolder(id, dest, name, visible)
    }
    "doc.write", [item, revision, source, visible] -> {
      use item <- result.try(target(item))
      use revision <- result.try(read(revision, decode.int))
      use body <- result.try(body(source))
      use visible <- result.map(audience(visible))
      model.Write(item, revision, body, visible)
    }
    "doc.write", [item, revision, source, visible, rename] -> {
      use item <- result.try(target(item))
      use revision <- result.try(read(revision, decode.int))
      use body <- result.try(body(source))
      use visible <- result.try(audience(visible))
      use fields <- result.try(read(rename, decode.list(decode.dynamic)))
      case fields {
        [position, name] -> {
          use position <- result.try(read(position, decode.int))
          use name <- result.map(read(name, decode.string))
          model.WriteRenaming(item, revision, body, visible, position, name)
        }
        _ -> invalid()
      }
    }
    "import.manifest", [upload, key, sha256, parent, visible] -> {
      use upload <- result.try(read(upload, decode.string))
      use key <- result.try(read(key, decode.string))
      use sha256 <- result.try(read(sha256, decode.string))
      use parent <- result.try(target(parent))
      use visible <- result.map(audience(visible))
      model.ImportManifest(upload, key, sha256, parent, visible)
    }
    "move", [item, revision, dest, name, visible] -> {
      use item <- result.try(target(item))
      use revision <- result.try(read(revision, decode.int))
      use dest <- result.try(target(dest))
      use name <- result.try(read(name, decode.string))
      use visible <- result.map(audience(visible))
      model.Move(item, revision, dest, name, visible)
    }
    "delete", [item, at, body, tree, recursive] -> {
      use item <- result.try(target(item))
      use at <- result.try(read(at, decode.int))
      use body <- result.try(read(body, decode.int))
      use tree <- result.try(read(tree, decode.int))
      use recursive <- result.map(read(recursive, decode.bool))
      model.Delete(item, at, body, tree, recursive)
    }
    "restore", [item, dest, name, visible] -> {
      use item <- result.try(target(item))
      use dest <- result.try(target(dest))
      use name <- result.try(read(name, decode.string))
      use visible <- result.map(audience(visible))
      model.Restore(item, dest, name, visible)
    }
    "purge", [item, tree] -> {
      use item <- result.try(target(item))
      use tree <- result.map(read(tree, decode.int))
      model.Purge(item, tree)
    }
    "asset.publish", [upload, hash, ext, document, visible] -> {
      use upload <- result.try(read(upload, decode.string))
      use hash <- result.try(read(hash, decode.string))
      use ext <- result.try(read(ext, decode.string))
      use document <- result.try(maybe_target(document))
      use visible <- result.map(audience(visible))
      model.PublishAsset(upload, hash, ext, document, visible)
    }
    "asset.remove", [hash, ext, force] -> {
      use hash <- result.try(read(hash, decode.string))
      use ext <- result.try(read(ext, decode.string))
      use force <- result.map(read(force, decode.bool))
      model.RemoveAsset(hash, ext, force)
    }
    "share.create", [item, nonce, revision, visible] -> {
      use item <- result.try(target(item))
      use nonce <- result.try(read(nonce, decode.string))
      use revision <- result.try(read(revision, decode.int))
      use visible <- result.map(audience(visible))
      model.OpenShare(item, nonce, revision, visible)
    }
    "share.revoke", [token, item, revision] -> {
      use token <- result.try(read(token, decode.string))
      use item <- result.try(target(item))
      use revision <- result.map(read(revision, decode.int))
      model.RevokeShare(token, item, revision)
    }
    "workspace.rename", [name, revision] -> {
      use name <- result.try(read(name, decode.string))
      use revision <- result.map(read(revision, decode.int))
      model.RenameWorkspace(name, revision)
    }
    "workspace.remove", [revision] ->
      read(revision, decode.int) |> result.map(model.RemoveWorkspace)
    _, _ -> invalid()
  }
}
