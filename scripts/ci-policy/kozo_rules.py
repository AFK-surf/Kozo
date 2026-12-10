#!/usr/bin/env python3
"""Kozo's CI rules on top of the vendored Pion linter: kozo_rules.py ROOT [--self-test]"""
import pathlib
import re
import sys

CI = ".github/workflows/ci.yml"
RELEASE = ".github/workflows/release.yml"
DEPLOY = ".github/workflows/deploy.yml"
TESTFLIGHT = ".github/workflows/ios-testflight.yml"
LANES = "scripts/ci-lanes.sh"
LINTER = "scripts/ci-policy/pion-check-ci-policy.sh"
BEAMC = "scripts/fetch-beamc.sh"
BUILD = "scripts/build-server-beamc.sh"
PION = "scripts/pion-env.sh"
UI = "ui/pion.toml"
WEB = "ui/packages/kozo_web/pion.toml"
ANDROID = "ui/packages/kozo_android/pion.toml"
IOS = "ui/packages/kozo_ios/pion.toml"
AGENTS = "AGENTS.md"
OPS = "server/src/kozo/ops.gleam"
SERVICE = "server/src/kozo/doc/service.gleam"
FILES = [CI, RELEASE, DEPLOY, TESTFLIGHT, LANES, LINTER, BEAMC, BUILD, PION, UI, WEB, ANDROID, IOS, AGENTS, OPS, SERVICE]
# The only server modules that may walk a whole workspace (`service.scan_all`): its
# definition, the index's build/reconciliation, and the whole-workspace export.
SCAN_ALLOWED = {SERVICE, "server/src/kozo/index/reconcile.gleam", "server/src/kozo/media/transfer.gleam"}
# What a request's search must never do to the storage.
STORAGE_SCANS = ["scan_all(", "service.list_page(", "storage.list(", ".list(\"\")", "read_all(",
                 "service.get(", "walk("]

LANE_COMMANDS = [
    "gleam format --check src test",
    "gleam build --warnings-as-errors",
    "gleam test",
    "scripts/build-server-beamc.sh",
    "scripts/smoke-beamc.sh",
    "scripts/build-workers.sh",
    "scripts/smoke-workers.sh",
    'grep -rn "Glass::liquid" ui/',
    '"$PIONC" fmt --check',
    '"$PIONC" check --locked',
    '"$PIONC" test --locked --only-pkg ui/packages/kozo_core',
    '"$PIONC" test --locked --only-pkg ui/packages/kozo_ui',
    "kozo_golden -- spec/markdown-golden",
    "scripts/build-web.sh",
    "scripts/fetch-fonts.sh",
    '"$PIONC" check --locked --target android_arm64 ui/packages/kozo_android',
    '"$PIONC" check --locked --target ios_arm64 ui/packages/kozo_ios',
    'kozo_android kozo_ios; do',
    "android/bridge-test.sh",
]


