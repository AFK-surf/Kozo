#!/usr/bin/env python3
"""Kozo's CI rules on top of the vendored Pion linter: kozo_rules.py ROOT [--self-test]"""
import pathlib
import re
import sys

CI = ".github/workflows/ci.yml"
RELEASE = ".github/workflows/release.yml"
DEPLOY = ".github/workflows/deploy.yml"
TESTFLIGHT = ".github/workflows/ios-testflight.yml"
ANDROID_CACHES = ".github/workflows/android-caches.yml"
SIMULATION = ".github/workflows/simulation.yml"
LANES = "scripts/ci-lanes.sh"
LINTER = "scripts/ci-policy/pion-check-ci-policy.sh"
BEAMC = "scripts/fetch-beamc.sh"
BUILD = "scripts/build-server-beamc.sh"
WORKERS_BUILD = "scripts/build-workers.sh"
PION = "scripts/pion-env.sh"
UI = "ui/pion.toml"
WEB = "ui/packages/kozo_web/pion.toml"
ANDROID = "ui/packages/kozo_android/pion.toml"
IOS = "ui/packages/kozo_ios/pion.toml"
AGENTS = "AGENTS.md"
OPS = "server/src/kozo/ops.gleam"
SERVICE = "server/src/kozo/doc/service.gleam"
PUBLISHED = "server/src/kozo/doc/published.gleam"
LEGACY = "server/src/kozo/maintenance/legacy.gleam"
FILES = [CI, RELEASE, DEPLOY, TESTFLIGHT, ANDROID_CACHES, SIMULATION, LANES, LINTER, BEAMC, BUILD, WORKERS_BUILD, PION, UI, WEB, ANDROID, IOS, AGENTS, OPS, SERVICE, PUBLISHED]
STORAGE_SCANS = ("scan_all(", "service.list_page(", ".list(", "read_all(",
                 "service.get(", "list_directory(", "collect_children(")
STORAGE_WRITES = (".write_atomic(", ".open_temp_write(", ".publish(", ".delete(", ".mkdir_p(")

