# Kozo — Architecture & Product Design (Aligned)

## 1. Product Goal
Kozo is a minimalist, distraction-free, multi-tenant, agent-first writing app:
- **Web frontend**: Pion + Invar (`wasm32` + WebGL2); the same program natively on Android (Invar's EGL/GLES3 host, `kozo-android.apk`)
- **Backend**: Gleam + `beamc` (`v2026.12.8` AOT native binary), **zero external services**, **stateless process** (all state in the instance storage)
- **Storage**: one instance storage per deployment: local filesystem, OTP native `ssh_sftp` (Linux, macOS, `rsync.net`) or an S3-compatible bucket (AWS S3, Cloudflare R2, MinIO) over OTP `httpc` + `ssl` with pure-Gleam SigV4
- **Auth & Tenancy**: pluggable sign-in providers (GitHub today) + one instance password (on by default when no provider is configured) + multi-tenant Workspaces
- **Media, Interop & Publishing**: Image/Video upload + Range streaming, Markdown/ZIP import & export, single-document public sharing
- **Agent-First**: 100% human/agent capability parity via `ops.gleam` (REST + OpenAPI + MCP)

## 2. Repository Layout
```text
server/                 # Gleam + OTP 29 backend (compiled to one native file via beamc v2026.12.8)
  native/               # kozo_boot (entry: boots OTP from compiled-in app specs)
  release.escript       # app specs + beamc inputs
  priv/                 # the web app's directory: a stand-in page here, the real web build embedded by beamc --embed
  src/kozo/
    ops.gleam           # Single source of truth for REST, OpenAPI, MCP
    store/              # control plane: `.kozo/*.json` entities on the instance Storage (no local state)
    storage/            # 9-primitive Storage interface + scoped + LocalFs + OtpSsh (ssh_sftp) + S3 (SigV4, XML, loopback S3) + KOZO_STORAGE
    auth/               # sign-in providers (GitHub), instance password, users + identities, signing key, web sessions, hashed PATs
    workspace/          # multi-tenant workspaces, members, invites, RBAC
    doc/                # Markdown parser/serializer, documents by path, binary:match search, doc.edit
    share/              # SSR HTML + .md + whitelisted asset streaming (/s/<token>)
    http/               # mist/wisp router, SSE events, Range streaming, route parity gate
ui/                     # Pion + Invar Web frontend (wasm32 + WebGL2)
  packages/
    kozo_core/          # Pure Pion document state, Markdown<->RichDoc bridge, diff merge, API client
    kozo_golden/        # Runs spec/markdown-golden through kozo_core
    kozo_ui/            # Paper canvas, vanishing Liquid Glass chrome, RichDoc editor, media player
    kozo_shots/         # Offscreen PNG evidence (film::picture)
    kozo_web/           # wasm32 entrypoint + self-hosted sliced WOFF2 fonts
    kozo_android/       # Android entrypoint (android_arm64/android_x64) + native/kozo_bridge.c (app calls -> Java)
android/                # Gradle app surf.afk.kozo: Invar's Java host (pinned invar) + Kozo's bridge (surf.afk.kozo.net:
                        #   HTTP, cookies, 401 refresh, API token, SSE, streamed uploads, loopback media reader), tests
spec/
  markdown-golden/      # Shared Markdown <-> block-tree JSON corpus verified by both Gleam and Pion
scripts/
  fetch-beamc.sh        # Downloads & SHA256-verifies AFK-surf/beamc v2026.12.8 release binary + runtimes
  build-server-beamc.sh # Gleam + OTP + static crypto/asn1 NIFs + web app (kozo/priv) -> ONE file server/build/native/kozo
  build-static-nifs.sh  # OTP's crypto/asn1rt_nif C sources -> one static NIF archive beamc links in, and the synchronous standard_error (fetch-otp-src.sh pins the source)
  smoke-beamc.sh        # copies that file alone into an empty dir: smoke, HTTP, then e2e-single-file.py
  e2e-single-file.py    # zero-config password sign-in; web app + fonts, sign-in, docs, Range media, share, PAT + MCP over local://, ssh:// and s3://
  build-release.sh      # one release binary per target (OpenBSD cross: openbsd-sysroot.sh + openbsd-cc.sh)
  fetch-pion.sh         # Installs the pinned pionc and invar
  fetch-fonts.sh        # Fetches the self-hosted font presets (pinned, SHA-256 checked) + fonts-css.py
  build-web.sh          # wasm32 web app + kozo.js page bridge + fonts
  build-android-apk.sh  # kozo-android.apk: pionc staticlibs -> NDK-linked libinvar_android.so x2 ABIs, Gradle, apksigner
  ci-lanes.sh           # The two CI lanes (server, ui)
  check-ci-policy.sh    # Enforces single-job <= 3m CI policy
```

## 3. Core Architectural Decisions (D1–D14)
- **D1 Closed Block Set**: 8 `RichDoc` blocks (`Paragraph`, `Heading`, `BulletItem`, `OrderedItem`, `CheckItem`, `Blockquote`, `CodeBlock`, `Divider`) + `Image` + `Video` (`![](assets/….<ext>)`) + `RawBlock`.
- **D2 `RawBlock` Fallback**: Unrecognized constructs (tables, math, HTML, footnotes) stay verbatim in monospace `RawBlock`, editable as plain text. No separate source-mode toggle in v1.
- **D3 Block-Level Source Preservation**: Each block caches its original raw Markdown slice; only edited blocks are re-serialized (`serialize(parse(md)) == md`).
- **D4 Content-Hash Revision**: `rev = sha256(file_bytes)`, `updated_at = stat.mtime`. Frontmatter stores only `id`, `title`, `font`, `tags`.
- **D5 Path Is Identity**: A document is `<folder>/<slug>.md` and is identified by that path; nothing stores or derives an id. External files are documents as they are, with or without frontmatter; Kozo writes frontmatter only for an explicit title, font or tags. New names are slugified and disambiguated (`-2`, `-3`); `doc.move(from, to)` keeps the bytes and makes the shares of `from` point at `to`.
- **D6 No Index**: Listing is `storage.list` per folder (titles, fonts and tags from the first 4 KiB of each file on request); full-text search reads every document for the query and scans with `binary:match` (CJK substring native). Nothing is cached between requests, so any replica answers from the storage alone.
- **D7 Stateless Server, Control Plane in Storage**: The `kozo` process keeps nothing on local disk and caches no entity, so restarts lose nothing and replicas can share one storage. Control-plane entities are JSON files under `.kozo/` of the instance storage: `users/<usr_id>.json` (profile, linked `identities`, `workspace_ids` + `token_hashes` indexes, so listing reads only the caller's files), `identities/<provider>/<sha256(subject)>.json` (`{ user_id, provider, subject }`: which user a provider account signs in as), `workspaces/<ws_id>.json` (name, members with roles, pending invites), `tokens/<sha256>.json` (PATs: hash, prefix, scopes, `revoked`), `sessions/<sha256>.json` + `session_families/<id>.json` (web refresh tokens), `shares/<token>.json`, `signing_key.json`, `password` (the instance password, plain text, when password sign-in uses the file). Every file carries `"v"` (schema version). Writes are `write_atomic`; a node serializes its own read-modify-write of one entity with a lock; two replicas updating the same entity at the same instant is last-writer-wins (no CAS in the storage). Index updates are ordered so a crash only leaves stale index entries, which readers skip. Audit events (login, PAT create/revoke, membership and invite changes, workspace create/delete, logout) are JSON lines on stdout.
- **D8 Web Sessions & PATs**: Sign-in providers (`kozo/auth/provider.AuthProvider { id, label, start, finish }`, GitHub first) run the web flow at `GET /auth/{provider}` + `/auth/{provider}/callback` with a stateless `state` (HMAC with the instance key: provider id + nonce + expiry + return path, so a state only works at the provider that started it; double-submitted in a short `HttpOnly` cookie; same-site return paths only); a provider that is not enabled answers 404, and the public op `auth.providers` lists the enabled ones for the sign-in page. A provider only turns a callback `code` into an `ExternalProfile { provider, subject, name, email, avatar_url }`; the rest is shared: the first sign-in of an account `(provider, subject)` creates a user `usr_<ULID>`, its identity file and a personal workspace, later ones refresh the profile fields the provider still gives. Users have no unique handle: `name` is a display name from the provider, never checked for uniqueness, and accounts are never linked by name or email. Password sign-in is the one way in that is not an `AuthProvider`: `POST /auth/password` with `{ "password" }` (cross-site refused, 404 when off) checks one instance password in constant time and signs in `ExternalProfile { provider: "password", subject: "owner" }` through the same shared path, answering `{ user }`. It is on when `KOZO_PASSWORD` is set (used as it is, never written anywhere) or, by default, when no other provider is configured; then the password is the plain-text file `.kozo/password` (the first start writes a random 24-character one and says so on stderr), read at every attempt so replicas and an operator's edit agree. No hashing, no registration, no password changes in the app: it is the operator's secret. `auth.providers` lists it as `{ id: "password", kind: "password", login_url: "/auth/password" }` beside the OAuth ones (`kind: "oauth"`). Sign-in issues a pair: `kozo_access` (15 min, `{uid, sid, exp}` signed, verified without storage IO) and `kozo_refresh` (30 days, `Path=/auth`, only sha256 stored). `POST /auth/refresh` rotates the refresh token (old one `revoked` + `replaced_by` + `rotated_at`); replay of a replaced one revokes its whole family, except within 10 s of its rotation (two tabs refreshing at once), which answers 409 and keeps the cookies. `POST /auth/logout` revokes the family and clears both cookies. The signing key is created on first start in `.kozo/signing_key.json` (32 random bytes + `kid`) and read back by every start and replica; a replica seeing an unknown `kid` reloads it (rate-limited). Agent PATs (`Authorization: Bearer`) store only sha256 + prefix, carry scopes (`read`/`write`/`share`/`admin`), are created from a web session (or an `admin` PAT, never exceeding its scopes) and revoke at once.
- **D9 Instance Storage**: `KOZO_STORAGE=local:///path`, `ssh://user@host[:port]/path` (`/~/path` = relative to the login directory) or `s3://bucket[/prefix]` is chosen per deployment, not per workspace; workspaces are namespaces `workspaces/<ws_id>/` of it (`port.scoped`, which refuses `..`, absolute paths and empty segments). `OtpSsh` logs in with the operator's key (`KOZO_SSH_KEY_FILE` or `KOZO_SSH_KEY`, OpenSSH/PEM, Ed25519/ECDSA/RSA) and requires the pinned host key `KOZO_SSH_HOST_KEY_FP` (start fails on mismatch; `kozo ssh-fingerprint` prints the server's). The server never connects to user-supplied addresses, so it needs no SSRF guard. Deleting a workspace removes its record; its files stay for the operator.
- **D9a S3 Storage**: `S3` (`kozo/storage/s3`) speaks the S3 REST API itself: OTP `httpc` + `ssl` (system CAs) for transport, AWS SigV4 in Gleam on `:crypto` (`s3_sigv4`, checked against AWS's published vectors), the few XML answers parsed by hand (`s3_xml`: `ListObjectsV2`, `InitiateMultipartUpload`, errors, entities); no SDK, no `xmerl`, no new OTP application. Settings come from `KOZO_S3_*`, else the standard `AWS_*` variables: a custom endpoint (R2, MinIO) defaults to region `auto` and path-style, AWS to `us-east-1` and virtual-hosted style (path-style for bucket names with a `.`); session tokens are signed. Start-up runs `ListObjectsV2 max-keys=1` on the prefix, so a wrong key, region or bucket stops the start. Files are objects under the prefix and directories are only key prefixes (no marker objects): `mkdir_p` checks the path, a directory exists while something is below it, `list` pages through `ListObjectsV2 delimiter=/`, `stat` is `HEAD` then a one-key listing, `delete` of a missing file is `NotFound` and of a non-empty directory an error (as on disk). `write_atomic` is one `PUT` (S3 replaces objects atomically). `open_temp_write` buffers up to `KOZO_S3_PART_SIZE` (8 MiB): smaller uploads are one `PUT` at `commit`; larger ones become a multipart upload to `.kozo/.uploads/<random>`, one part per full buffer (memory stays at one part), completed at `commit`, copied server-side to the target and deleted; `abort`, a failed part or the opener's exit aborts the upload. Requests are retried up to 3 times with backoff on connection errors, 429 and 5xx, except the multipart `POST`s, which are retried only on 429/503. `doc.move` is `read_all` + `write_atomic` + `delete` on every storage (no rename primitive). `kozo smoke`, the tests and `e2e-single-file.py` run against a loopback S3 that recomputes every SigV4 signature independently.
- **D10 SFTP Atomicity**: OTP 29 `ssh_sftp:rename/3` natively uses `posix-rename@openssh.com` when advertised (atomic overwrite). Fallback for servers without it: `write .tmp -> delete -> rename` with crash recovery completing dangling `.tmp`.
- **D11 Bounded Concurrency, Zero Server Disk Cache**: Single SSH connection per instance with bounded concurrent SFTP channel semaphore (default 4; callers queue). Large uploads stream through `open_temp_write` (write chunks, hash as they arrive, `commit` to the content address) in constant memory. Media Range streaming passes directly through `pread` with `Cache-Control: public, max-age=31536000, immutable`. No ffmpeg/transcoding; image dimensions are read from the file's first bytes when asked for. A download without `Range` of a file over 8 MiB is sent in 1 MiB pieces; one `Range` answer carries at most 8 MiB.
- **D12 Public Share SSR**: `/s/<token>` renders minimal static HTML + inline CSS using the document's font preset (the self-hosted faces from the embedded `/fonts/kozo-fonts.css`, no CDN), plus `/s/<token>.md` (and `Accept: text/markdown`) for raw Markdown. `/s/<token>/assets/<hash>` strictly whitelists hashes referenced by that document. Live-bound + one-click revoke in v1.
- **D13 Agent Editing & Safety**: String-anchored `doc.edit { edits: [{ old_text, new_text }] }` (unique match required) + `doc.write` with `base_rev` (409 + latest body on conflict). Deletions move to `.trash/`. Large media uploads via Bearer HTTP `PUT` streamed into `open_temp_write` (no server-side URL import). Human editor receives SSE `doc.changed` and preserves cursor or merges with `pion-packages/diff` (conflict copy fallback, never silent loss).
- **D14 Mechanical Parity**: Web UI calls only `ops.gleam` endpoints + SSE; CI asserts no stray business routes. MCP v1 exposes tools projected from `ops.gleam`.

## 4. Typography & Aesthetic
- Solid paper canvas (`Light` warm paper / `Dark` warm charcoal / `Sepia`), OKLCH muted ink, centered ~680pt measure (adjustable narrow/medium/wide), generous CJK line-height (`1.75–1.85`).
- Vanishing Chrome: floating `packages/lg` Liquid Glass islands fade after 800ms of typing, reappearing on pointer movement or `Cmd+K` / `Esc`.
- Three self-hosted font presets (sliced CJK WOFF2 + Invar `H.setCjkFace` with weight compensation & `pwid`):
  - `sans`: Inter + system PingFang SC / Noto Sans SC
  - `serif`: Source Serif 4 + Noto Serif SC (Source Han Serif)
  - `mono`: JetBrains Mono + Sans CJK companion

## 5. Phased Execution Roadmap
- **Phase 0 (Foundation & Smoke Gate)**: Repo scaffold, `scripts/fetch-beamc.sh` (`v2026.12.8`), `beamc` native build smoke of Gleam + OTP `ssh_sftp`/`ssl`/`crypto` NIF + `mist`/`wisp`, minimal Invar Web paper shell, shared golden Markdown fixture, single-job `< 3m` CI.
- **Phase 1 (Backend Control Plane & Unified Storage)**: stateless control plane in `.kozo/` of the instance storage, GitHub OAuth + access/refresh web sessions + hashed PATs, Multi-Tenant Workspaces + invites, `LocalFs` + `OtpSsh` (`ssh_sftp`, pinned host key, `posix-rename` + fallback, bounded semaphore, streamed writes) + `S3` (AWS S3 / Cloudflare R2 / MinIO, SigV4, multipart streamed writes).
- **Phase 2 (Document Core, Media, Public Share & `ops.gleam` MCP/API)**: Closed 11-block Markdown engine, readable paths as identity + `.trash/` + search, `doc.edit`/`doc.write`, content-addressed streaming media + Range `206`, Markdown/ZIP import & export, `/s/<token>` SSR HTML + `.md`, `ops.gleam` -> REST/OpenAPI/MCP + SSE + route audit CI gate.
- **Phase 3 (Invar Web Editor & Top-Tier Minimalist UX)**: 11-block `RichDoc` editor + `Image`/`Video` (`packages/player`) + `RawBlock`, Vanishing Chrome + `Cmd+K` + Workspace/SSH onboarding UI, self-hosted Sans/Serif/Mono + CJK sliced WOFF2 + `setCjkFace`, SSE live sync + `diff` conflict merge, offscreen `film` PNG verification & `lg::assert_apple_ui`.
- **Phase 4 (End-to-End Integration & Polish)**: Full Web + MCP + LocalFs + real OpenSSH/SFTP E2E verification, typography & motion polish, performance & binary size audit.