def check(files):
    errors = []

    def need(ok, message):
        if not ok:
            errors.append(message)

    ci, lanes = files[CI], files[LANES]
    workflows = [f for f in files if f.startswith(".github/workflows/")]
    need(sorted(workflows) == [CI, DEPLOY, TESTFLIGHT, RELEASE],
         f"the workflows must be {CI}, {RELEASE}, {DEPLOY} and {TESTFLIGHT}, found {workflows}")
    # The release workflow never runs for a branch or a pull request: PR CI is ci.yml alone.
    release_on = files[RELEASE].split("\non:\n", 1)[-1].split("\n\n", 1)[0]
    need(re.findall(r"^  ([\w-]+):", release_on, re.M) == ["push", "workflow_dispatch"]
         and re.findall(r"^    ([\w-]+):", release_on, re.M) == ["tags", "inputs"],
         f"{RELEASE} must trigger only on tags and workflow_dispatch")
    # The release's Workers package is built from the pinned beamc release and checked as it
    # is deployed (Node alone) before it is published.
    release = files[RELEASE]
    need("cargo" not in release, f"{RELEASE}: beamc is never built from source")
    need("scripts/package-workers.sh --check dist/kozo-workers.tar.gz" in release
         and "scripts/fetch-beamc.sh\n" in block(release, "  workers:\n", "\n\n  android:"),
         f"{RELEASE}: kozo-workers.tar.gz must be built with the pinned beamc and checked (scripts/package-workers.sh --check)")
    # The deployment runs for main and manual runs only, from AFK-surf/Kozo alone, one at a
    # time without cancelling a rollout; its Pion-linter exemption covers nothing more.
    deploy = files[DEPLOY]
    deploy_on = deploy.split("\non:\n", 1)[-1].split("\n\n", 1)[0]
    need(re.findall(r"^  ([\w-]+):", deploy_on, re.M) == ["push", "workflow_dispatch"]
         and re.findall(r"^    ([\w-]+):", deploy_on, re.M) == ["branches", "paths-ignore"]
         and "    branches: [main]\n" in deploy_on,
         f"{DEPLOY} must trigger only on push to main and workflow_dispatch")
    need(re.findall(r"^  ([\w-]+):\s*$", deploy.split("\njobs:\n", 1)[-1], re.M) == ["deploy"],
         f"{DEPLOY} must have the single job `deploy`")
    need("    if: github.repository == 'AFK-surf/Kozo'\n" in deploy, f"{DEPLOY}: forks must never deploy")
    need("cancel-in-progress: false" in deploy, f"{DEPLOY}: never cancel a deployment in progress")
    need(re.findall(r"timeout-minutes: *(\S+)", deploy) == ["10"], f"{DEPLOY}: timeout-minutes must be 10")
    need("cargo" not in deploy, f"{DEPLOY}: beamc is never built from source")
    # TestFlight uploads run by hand alone (never a pull request or a branch push), from AFK-surf/Kozo alone, in its
    # `ios-testflight` environment (the signing secrets'), one at a time and never cancelled midway.
    tf = files[TESTFLIGHT]
    tf_on = tf.split("\non:\n", 1)[-1].split("\n\n", 1)[0]
    need(re.findall(r"^  ([\w-]+):", tf_on, re.M) == ["workflow_dispatch"],
         f"{TESTFLIGHT} must trigger only on workflow_dispatch")
    need(re.findall(r"^  ([\w-]+):\s*$", tf.split("\njobs:\n", 1)[-1], re.M) == ["testflight"],
         f"{TESTFLIGHT} must have the single job `testflight`")
    need("    if: github.repository == 'AFK-surf/Kozo' && github.ref == 'refs/heads/main'\n" in tf,
         f"{TESTFLIGHT}: only AFK-surf/Kozo's main uploads (forks and other branches never reach the signing secrets)")
    need(re.findall(r"^    environment: *(\S+)", tf, re.M) == ["ios-testflight"],
         f"{TESTFLIGHT}: its secrets are the `ios-testflight` environment's")
    need("cancel-in-progress: false" in tf, f"{TESTFLIGHT}: never cancel an upload in progress")
    need(re.findall(r"^    runs-on: *(\S+)", tf, re.M) == ["macos-latest"], f"{TESTFLIGHT}: runs on macos-latest")
    need("scripts/ios-testflight.sh" in tf, f"{TESTFLIGHT}: uploads with scripts/ios-testflight.sh")
    need(re.findall(r"timeout-minutes: *(\S+)", tf) == ["60"], f"{TESTFLIGHT}: timeout-minutes must be 60")
    jobs = re.findall(r"^  ([\w-]+):\s*$", ci.split("\njobs:\n", 1)[-1], re.M)
    need(jobs == ["ci-policy", "ci"], f"ci.yml must have the `ci-policy` gate and the single job `ci`, found {jobs}")
    # `ci-policy` only calls the org-wide linter, at the AFK-surf/pion revision the vendored copy
    # (what scripts/check-ci-policy.sh runs locally) and every setup-pion come from, with the same arguments.
    policy = re.search(
        r"^  ci-policy:\n    uses: AFK-surf/pion/\.github/workflows/reusable-ci-policy\.yml@([0-9a-f]{40})\n"
        r"    with:\n      policy-ref: ([0-9a-f]{40})\n      max-timeout: 60\n      forbid-pr-cache-save: true\n"
        r"      allow-notarize-timeouts: release\.yml:web release\.yml:build release\.yml:workers release\.yml:android\n\n",
        ci, re.M)
    need(policy is not None, "ci.yml `ci-policy` must call reusable-ci-policy.yml@<sha> with policy-ref, max-timeout: 60, "
         "forbid-pr-cache-save: true and the release jobs' notarize timeouts")
    if policy:
        sha = policy.group(1)
        need(policy.group(2) == sha, "ci.yml `ci-policy`: policy-ref must equal the reusable workflow's sha")
        need(f"AFK-surf/pion scripts/check-ci-policy.sh @ {sha} (MIT)" in files[LINTER],
             f"{LINTER} must be vendored from the `ci-policy` sha {sha}")
        for name in (CI, DEPLOY, RELEASE):
            pins = set(re.findall(r"uses: AFK-surf/pion/\.github/actions/setup-pion@(\S+)", files[name]))
            need(pins == {sha}, f"{name}: setup-pion must be pinned to the `ci-policy` sha {sha}, found {pins}")
    # main runs keep the caches warm: never cancelled, and the only writers of source-keyed caches.
    need("  cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}\n" in ci,
         "ci.yml must never cancel runs on main")
    need(re.findall(r"^\s+mode: save\n", ci, re.M) == ["          mode: save\n"] and "save-on-pr" not in ci,
         "ci.yml: setup-pion saves once, from main only (no save-on-pr)")
    for name in (DEPLOY, RELEASE):
        need("mode: save" not in files[name]
             and not re.search(r"actions/cache(/save)?@\S+.*\n\s+with:\n\s+path: ~/\.cache/kozo/cas\n", files[name]),
             f"{name}: restores the Pion CAS only (ci.yml on main is its only writer)")
    server_save = block(ci, "      - name: Save Gleam packages, Gleam build and beamc objects\n", "\n\n")
    need("        if: github.ref == 'refs/heads/main' && " in server_save,
         "ci.yml: the source-keyed server build cache is saved from main only")
    need(not re.search(r"^\s*(strategy|matrix):", ci, re.M), "no strategy or matrix")
    # The one step allowed a timeout of its own and continue-on-error is the best-effort cache prune.
    prune = block(ci, "      - name: Prune superseded server build caches (main keeps 2)\n", "\n\n")
    need(re.findall(r"timeout-minutes: *(\S+)", ci.replace(prune, "")) == ["3"], "timeout-minutes must be 3")
    need("continue-on-error" not in ci.replace(prune, ""), "no continue-on-error")
    # The server build cache stays bounded: the trim keeps only the beamc objects this build used (marked
    # right after the restore, trimmed before the save), and main keeps the newest 2 `server-v1-*` entries;
    # the prune deletes on main only and is the only reason for the job's `actions: write`.
    order = [ci.find(s) for s in ("      - name: Restore Gleam packages, Gleam build and beamc objects\n",
                                  "run: sh scripts/ci-trim-beamc-cache.sh mark ", "run: bash scripts/ci-lanes.sh\n",
                                  "sh scripts/ci-trim-beamc-cache.sh trim ", "      - name: Save Gleam packages, Gleam build and beamc objects\n")]
    need(-1 not in order and order == sorted(order),
         "ci.yml must mark the beamc caches after their restore and trim them after the lanes, before the save")
    for cache in ("server/build/beamc-cache", "workers/build/beamc-cache"):
        need(all(cache in block(ci, s, "\n\n") for s in ("run: sh scripts/ci-trim-beamc-cache.sh mark ",
                                                          "sh scripts/ci-trim-beamc-cache.sh trim ")),
             f"ci.yml: the beamc trim must mark and trim {cache}")
    # The prune (up to ~50 s when the cache API is slow) runs after the Pion CAS save, never eating its budget.
    pion_save_at = ci.find("      - name: Save Pion CAS and git dependency cache")
    need(prune != "" and -1 < pion_save_at < ci.find(prune), "ci.yml: the cache prune must run after the Pion CAS save")
    need("        id: server-save\n" in server_save, "ci.yml: the server cache save needs `id: server-save` (the prune's gate)")
    need("        id: beamc-save\n" in block(ci, "      - name: Save beamc\n", "\n\n"),
         "ci.yml: the beamc save needs `id: beamc-save` (the prune's gate)")
    need("        if: steps.server-save.outcome == 'success' || steps.beamc-save.outcome == 'success'"
         " || github.event_name == 'pull_request'\n" in prune
         and "        continue-on-error: true\n" in prune and "        timeout-minutes: 1\n" in prune
         and "          PRUNE_DRY_RUN: ${{ github.event_name == 'pull_request' && '1' || '0' }}\n" in prune
         and 'run: sh scripts/ci-prune-caches.sh "$(( $(date +%s) + 50 ))" 2 '
             '"server-v1-${{ runner.os }}-${{ env.OTP_VERSION }}-${{ env.GLEAM_VERSION }}-" "beamc-v1-${{ runner.os }}-"'
             in prune,
         "ci.yml `Prune superseded server build caches (main keeps 2)` must keep 2 server-v1 entries per pins and 2 beamc-v1, "
         "after a successful save (dry run on pull requests), within 1 minute and continue-on-error")
    need(re.findall(r"^ *actions: *(\S+)", ci, re.M) == ["write"]
         and "    permissions:\n      contents: read\n      actions: write" in ci
         and "\npermissions:\n  contents: read\n\n" in ci,
         "ci.yml: only the ci job gets `actions: write` (for the cache prune); the workflow stays contents: read")
    need("run: bash scripts/ci-lanes.sh\n" in ci, "ci.yml must run every lane of ci-lanes.sh")
    for command in LANE_COMMANDS:
        need(command in lanes, f"ci-lanes.sh no longer runs `{command}`")
    # index_test's real-Redis tests run in CI, never skipped, on an image pinned by digest.
    need("KOZO_TEST_REDIS_REQUIRED=1" in lanes, "ci-lanes.sh must require the real Redis of index_test")
    images = re.findall(r"^\s+(\S+:\S+) --save", lanes, re.M)
    need(images != [] and all(re.search(r"@sha256:[0-9a-f]{64}$", i) for i in images),
         f"ci-lanes.sh: the Redis image must be pinned by digest, found {images}")
    for name in (CI, LANES, BEAMC, BUILD):
        need("cargo" not in files[name], f"{name}: beamc is never built from source")
        need(not re.search(r"[})]\s*\|\|\s*\w+=|\|\|\s*(true|:)\s*$", strip_kills(files[name]), re.M),
             f"{name}: a failing status is swallowed")

    # AGENTS.md's "Pinned baseline" is the source of every version.
    pins = dict(re.findall(r"`(invar|pion|gleam|otp|beamc)` `([^`]+)`", files[AGENTS]))
    need(len(pins) == 5, f"AGENTS.md must pin invar, pion, gleam, otp and beamc, found {pins}")

    def pinned(name, pattern, pin):
        found = set(re.findall(pattern, files[name]))
        need(found == {pins.get(pin)}, f"{name}: {pin} is {sorted(found)}, AGENTS.md says {pins.get(pin)}")

    pinned(CI, r'OTP_VERSION: "([^"]+)"', "otp")
    pinned(CI, r'GLEAM_VERSION: "([^"]+)"', "gleam")
    pinned(BEAMC, r"^VERSION=(\S+)".replace("^", "(?m)^"), "beamc")
    pinned(BUILD, r"/beamc-(v[\d.]+\d)", "beamc")
    pinned(PION, r"PION_REV=(\w+)", "pion")
    pinned(PION, r"INVAR_REV=(\w+)", "invar")
    for manifest in (UI, WEB, ANDROID, IOS):
        pinned(manifest, r'invar\.git", rev = "(\w+)"', "invar")

    # No request scans the storage (AGENTS.md §1.1): search is the Redis index's alone,
    # a folder's page is one listing, and only reconciliation and export walk a workspace.
    search = block(files[OPS], 'name: "doc.search"', "\n    Op(")
    need("index.search(" in search, "doc.search must search the Redis index (index.search)")
    for scan in STORAGE_SCANS:
        need(scan not in search, f"doc.search must never scan the storage: found `{scan}`")
    need(not re.search(r"pub fn search\(", files[SERVICE]), f"{SERVICE}: no storage-scanning search")
    need("walk(" not in block(files[SERVICE], "pub fn list_page(", "\n}\n"),
         f"{SERVICE}: list_page lists one folder, never the tree below it")
    for name, text in files.items():
        if name.startswith("server/src/") and name not in SCAN_ALLOWED:
            need("scan_all(" not in text, f"{name}: only the index's reconciliation and the export walk a workspace (scan_all)")
    return errors