# release.yml android's Gradle cache, as android-caches.yml looks it up and saves it and release.yml restores it.
ANDROID_GRADLE_CACHE = """          path: |
            ~/.gradle/wrapper/dists
            ~/.gradle/caches/modules-2/files-*
            ~/.gradle/caches/modules-2/metadata-*
            ~/.gradle/caches/*/kotlin-dsl
            ~/.gradle/caches/*/generated-gradle-jars
            ~/.gradle/caches/*/transforms
          key: android-gradle-v1-${{ runner.os }}-${{ hashFiles('android/**/*.gradle.kts', 'android/gradle.properties', 'android/gradle/wrapper/gradle-wrapper.properties') }}
"""
ANDROID_NDK_KEY = "android-ndk-v1-${{ runner.os }}-"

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
    need(sorted(workflows) == [ANDROID_CACHES, CI, DEPLOY, TESTFLIGHT, RELEASE, SIMULATION],
         f"the workflows must be {CI}, {RELEASE}, {DEPLOY}, {TESTFLIGHT}, {ANDROID_CACHES} and {SIMULATION}, found {workflows}")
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
    # A release job takes at most 10 minutes, a whole number written as such (no notarize allowance, no
    # expression); scripts/check-ci-policy.sh's second pass lints release.yml with --max-timeout 10 too.
    release_timeouts = re.findall(r"timeout-minutes: *(\S+)", release)
    need(release_timeouts and all(re.fullmatch(r"[1-9]|10", t) for t in release_timeouts),
         f"{RELEASE}: every timeout-minutes must be an integer <= 10, found {release_timeouts}")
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
    # The nightly simulation (server/sim) is no CI either: by schedule and by hand alone, one job on one runner within an
    # hour, and a report of its failure on main.
    sim = files[SIMULATION]
    sim_on = sim.split("\non:\n", 1)[-1].split("\n\n", 1)[0]
    need(re.findall(r"^  ([\w-]+):", sim_on, re.M) == ["workflow_dispatch", "schedule"],
         f"{SIMULATION} must trigger only on a schedule and workflow_dispatch")
    need(re.findall(r"^  ([\w-]+):\s*$", sim.split("\njobs:\n", 1)[-1], re.M) == ["simulate", "report-failure"]
         and "    if: github.repository == 'AFK-surf/Kozo'\n" in sim and "strategy:" not in sim
         and "    if: always() && github.repository == 'AFK-surf/Kozo' && github.ref == 'refs/heads/main' && needs.simulate.result != 'success'\n" in sim
         and re.findall(r"timeout-minutes: *(\S+)", sim) == ["60", "5"],
         f"{SIMULATION}: one job `simulate` of 60 minutes, AFK-surf/Kozo only, and `report-failure` for main")
    need("secrets." not in sim and "\npermissions:\n  contents: read\n\n" in sim
         and sim.count(": write") == 1 and "      issues: write\n" in sim,
         f"{SIMULATION}: no secrets, and `issues: write` on the report alone")
    need("cargo" not in sim, f"{SIMULATION}: beamc is never built from source")
    need("          ../scripts/fetch-beamc.sh\n" in sim,
         f"{SIMULATION}: fetch the shared pinned beamc release")
    need("--simulation" not in files[BEAMC], f"{BEAMC}: install only the shared pinned beamc release")
    for name, text in files.items():
        need(not re.search(r"fetch-beamc\.sh[ \t]+--simulation\b", text),
             f"{name}: use the shared pinned beamc release")
    # TestFlight uploads run by hand alone (never a pull request or a branch push), from AFK-surf/Kozo alone, in its
    # `ios-testflight` environment (the signing secrets'), one at a time and never cancelled midway.
    # release.yml android's caches (Gradle, the pinned NDK): a tag saves nothing another tag reads and an unread cache
    # expires after 7 days, so android-caches.yml, on every push to main and by hand, from AFK-surf/Kozo alone, in one
    # job of its own, looks them up, fills one found missing, saves it and keeps the newest; release.yml restores the
    # very same paths and keys and never saves, and clears a cache that was not an exact hit (only what it holds).
    def step(text, name):
        return block(text, f"      - name: {name}\n", "\n\n") + "\n"
    caches = files[ANDROID_CACHES]
    android = block(release, "\n  android:\n", "\n\n  publish:")
    sdk = step(android, "Android SDK (platform 36, build-tools 36, NDK r27)")
    ndk_pins = set(re.findall(r"ndk[;/]([0-9][0-9.]*[0-9])", sdk))
    need(len(ndk_pins) == 1, f"{RELEASE}: the android job's SDK step must install one NDK version, found {sorted(ndk_pins)}")
    ndk_pin = next(iter(ndk_pins), "?")
    ndk_path = f"          path: /usr/local/lib/android/sdk/ndk/{ndk_pin}\n"
    ndk_cache = f"{ndk_path}          key: {ANDROID_NDK_KEY}{ndk_pin}\n"
    caches_on = caches.split("\non:\n", 1)[-1].split("\n\n", 1)[0]
    need(re.findall(r"^  ([\w-]+):", caches_on, re.M) == ["push", "workflow_dispatch"]
         and "  push:\n    branches: [main]\n" in caches_on,
         f"{ANDROID_CACHES} must trigger only on push to main and workflow_dispatch")
    need(re.findall(r"^  ([\w-]+):\s*$", caches.split("\njobs:\n", 1)[-1], re.M) == ["android-caches"]
         and "    if: github.repository == 'AFK-surf/Kozo' && github.ref == 'refs/heads/main'\n" in caches
         and re.findall(r"timeout-minutes: *(\S+)", caches) == ["10"]
         and "\nconcurrency:\n  group: android-caches\n" in caches
         and "\npermissions:\n  contents: read\n\n" in caches
         and "    permissions:\n      contents: read\n      actions: write" in caches,
         f"{ANDROID_CACHES}: one job `android-caches`, AFK-surf/Kozo's main only, 10 minutes, its own concurrency group, "
         "`actions: write` on the job alone")
    lookups = (step(caches, "Look up the android Gradle cache"), step(caches, "Look up the pinned NDK cache"))
    restores = (step(android, "Restore the android Gradle cache"), step(android, "Restore the pinned NDK"))
    saves = (step(caches, "Save the android Gradle cache"), step(caches, "Save the pinned NDK"))
    for name, lookup, restore, save, cache in zip(("gradle", "ndk"), lookups, restores, saves, (ANDROID_GRADLE_CACHE, ndk_cache)):
        need(cache in lookup and "          lookup-only: true\n" in lookup and f"        id: android-{name}\n" in lookup,
             f"{ANDROID_CACHES}: the android {name} cache is looked up (lookup-only) with the paths and key release.yml restores")
        need(cache in restore and "actions/cache/restore@" in restore and f"        id: android-{name}\n" in restore,
             f"{RELEASE}: the android job restores the very paths and key android-caches.yml saves")
        need(cache.split("          key:")[0] in save and "actions/cache/save@" in save
             and f"        if: steps.android-{name}.outputs.cache-hit != 'true'\n" in save
             and f"          key: ${{{{ steps.android-{name}.outputs.cache-primary-key }}}}\n" in save,
             f"{ANDROID_CACHES}: the android {name} cache is saved on a miss only, under the key its lookup computed")
    need(f'"ndk;{ndk_pin}"' in step(caches, "Install the pinned NDK (miss only)"),
         f"{ANDROID_CACHES}: installs release.yml's NDK pin {ndk_pin}")
    need("kozoResolve" in step(caches, "Fill the android Gradle cache (miss only)"),
         f"{ANDROID_CACHES}: fills the Gradle cache with kozoResolve (nothing built)")
    prune = step(caches, "Prune superseded android caches (main keeps 1)")
    need("        if: steps.android-gradle-save.outcome == 'success' || steps.android-ndk-save.outcome == 'success'\n" in prune
         and 'run: sh scripts/ci-prune-caches.sh "$(( $(date +%s) + 50 ))" 1 "android-gradle-v1-${{ runner.os }}-" '
             '"android-ndk-v1-${{ runner.os }}-"\n' in prune,
         f"{ANDROID_CACHES}: after a save, the prune keeps the newest 1 android-gradle-v1 and android-ndk-v1")
    need("actions/cache/save@" not in release and "mode: save" not in release, f"{RELEASE}: a release never saves a cache")
    for name in (CI, DEPLOY):
        need(not any(x in files[name] for x in ("android-gradle-v1", "android-ndk-v1", "kozoResolve")),
             f"{name}: the android caches are android-caches.yml's alone")
    gradle_dirs = ("~/.gradle/wrapper/dists ~/.gradle/caches/modules-2/files-* ~/.gradle/caches/modules-2/metadata-* \\\n"
                   "              ~/.gradle/caches/*/kotlin-dsl ~/.gradle/caches/*/generated-gradle-jars ~/.gradle/caches/*/transforms\n")
    need("          GRADLE_HIT: ${{ steps.android-gradle.outputs.cache-hit }}\n" in sdk
         and "          NDK_HIT: ${{ steps.android-ndk.outputs.cache-hit }}\n" in sdk
         and f'          if [ "$GRADLE_HIT" != true ]; then\n            rm -rf {gradle_dirs}          fi\n' in sdk
         and f'          if [ "$NDK_HIT" != true ]; then rm -rf "$ANDROID_HOME/ndk/{ndk_pin}"; fi\n' in sdk
         and '"$HOME/.gradle"' not in sdk and "~/.gradle;" not in sdk
         and -1 < sdk.find('rm -rf "$ANDROID_HOME/ndk/') < sdk.find("pkgs=()"),
         f"{RELEASE}: the android SDK step clears exactly the directories of a cache that was not an exact hit, first")
    build = step(android, "Build and check kozo-android.apk")
    need('timeout -k 10 180 android/bridge-test.sh > "$RUNNER_TEMP/bridge-test.log" 2>&1 & bridge=$!\n' in build
         and 'if ! wait "$bridge"; then cat "$RUNNER_TEMP/bridge-test.log"; exit 1; fi\n' in build,
         f"{RELEASE}: the android build runs the bridge tests beside it, 3 minutes at most, and fails with them")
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
        r"    with:\n      policy-ref: ([0-9a-f]{40})\n      max-timeout: 60\n      forbid-pr-cache-save: true\n\n",
        ci, re.M)
    need(policy is not None, "ci.yml `ci-policy` must call reusable-ci-policy.yml@<sha> with policy-ref, max-timeout: 60, "
         "forbid-pr-cache-save: true and nothing else (no notarize timeouts: no job notarizes)")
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

    for name in (CI, SIMULATION):
        pinned(name, r'OTP_VERSION: "([^"]+)"', "otp")
        pinned(name, r'GLEAM_VERSION: "([^"]+)"', "gleam")
    pinned(BEAMC, r"^VERSION=(\S+)".replace("^", "(?m)^"), "beamc")
    for name in (BUILD, WORKERS_BUILD):
        pinned(name, r"/beamc-(v[\d.]+\d)", "beamc")
    pinned(PION, r"PION_REV=(\w+)", "pion")
    pinned(PION, r"INVAR_REV=(\w+)", "invar")
    for manifest in (UI, WEB, ANDROID, IOS):
        pinned(manifest, r'invar\.git", rev = "(\w+)"', "invar")

    # Listing uses the paged publication, search uses Redis, and only legacy
    # maintenance may call the raw workspace walker (AGENTS.md §1.1).
    search = block(files[OPS], 'name: "doc.search"', "\n    Op(")
    need("reconcile.read_sync(" in search and "index.search(" in search,
         "doc.search must query the Redis index for the pinned publication")
    for scan in (*STORAGE_SCANS, "walk("):
        need(scan not in search, f"doc.search must never scan the storage: found `{scan}`")

    listing = block(files[OPS], 'name: "doc.list"', "\n    Op(")
    need("service.check_limit(" in listing and "published.list_page(" in listing,
         "doc.list must validate the page limit and query the published directory index")
    for scan in (*STORAGE_SCANS, "walk(", "index.list_page("):
        need(scan not in listing, f"doc.list must only page the published directory index: found `{scan}`")

    page = block(files[PUBLISHED], "pub fn list_page(", "\n}\n")
    walk = block(files[PUBLISHED], "fn walk(", "\n}\n")
    need("walk(view, Some(position), folder, recursive, limit," in page and "state.children(" in walk,
         f"{PUBLISHED}: list_page must walk indexed children with the requested page budget")
    for call in (*STORAGE_SCANS, *STORAGE_WRITES, "state.objects("):
        need(call not in page and call not in walk,
             f"{PUBLISHED}: directory paging may only read a page of indexed children: found `{call}`")

    for name, source in files.items():
        if not name.startswith(("server/src/", "workers/src/")):
            continue
        code = re.sub(r"^\s*//[^\n]*", "", source, flags=re.M)
        need("service.list_page" not in code, f"{name}: the raw folder listing is retired")
        if name == SERVICE:
            need(not re.search(r"\bfn\s+(search|list_page)\s*\(", code),
                 f"{SERVICE}: raw storage search and folder listing are retired")
            code = re.sub(r"\bpub\s+fn\s+scan_all\s*\(", "", code, count=1)
        if name != LEGACY:
            need(not re.search(r"\bscan_all\b", code),
                 f"{name}: only legacy maintenance may use the raw workspace walker (scan_all)")
        if not name.startswith("server/src/kozo/maintenance/"):
            need(not re.search(r"^import kozo/maintenance/(legacy|migrate|tree)\b", code, re.M),
                 f"{name}: legacy source reads must stay in maintenance")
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
    for source in ("server/src", "workers/src"):
        for path in sorted((root / source).rglob("*.gleam")):
            files.setdefault(path.relative_to(root).as_posix(), path.read_text(encoding="utf-8"))
    return files


