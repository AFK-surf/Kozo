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
  LINT="$ROOT/scripts/ci-policy/pion-check-ci-policy.sh"
  NOTARIZE="--allow-notarize-timeout release.yml:web --allow-notarize-timeout release.yml:build --allow-notarize-timeout release.yml:workers --allow-notarize-timeout release.yml:android"
  # 1. The org-wide gate exactly as ci.yml's `ci-policy` job runs it: every workflow, with
  #    ios-testflight.yml's 60-minute timeout as the cap and no heavy cache saves from pull requests.
  # shellcheck disable=SC2086
  sh "$LINT" --default-branch main --max-timeout 60 --forbid-pr-cache-save $NOTARIZE "$ROOT"
  # 2. The Pion ecosystem's rules on CI proper: <= 3 minutes, timing steps, push trigger, no
  #    shards. Only the release jobs may run longer, in steps gated on a tag or a manual run.
  #    deploy.yml and ios-testflight.yml are a deployment and a release run by hand, not CI:
  #    kozo_rules.py checks them instead.
  lint_root="$(mktemp -d)"
  mkdir -p "$lint_root/.github/workflows"
  cp "$ROOT/.github/workflows/ci.yml" "$ROOT/.github/workflows/release.yml" "$lint_root/.github/workflows/"
  status=0
  # shellcheck disable=SC2086
  sh "$LINT" --default-branch main --forbid-pr-cache-save $NOTARIZE "$lint_root" || status=$?
  rm -rf "$lint_root"
  if [ "$status" != 0 ]; then exit "$status"; fi
fi
# Kozo's own: one job, both lanes complete, every pin equal to AGENTS.md's.
exec python3 "$ROOT/scripts/ci-policy/kozo_rules.py" "$ROOT" "$@"
