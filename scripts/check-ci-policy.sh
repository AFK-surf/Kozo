#!/bin/sh
# CI and version-pin policy (AGENTS.md §1.7); needs only sh and Python 3.
#
#   sh scripts/check-ci-policy.sh              # check this repository
#   sh scripts/check-ci-policy.sh --self-test  # prove that each of Kozo's rules rejects a violation
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" != "--self-test" ]; then
  LINT="$ROOT/scripts/ci-policy/pion-check-ci-policy.sh"
  # 1. The org-wide gate exactly as ci.yml's `ci-policy` job runs it: every workflow, with
  #    ios-testflight.yml's 60-minute timeout as the cap and no heavy cache saves from pull requests.
  sh "$LINT" --default-branch main --max-timeout 60 --forbid-pr-cache-save "$ROOT"
  # 2. The Pion ecosystem's rules (timing steps, push trigger, no shards, ...) on CI proper, <= 3
  #    minutes a job, and on the release, <= 10 minutes a job (a release is no feedback loop, but no
  #    job of it waits on anything open-ended either: nothing notarizes). deploy.yml and
  #    ios-testflight.yml are a deployment and a release run by hand, not CI: kozo_rules.py checks them.
  lint_root="$(mktemp -d)"
  status=0
  mkdir -p "$lint_root/.github/workflows"
  cp "$ROOT/.github/workflows/ci.yml" "$lint_root/.github/workflows/"
  sh "$LINT" --default-branch main --forbid-pr-cache-save "$lint_root" || status=$?
  # release.yml beside ci.yml, whose main runs save the Pion CAS it restores ([cache-parity]).
  cp "$ROOT/.github/workflows/release.yml" "$lint_root/.github/workflows/"
  sh "$LINT" --default-branch main --max-timeout 10 --forbid-pr-cache-save "$lint_root" || status=$?
  rm -rf "$lint_root"
  if [ "$status" != 0 ]; then exit "$status"; fi
fi
# Kozo's own: one job, both lanes complete, every pin equal to AGENTS.md's.
exec python3 "$ROOT/scripts/ci-policy/kozo_rules.py" "$ROOT" "$@"