def self_test(files):
    search = block(files[OPS], 'name: "doc.search"', "\n    Op(")
    listing = block(files[OPS], 'name: "doc.list"', "\n    Op(")
    search_binding = re.search(r"\buse\s+\w+\s*<-\s*indexed\s*\(\s*reconcile\.read_sync\b", search)
    assert search_binding, "doc.search must bind the pinned index read"
    search_binding = search_binding[0]
    workspace = "let ws = synced_docs(ctx, ws_id, view)\n        "
    expected_errors = {
        "search scans the storage": "doc.search must never scan the storage: found `scan_all(`",
        "search falls back to a listing": "doc.search must never scan the storage: found `.list(`",
        "search reads documents": "doc.search must never scan the storage: found `service.get(`",
        "search without the index": "doc.search must query the Redis index for the pinned publication",
        "search ignores the published cursor": "doc.search must query the Redis index for the pinned publication",
        "doc.list accepts an unchecked page limit": "doc.list must validate the page limit and query the published directory index",
    }
    mutations = [
        ("second job", CI, None, "\n  extra:\n    runs-on: ubuntu-latest\n"),
        ("ci-policy unpinned", CI, "reusable-ci-policy.yml@", "reusable-ci-policy.yml@main #"),
        ("ci-policy ref drift", CI, "      policy-ref: ", "      policy-ref: 0"),
        ("ci-policy allows PR cache saves", CI, "forbid-pr-cache-save: true", "forbid-pr-cache-save: false"),
        ("ci-policy timeout raised", CI, "      max-timeout: 60\n", "      max-timeout: 90\n"),
        ("setup-pion drift", DEPLOY, "setup-pion@", "setup-pion@main #"),
        ("setup-pion drift in release", RELEASE, "setup-pion@", "setup-pion@main #"),
        ("a notarize timeout allowed", CI, "      forbid-pr-cache-save: true\n",
         "      forbid-pr-cache-save: true\n      allow-notarize-timeouts: release.yml:android\n"),
        ("release job above 10 minutes", RELEASE, "    timeout-minutes: 8\n", "    timeout-minutes: 11\n"),
        ("release timeout as an expression", RELEASE, "    timeout-minutes: 8\n",
         "    timeout-minutes: ${{ startsWith(github.ref, 'refs/tags/') && 20 || 3 }}\n"),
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
        ("android caches on pull requests", ANDROID_CACHES, "  workflow_dispatch:\n", "  pull_request:\n  workflow_dispatch:\n"),
        ("android caches from any branch", ANDROID_CACHES, "    branches: [main]\n", "    branches: ['**']\n"),
        ("android caches from forks", ANDROID_CACHES, "github.repository == 'AFK-surf/Kozo' && ", ""),
        ("android caches off main", ANDROID_CACHES, " && github.ref == 'refs/heads/main'\n", "\n"),
        ("android caches timeout raised", ANDROID_CACHES, "timeout-minutes: 10", "timeout-minutes: 30"),
        ("android caches without a concurrency group", ANDROID_CACHES, "\nconcurrency:\n  group: android-caches\n", "\n"),
        ("actions: write for the android caches workflow", ANDROID_CACHES, "\npermissions:\n  contents: read\n", "\npermissions:\n  contents: read\n  actions: write\n"),
        ("second android caches job", ANDROID_CACHES, None, "\n  extra:\n    runs-on: ubuntu-latest\n"),
        ("android Gradle cache saved on a hit", ANDROID_CACHES, "        if: steps.android-gradle.outputs.cache-hit != 'true'\n        uses: actions/cache/save", "        uses: actions/cache/save"),
        ("android Gradle cache saved under another key", ANDROID_CACHES, "key: ${{ steps.android-gradle.outputs.cache-primary-key }}", "key: android-gradle-v1-x"),
        ("NDK cache saved under another key", ANDROID_CACHES, "key: ${{ steps.android-ndk.outputs.cache-primary-key }}", "key: ${{ steps.android-gradle.outputs.cache-primary-key }}"),
        ("android Gradle lookup paths drift", ANDROID_CACHES, "            ~/.gradle/caches/*/transforms\n          key: android-gradle-v1", "          key: android-gradle-v1"),
        ("NDK installed on another version", ANDROID_CACHES, '"ndk;27.2.12479018"', '"ndk;27.3.13750724"'),
        ("android prune keeping 2", ANDROID_CACHES, ' + 50 ))" 1 "android-gradle-v1-', ' + 50 ))" 2 "android-gradle-v1-'),
        ("NDK caches unpruned", ANDROID_CACHES, ' "android-ndk-v1-${{ runner.os }}-"\n', "\n"),
        ("android caches in deploy.yml", DEPLOY, None, "\n# android-gradle-v1\n"),
        ("android caches in ci.yml", CI, None, "\n# android-gradle-v1\n"),
        ("release saves a cache", RELEASE, None, "\n      - uses: actions/cache/save@x # v4\n        with:\n          path: ~/.gradle\n          key: k\n"),
        ("release Gradle key drifts", RELEASE, "'android/gradle.properties', 'android/gradle/wrapper", "'android/gradle.properties', 'android/x/wrapper"),
        ("release Gradle paths drift", RELEASE, "            ~/.gradle/caches/*/transforms\n          key: android-gradle", "          key: android-gradle"),
        ("NDK pin drifts from its cache", RELEASE, 'pkgs+=("ndk;27.2.12479018")', 'pkgs+=("ndk;27.3.13750724")'),
        ("release bridge tests dropped", RELEASE, '          timeout -k 10 180 android/bridge-test.sh > "$RUNNER_TEMP/bridge-test.log" 2>&1 & bridge=$!\n', ""),
        ("bridge tests without their timeout", RELEASE, "timeout -k 10 180 android/bridge-test.sh", "android/bridge-test.sh"),
        ("half-restored NDK taken as installed", RELEASE, '          if [ "$NDK_HIT" != true ]; then rm -rf "$ANDROID_HOME/ndk/27.2.12479018"; fi\n', ""),
        ("half-restored Gradle cache kept", RELEASE, "            rm -rf ~/.gradle/wrapper/dists", "            true ~/.gradle/wrapper/dists"),
        ("all of ~/.gradle cleared", RELEASE, "            rm -rf ~/.gradle/wrapper/dists", '            rm -rf "$HOME/.gradle" ~/.gradle/wrapper/dists'),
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
        ("Workers beamc drift", WORKERS_BUILD, "/beamc-v", "/beamc-v9"),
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
        ("simulation on pull requests", SIMULATION, "  workflow_dispatch:\n", "  pull_request:\n  workflow_dispatch:\n"),
        ("simulation on branch pushes", SIMULATION, "  schedule:\n", "  push:\n    branches: [main]\n  schedule:\n"),
        ("simulation in shards", SIMULATION, "    timeout-minutes: 60\n", "    timeout-minutes: 60\n    strategy:\n      matrix: {a: [1]}\n"),
        ("simulation timeout raised", SIMULATION, "timeout-minutes: 60", "timeout-minutes: 90"),
        ("second simulation job", SIMULATION, None, "\n  extra:\n    runs-on: ubuntu-latest\n"),
        ("simulation may write contents", SIMULATION, "      actions: read\n", "      contents: write\n"),
        ("simulation's OTP drifts", SIMULATION, 'OTP_VERSION: "', 'OTP_VERSION: "9'),
        ("release asks for a separate beamc", RELEASE, "          scripts/fetch-beamc.sh\n", "          scripts/fetch-beamc.sh --simulation\n"),
        ("simulation asks for a separate beamc", SIMULATION,
         "          ../scripts/fetch-beamc.sh\n", "          ../scripts/fetch-beamc.sh --simulation\n"),
        ("a workflow beside them", TESTFLIGHT, None, None),
        ("search scans the storage", OPS, search,
         search.replace(search_binding, workspace + "let _ = service.scan_all(ws)\n        " + search_binding, 1)),
        ("search falls back to a listing", OPS, search,
         search.replace(search_binding, workspace + 'let _ = ws.storage.list("")\n        ' + search_binding, 1)),
        ("search reads documents", OPS, search,
         search.replace(search_binding, workspace + "let _ = service.get(ws, q)\n        " + search_binding, 1)),
        ("search without the index", OPS, search, search.replace("index.search(", "other.find(", 1)),
        ("search ignores the published cursor", OPS, search,
         search.replace("reconcile.read_sync(", "other.read_sync(", 1)),
        ("a storage search in the service", SERVICE, None, "\npub fn search(ws) { scan_all(ws) }\n"),
        ("raw folder listing restored", SERVICE, None, "\npub fn list_page(ws) { ws.storage.list(\"\") }\n"),
        ("doc.list bypasses the published index", OPS, "with(published.list_page(",
         "with(service.list_page("),
        ("doc.list accepts an unchecked page limit", OPS, listing,
         listing.replace("service.check_limit(", "other.unchecked_limit(", 1)),
        ("doc.list adds a raw storage fallback", OPS, "use page <- with(published.list_page(",
         'let _ = ws.storage.list("")\n        use page <- with(published.list_page('),
        ("list_page bypasses its page budget", PUBLISHED, "walk(view, Some(position), folder, recursive, limit,",
         "walk(view, Some(position), folder, recursive, 1000000,"),
        ("list_page walks raw storage", PUBLISHED, "use page <- result.try(state.children(",
         'let _ = view.storage.list("")\n      use page <- result.try(state.children('),
        ("list_page mutates storage", PUBLISHED, "use page <- result.try(state.children(",
         'let _ = view.storage.delete("")\n      use page <- result.try(state.children('),
        ("a request walks the workspace", OPS, None, "\nfn every(ws) { service.scan_all(ws) }\n"),
        ("a request takes a reference to the workspace walker", OPS, None,
         "\nfn every(ws) {\n  let scan = service.scan_all\n  scan(ws)\n}\n"),
        ("a request imports legacy enumeration", OPS, "import gleam/bit_array",
         "import kozo/maintenance/legacy as old\nimport gleam/bit_array"),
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
        assert mutated != text, (label, "mutation did not change source")
        errors = check({**files, name: mutated})
        expected = expected_errors.get(label)
        rejected = expected in errors if expected else bool(errors)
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