def block(text, start, end):
    """The text from `start` up to the next `end` after it ("" without `start`)."""
    at = text.find(start)
    if at < 0:
        return ""
    stop = text.find(end, at + len(start))
    return text[at:] if stop < 0 else text[at:stop]


def strip_kills(text):
    """Cleanup of processes that may already be gone is the one allowed `|| true`."""
    return "\n".join(line for line in text.splitlines() if "kill -" not in line and "2>/dev/null || true" not in line)


def load(root):
    files = {name: (root / name).read_text(encoding="utf-8") for name in FILES}
    for path in sorted((root / ".github/workflows").iterdir()):
        files.setdefault(f".github/workflows/{path.name}", path.read_text(encoding="utf-8"))
    for path in sorted((root / "server/src").rglob("*.gleam")):
        files.setdefault(path.relative_to(root).as_posix(), path.read_text(encoding="utf-8"))
    return files


def self_test(files):
    mutations = [
        ("second job", CI, None, "\n  extra:\n    runs-on: ubuntu-latest\n"),
        ("ci-policy unpinned", CI, "reusable-ci-policy.yml@", "reusable-ci-policy.yml@main #"),
        ("ci-policy ref drift", CI, "      policy-ref: ", "      policy-ref: 0"),
        ("ci-policy allows PR cache saves", CI, "forbid-pr-cache-save: true", "forbid-pr-cache-save: false"),
        ("ci-policy timeout raised", CI, "      max-timeout: 60\n", "      max-timeout: 90\n"),
        ("setup-pion drift", DEPLOY, "setup-pion@", "setup-pion@main #"),
        ("setup-pion drift in release", RELEASE, "setup-pion@", "setup-pion@main #"),
        ("vendored linter drift", LINTER, " @ ", " @ x"),
        ("main runs cancelled", CI, "cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}", "cancel-in-progress: true"),
        ("Pion CAS saved from pull requests", CI, "          mode: save\n", "          mode: save\n          save-on-pr: true\n"),
        ("server cache saved from pull requests", CI, "        if: github.ref == 'refs/heads/main' && steps.server-build", "        if: steps.server-build"),
        ("deploy writes the Pion CAS", DEPLOY, "          mode: restore\n", "          mode: save\n"),
        ("deploy saves the Pion CAS by hand", DEPLOY, None,
         "\n      - uses: actions/cache/save@x # v4\n        with:\n          path: ~/.cache/kozo/cas\n          key: k\n"),
        ("testflight timeout raised", TESTFLIGHT, "timeout-minutes: 60", "timeout-minutes: 90"),
        ("deploy on pull requests", DEPLOY, "  workflow_dispatch:\n", "  pull_request:\n  workflow_dispatch:\n"),
        ("deploy from any branch", DEPLOY, "    branches: [main]\n", "    branches: ['**']\n"),
        ("deploy from forks", DEPLOY, "    if: github.repository == 'AFK-surf/Kozo'\n", ""),
        ("deploy cancelled midway", DEPLOY, "cancel-in-progress: false", "cancel-in-progress: true"),
        ("second deploy job", DEPLOY, None, "\n  extra:\n    runs-on: ubuntu-latest\n"),
        ("release on pull requests", RELEASE, "  workflow_dispatch:\n", "  pull_request:\n  workflow_dispatch:\n"),
        ("release on branches", RELEASE, '    tags: ["', '    branches: [main]\n    tags: ["'),
        ("release Workers package unchecked", RELEASE, "          scripts/package-workers.sh --check dist/kozo-workers.tar.gz\n", ""),
        ("release builds beamc", RELEASE, "          scripts/fetch-beamc.sh\n", "          cargo install beamc\n"),
        ("matrix", CI, "    timeout-minutes: 3\n", "    timeout-minutes: 3\n    strategy:\n      matrix: {a: [1]}\n"),
        ("longer timeout", CI, "timeout-minutes: 3", "timeout-minutes: 5"),
        ("continue-on-error outside the prune", CI, "        id: lanes\n", "        id: lanes\n        continue-on-error: true\n"),
        ("step timeout outside the prune", CI, "        id: lanes\n", "        id: lanes\n        timeout-minutes: 2\n"),
        ("prune timeout raised", CI, "        timeout-minutes: 1\n", "        timeout-minutes: 3\n"),
        ("prune that fails the job", CI, "        continue-on-error: true\n", ""),
        ("prune deleting on pull requests", CI, "          PRUNE_DRY_RUN: ${{ github.event_name == 'pull_request' && '1' || '0' }}\n", ""),
        ("prune keeping 1", CI, '+ 50 ))" 2 "server-v1-', '+ 50 ))" 1 "server-v1-'),
        ("prune without a gate", CI, "        if: steps.server-save.outcome == 'success' || steps.beamc-save.outcome == 'success' || github.event_name == 'pull_request'\n", ""),
        ("prune before the Pion CAS save", CI, "      - name: Save Pion CAS and git dependency cache", "      - name: Saved Pion CAS and git dependency cache"),
        ("prune not after a beamc save", CI, " || steps.beamc-save.outcome == 'success'", ""),
        ("beamc toolchains unpruned", CI, ' "beamc-v1-${{ runner.os }}-"\n', "\n"),
        ("beamc trim removed", CI, "sh scripts/ci-trim-beamc-cache.sh trim ", "true "),
        ("beamc mark removed", CI, "run: sh scripts/ci-trim-beamc-cache.sh mark ", "run: true "),
        ("workers beamc cache untrimmed", CI, "trim \"$RUNNER_TEMP/beamc-cache-trim\" server/build/beamc-cache workers/build/beamc-cache",
         "trim \"$RUNNER_TEMP/beamc-cache-trim\" server/build/beamc-cache"),
        ("actions: write for the workflow", CI, "\npermissions:\n  contents: read\n", "\npermissions:\n  contents: read\n  actions: write\n"),
        ("one lane only", CI, "run: bash scripts/ci-lanes.sh\n", "run: bash scripts/ci-lanes.sh ui\n"),
        ("real Redis optional", LANES, "KOZO_TEST_REDIS_REQUIRED=1", "KOZO_TEST_REDIS_REQUIRED=0"),
        ("Redis image by tag", LANES, "redis:8.12.2@sha256:", "redis:8.12.2 #"),
        ("swallowed failure", LANES, "  step scripts/smoke-beamc.sh\n", "  step scripts/smoke-beamc.sh || true\n"),
        ("beamc from source", BEAMC, None, "\ncargo build --release\n"),
        ("gleam drift", CI, 'GLEAM_VERSION: "', 'GLEAM_VERSION: "9'),
        ("otp drift", CI, 'OTP_VERSION: "', 'OTP_VERSION: "9'),
        ("beamc drift", BEAMC, "\nVERSION=v", "\nVERSION=v9"),
        ("pion drift", PION, "PION_REV=", "PION_REV=0"),
        ("invar drift", WEB, 'rev = "', 'rev = "0'),
        ("invar drift on iOS", IOS, 'rev = "', 'rev = "0'),
        ("testflight on pull requests", TESTFLIGHT, "  workflow_dispatch:\n", "  pull_request:\n  workflow_dispatch:\n"),
        ("testflight on branch pushes", TESTFLIGHT, "  workflow_dispatch:\n", "  push:\n    branches: [main]\n  workflow_dispatch:\n"),
        ("testflight from forks", TESTFLIGHT, "    if: github.repository == 'AFK-surf/Kozo' && github.ref == 'refs/heads/main'\n", ""),
        ("testflight from any branch", TESTFLIGHT, " && github.ref == 'refs/heads/main'", ""),
        ("testflight without its environment", TESTFLIGHT, "    environment: ios-testflight\n", ""),
        ("testflight in another environment", TESTFLIGHT, "    environment: ios-testflight\n", "    environment: production\n"),
        ("testflight cancelled midway", TESTFLIGHT, "cancel-in-progress: false", "cancel-in-progress: true"),
        ("second testflight job", TESTFLIGHT, None, "\n  extra:\n    runs-on: ubuntu-latest\n"),
        ("a workflow beside them", TESTFLIGHT, None, None),
        ("search scans the storage", OPS, "use idx <- arg(ready_index(ctx, ws))",
         "use _ <- docs(service.scan_all(ws))\n        use idx <- arg(ready_index(ctx, ws))"),
        ("search falls back to a listing", OPS, "use idx <- arg(ready_index(ctx, ws))",
         "let _ = ws.storage.list(\"\")\n        use idx <- arg(ready_index(ctx, ws))"),
        ("search reads documents", OPS, "use idx <- arg(ready_index(ctx, ws))",
         "let _ = service.get(ws, q)\n        use idx <- arg(ready_index(ctx, ws))"),
        ("search without the index", OPS, "use hits <- indexed(index.search(", "use hits <- indexed(other.find("),
        ("a storage search in the service", SERVICE, None, "\npub fn search(ws) { scan_all(ws) }\n"),
        ("list_page walks the tree", SERVICE, "result.map(children(ws.storage, folder))",
         "result.map(walk(ws.storage, folder, 0))"),
        ("a request walks the workspace", OPS, None, "\nfn every(ws) { service.scan_all(ws) }\n"),
    ] + [(f"no `{c}`", LANES, c, "true") for c in LANE_COMMANDS]
    failed = 0
    for label, name, old, new in mutations:
        if old is None and new is None:
            rejected = bool(check({**files, ".github/workflows/extra.yml": files[TESTFLIGHT]}))
            failed += not rejected
            print(("PASS" if rejected else "FAIL"), "rejects:", label)
            continue
        text = files[name]
        assert old is None or old in text, (label, old)
        mutated = text + new if old is None else text.replace(old, new)
        rejected = bool(check({**files, name: mutated}))
        failed += not rejected
        print(("PASS" if rejected else "FAIL"), "rejects:", label)
    return failed


def main():
    files = load(pathlib.Path(sys.argv[1]))
    errors = check(files)
    for e in errors:
        print("FAIL", e)
    if errors:
        return 1
    print("PASS Kozo CI policy and version pins")
    return 1 if "--self-test" in sys.argv[2:] and self_test(files) else 0


if __name__ == "__main__":
    sys.exit(main())
