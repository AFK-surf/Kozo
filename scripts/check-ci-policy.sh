#!/bin/sh
# CI and version-pin policy (AGENTS.md §1.7); needs only sh and Python 3.
#
#   sh scripts/check-ci-policy.sh              # check this repository
#   sh scripts/check-ci-policy.sh --self-test  # prove that each rule rejects a violation
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--self-test" ]; then
  sh "$ROOT/scripts/ci-policy/pion-check-ci-policy.sh" --self-test
else
  # The Pion ecosystem's rules: <= 3 minutes, timing steps, push trigger, no shards. Only the
  # release jobs may run longer, in steps gated on a tag or a manual run. deploy.yml is a
  # deployment, not CI (main and manual runs only): kozo_rules.py checks it instead.
  lint_root="$(mktemp -d)"
  mkdir -p "$lint_root/.github/workflows"
  cp "$ROOT/.github/workflows/ci.yml" "$ROOT/.github/workflows/release.yml" "$lint_root/.github/workflows/"
  status=0
  sh "$ROOT/scripts/ci-policy/pion-check-ci-policy.sh" --default-branch main \
    --allow-notarize-timeout release.yml:web --allow-notarize-timeout release.yml:build \
    --allow-notarize-timeout release.yml:android "$lint_root" || status=$?
  rm -rf "$lint_root"
  if [ "$status" != 0 ]; then exit "$status"; fi
fi
# Kozo's own: one job, both lanes complete, every pin equal to AGENTS.md's.
exec python3 "$ROOT/scripts/ci-policy/kozo_rules.py" "$ROOT" "$@"
