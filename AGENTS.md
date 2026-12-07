# AGENTS.md — `AFK-surf/Kozo` Engineering & Architecture Rules

Read this file and [`DESIGN.md`](DESIGN.md) before changing any code. Keep this file concise (rules only, no progress logs).

## 1. Non-Negotiable Architecture Invariants

1. **Zero External Services**:
   - Never add PostgreSQL, Redis, SQLite NIF, Mnesia, or DETS. An S3-compatible bucket is only ever the instance `Storage` (`s3://`), never a cache, queue or second store beside it.
   - **The `kozo` process is stateless**: it never assumes a local persistent disk. All persistent state lives in the one instance `Storage` chosen by `KOZO_STORAGE` (`local:///path`, `ssh://user@host[:port]/path` or `s3://bucket[/prefix]`); any number of replicas may share it.
   - Control plane = JSON entity files under `.kozo/` of that storage (`users/<usr_id>.json` with the user's `identities` and `workspace_ids`/`token_hashes` index, `identities/<provider>/<sha256(subject)>.json` → `user_id`, `workspaces/<ws_id>.json` with members + invites, `tokens/<sha256>.json`, `sessions/<sha256>.json`, `session_families/<id>.json`, `shares/<token>.json`, `signing_key.json`, plain-text `password`), written with `write_atomic`, read point-wise with no cache (`kozo/store/control`). No WAL, snapshot, local lock file or ETS cache of entities. Audit events are JSON lines on stdout.
   - Document index and search are 100% derived from the storage directory and rebuilt on demand (`binary:match` in-memory scan).

2. **Open Files as Source of Truth**:
   - Workspace layout is identical across Local FS, SSH and S3: `<folder>/<slug>.md`, `assets/<sha256[0..2]>/<sha256>.<ext>`, `.trash/`.
   - Document `rev` (ETag) is `sha256(file_bytes)`; `updated_at` is `stat.mtime`. Never persist mutable revision counters inside Markdown files.
   - A document's identity is its path in the workspace (`notes/paper-and-ink.md`): no id is stored in or derived for a file, and no index of documents is kept. Reads go straight to the path; listing is `storage.list`; search reads the files it searches. A `.md` file put there by any other tool is a document as it is, with or without frontmatter. Folders are first class (`folder.create`/`folder.move`/`folder.delete`); the web UI lists one folder at a time, a page at a time (`doc.list` `recursive=false` + `limit`/`cursor`: one `storage.list` of that folder, never the folders below it, no file read), never the whole tree. Kozo writes frontmatter only when a title, font or tags are set. A move tells the public shares of that path to follow (`.kozo/shares/<token>.json` holds `{ workspace_id, path }`).

3. **Unified 9-Primitive `Storage`: `LocalFs`, OTP `ssh_sftp`, S3 over OTP `httpc`**:
   - All storage I/O goes through one minimal interface (`list`, `stat`, `read_range`, `read_all`, `write_atomic`, `delete`, `mkdir_p`, `test_connection`, `open_temp_write` → `WriteHandle(write, commit, abort)` for constant-memory streamed uploads) with three implementations: `LocalFs`, `OtpSsh` and `S3`. A workspace's files are `port.scoped(root, "workspaces/<ws_id>")`; never build paths outside it.
   - The storage backend is per instance (deployment), never per workspace. `OtpSsh` uses OTP `:ssh` + `:ssh_sftp` strictly (never assume remote shell/bash — must work on `rsync.net`), the operator's key (`KOZO_SSH_KEY_FILE`/`KOZO_SSH_KEY`) and a mandatory pinned host key (`KOZO_SSH_HOST_KEY_FP`; `kozo ssh-fingerprint` prints it).
   - `S3` (AWS S3, Cloudflare R2, MinIO) uses only OTP `httpc` + `ssl` + `:crypto`: SigV4 in Gleam (`s3_sigv4`, kept byte-exact against AWS's published vectors), XML read by hand (`s3_xml`); never an AWS SDK, `xmerl` or another OTP application. Directories are key prefixes (no marker objects; an empty folder of documents is a folder holding its hidden `.keep` file, an ordinary file on every storage); streamed writes above `KOZO_S3_PART_SIZE` are multipart uploads in constant memory, aborted on `abort` or the opener's exit; only idempotent requests are retried on connection errors and 5xx (multipart `POST`s only on 429/503). Every S3 test runs against the loopback S3 (`kozo_s3_loopback`), which verifies signatures independently.
   - Prefer OTP 29's native `posix-rename@openssh.com` atomic rename; keep `write .tmp -> delete -> rename` + crash recovery only as fallback for servers without `posix-rename`.
   - One SSH connection per instance with bounded concurrent SFTP channels (semaphore). The server never connects to user-supplied addresses (no URL import).
   - Accounts are provider-agnostic: a user is `usr_<ULID>` with a non-unique display `name` (never require or check a unique handle); a way to sign in is one `kozo/auth/provider.AuthProvider` in `Services.providers`, never provider-specific code in users, sessions, routes or ops. A provider's OAuth `state` names it and is refused at any other provider's callback.
   - Web sign-in: stateless 15-minute access token (`kozo_access`, signed with the instance key auto-created in `.kozo/signing_key.json`) + 30-day refresh token (`kozo_refresh`, `Path=/auth`, only its sha256 stored) rotated by `POST /auth/refresh`; reuse of a rotated refresh token (after a 10 s concurrent-refresh grace) revokes its whole family. PATs are stored as sha256 only. No signing-key or master-key environment variables.
   - Password sign-in (`kozo/auth/password`, `POST /auth/password`): one plain-text instance password, `KOZO_PASSWORD` else `.kozo/password` (generated on first start, read at every attempt); on with `KOZO_PASSWORD`, or by default when no other provider is configured. Never hash it, add accounts, registration or in-app password changes.

4. **Agent-First Mechanical Parity (`ops.gleam`)**:
   - Every user-facing capability MUST be declared once in `server/src/kozo/ops.gleam`, which projects REST (`/api/v1/*`), OpenAPI 3.1 (`/api/v1/openapi.json`), and MCP Streamable HTTP (`/mcp` tools).
   - CI enforces a route audit test: no business route may exist outside `ops.gleam` (allowed exceptions: static assets, sign-in provider web flow (`/auth/{provider}`, `/auth/{provider}/callback`), `POST /auth/password`, `/auth/refresh`, `/auth/logout`, `/s/<token>` public share, raw media byte streaming, `/healthz`, `/api/v1/openapi.json`, and `/mcp`).
   - `Op.policy` (`Public` or `Authenticated(scope)`) is enforced by `ops.execute` for every transport; workspace roles (`owner` > `admin` > `member`) are checked inside the operation (`kozo/workspace/access`), and a workspace the caller is not in answers 404.
   - Web UI calls only registered ops + SSE (`/api/v1/workspaces/:ws/events`).

5. **Closed 11-Block Markdown & Lossless Preservation**:
   - Document block set is strictly closed: `Paragraph`, `Heading(1..6)`, `BulletItem`, `OrderedItem`, `CheckItem`, `Blockquote`, `CodeBlock`, `Divider`, `Image`, `Video` (`![](assets/….<video-ext>)`), and `RawBlock`.
   - Unknown Markdown constructs stay in `RawBlock` verbatim. Unedited blocks keep their original source slice (`serialize(parse(md)) == md`).
   - Gleam (backend/share SSR) and Pion (frontend) Markdown parsers MUST pass the shared golden corpus in `spec/markdown-golden/` in CI.

6. **Invar Top-Tier Minimalist UI & Apple Two-Layer Craft**:
   - Content canvas is 100% solid paper (`lg::surface()`, Light/Dark/Sepia) — NEVER put Liquid Glass on prose/editor/cards/sidebar content.
   - All floating chrome (vanishing top bar, `Cmd+K` palette, drawer, menus, dialogs) MUST use `invar/packages/lg` components. Zero hand-rolled `paint::Glass::liquid` outside `invar` (enforced by static audit).
   - Never run blocking IO on the render thread (`ui::Worker` + `#render_thread`).
   - Every UI test suite MUST run `lg::assert_apple_ui(t, label=...)`.
   - Three self-hosted font presets (`sans`, `serif`, `mono`) with sliced CJK WOFF2 and Invar `setCjkFace` (`pwid` + weight compensation). No external font CDN.
   - Every visible UI change MUST include offscreen PNG evidence (`film::picture` / `invar shot`) verified visually before merge.

7. **Toolchain & CI Hard Limits**:
   - **`beamc`**: ALWAYS use prebuilt release binary **`AFK-surf/beamc` `v2026.12.8`** (`scripts/fetch-beamc.sh`). NEVER build `beamc` from Rust source locally or in CI. `scripts/smoke-beamc.sh` must pass in the native executable; never substitute stock `erl`. OTP's `zstd` module is unavailable (its NIF is not in `beamrt`): server code must not use it.
   - **One file**: `kozo` is a single executable that reads nothing beside itself: entry `kozo_boot:main/1` boots OTP from the app specs compiled into `kozo_release` (no `.boot`/`.app`/`.beam`), crypto + asn1rt_nif are static NIFs from the pinned OTP source (`scripts/build-static-nifs.sh`, found by `beamc` in `--link-extra`: no registration code, `crypto.erl`/`asn1rt_nif.erl` unpatched) with libcrypto linked in, the only patched OTP modules are `standard_error`, its start made synchronous (no process may crash while kernel starts: its report would land on stdout), and, temporarily until `beamc v2026.12.9`, `inet_udp`/`inet6_udp` sending to a connected socket's peer on Linux (v2026.12.8 hands `{any, 0}` to `sendto`, `EINVAL`: every DNS lookup was `nxdomain`), names resolve in Erlang (no `inet_gethost`), the web app and fonts are kozo's priv directory (`beamc --embed kozo/priv=<web build>`, read with `file:read_file/1` from `code:priv_dir(kozo)`; `server/priv` is the stand-in `gleam test` uses). Never ship a sidecar file, launcher script or self-extracting wrapper; `scripts/smoke-beamc.sh` runs the file alone in an empty directory.
   - **Releases**: `.github/workflows/release.yml` (tags `vYYYY.M.N` and manual runs only, never branches or PRs) builds the five platforms with `scripts/build-release.sh`; the tag is the version the binary reports (`KOZO_VERSION`, default `server/gleam.toml`); PR CI stays `ci.yml` alone.
   - **Deploy**: `.github/workflows/deploy.yml` (push to `main` and manual runs, `AFK-surf/Kozo` only, never PRs) builds `kozo` as `ci.yml` does, gates it with `version` + `smoke` alone in an empty directory, and `railway up`s only it with `deploy/railway/{Dockerfile,railway.toml}` to https://kozo.afk.surf; a deployment, not CI: `kozo_rules.py` checks it instead of the Pion linter.
   - **CI `< 3 minutes` hard cap**: Single job in `.github/workflows/ci.yml` (`timeout-minutes: 3`, warn if `> 60s`). NEVER split jobs or add matrix shards to bypass the timeout; parallelize orthogonal lanes inside the single job and cache toolchains (`beamc v2026.12.8`, `pion`, `gleam`, `otp`, `apt`).
   - **Pinned baseline**: `invar` `7ede783448ad7564eece8f5752a4d32d3aad6011`, `pion` `e5eaa5e0c82ea9c66d0163b7a7ed7a66022477f0`, `gleam` `1.19.2`, `otp` `29.1.2`, `beamc` `v2026.12.8`.

## 2. PR & Git Hygiene
- Branch off `origin/main` (`feat/<track>-<topic>`), open a PR, and wait for Architect review + green CI before merge. Never push directly to `main`.
- Commit author: use `--author="He Yang <6104981+losfair@users.noreply.github.com>"` (never bot identity).
- Never include real internal emails, tokens, or secrets in code, tests, fixtures, or PR comments (use `lin@example.com`).
- Inner-loop tests MUST target the single affected test file/package (10–30s); run full workspace checks once before push.
