#!/usr/bin/env bash
# Several release binaries built on one runner at once (release.yml: one job per runner pool, the
# org gate's [no-shard]): scripts/build-release.sh for each TARGET, in parallel, into OUT_DIR.
#
#   scripts/build-release-many.sh OUT_DIR TARGET...
#
# Each target builds in a copy of the tree of its own (build-server-beamc.sh writes server/build:
# the Gleam export, its work directory and the beamc object cache), after what they share under
# ~/.cache/kozo and the Gleam dependencies are fetched once. Each target's output goes to a log
# of its own, printed in a group after all have finished; the script fails, naming them, if any did.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:?usage: build-release-many.sh OUT_DIR TARGET...}"
shift
if [ "$#" = 0 ]; then echo "usage: build-release-many.sh OUT_DIR TARGET..." >&2; exit 2; fi
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

asset() { # TARGET -> kozo-<os>-<arch>
  local os="${1%%-*}" arch="${1#*-}"
  case "$arch" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
  echo "kozo-$os-$arch"
}

# One target alone needs no copy.
if [ "$#" = 1 ]; then exec "$ROOT/scripts/build-release.sh" "$1" "$OUT_DIR/$(asset "$1")"; fi

# What the builds share, fetched once (each fetch is a no-op once its cache is complete).
"$ROOT/scripts/fetch-beamc.sh" > /dev/null
"$ROOT/scripts/fetch-otp-src.sh" > /dev/null
for target in "$@"; do
  case "$target" in
    openbsd-x86_64) "$ROOT/scripts/openbsd-sysroot.sh" amd64 > /dev/null ;;
    openbsd-aarch64) "$ROOT/scripts/openbsd-sysroot.sh" arm64 > /dev/null ;;
  esac
done
(cd "$ROOT/server" && gleam deps download > /dev/null)

# Every copy is made before any build starts: a build writing OUT_DIR while tar still reads the
# tree would fail tar ("file changed as we read it"). OUT_DIR is left out of the copies.
excludes=(--exclude=./.git)
case "$OUT_DIR/" in "$ROOT"/*) excludes+=("--exclude=./${OUT_DIR#"$ROOT"/}") ;; esac
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/kozo-release.XXXXXX")"
for target in "$@"; do
  mkdir "$work/$target"
  tar -C "$ROOT" "${excludes[@]}" -cf - . | tar -C "$work/$target" -xf -
done
pids=()
for target in "$@"; do
  "$work/$target/scripts/build-release.sh" "$target" "$OUT_DIR/$(asset "$target")" > "$work/$target.log" 2>&1 &
  pids+=("$!")
done

failed=()
i=0
for target in "$@"; do
  if wait "${pids[$i]}"; then status=ok; else status=FAILED; failed+=("$target"); fi
  i=$((i + 1))
  echo "::group::$target ($status)"
  cat "$work/$target.log"
  echo "::endgroup::"
done
rm -rf "$work"
if [ "${#failed[@]}" -gt 0 ]; then
  for target in "${failed[@]}"; do echo "::error title=release build failed::$target (its log is in the group above)"; done
  exit 1
fi
ls -l "$OUT_DIR"
