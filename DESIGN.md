# Kozo — Architecture & Product Design (Aligned)

## 1. Product Goal
Kozo is a minimalist, distraction-free, multi-tenant, agent-first writing app:
- **Web frontend**: Pion + Invar (`wasm32` + WebGL2)
- **Backend**: Gleam + `beamc` (`v2026.12.7` AOT native binary), **zero external services**
- **Storage**: Local filesystem & OTP native `ssh_sftp` (Linux, macOS, `rsync.net`)
- **Auth & Tenancy**: GitHub OAuth + Monoid-style multi-tenant Workspaces
- **Media, Interop & Publishing**: Image/Video upload + Range streaming, Markdown/ZIP import & export, single-document public sharing
- **Agent-First**: 100% human/agent capability parity via `ops.gleam` (REST + OpenAPI + MCP)

## 2. Repository Layout
```text
server/                 # Gleam + OTP 29 backend (compiled to native exe via beamc v2026.12.7)
  src/kozo/
    ops.gleam           # Single source of truth for REST, OpenAPI, MCP
    store/              # ETS + checksummed WAL + atomic snapshot + rotating audit log
    storage/            # 8-primitive Storage interface + LocalFs + OtpSsh (ssh_sftp)
    auth/               # GitHub OAuth + unified hashed Session/PAT tokens + RBAC
    doc/                # Markdown parser/serializer, derived index, binary:match search, doc.edit
    share/              # SSR HTML + .md + whitelisted asset streaming (/s/<token>)
    http/               # mist/wisp router, SSE events, Range streaming, route parity gate
ui/                     # Pion + Invar Web frontend (wasm32 + WebGL2)
  packages/
    kozo_core/          # Pure Pion document state, Markdown<->RichDoc bridge, diff merge, API client
    kozo_golden/        # Runs spec/markdown-golden through kozo_core
    kozo_ui/            # Paper canvas, vanishing Liquid Glass chrome, RichDoc editor, media player
    kozo_shots/         # Offscreen PNG evidence (film::picture)
    kozo_web/           # wasm32 entrypoint + self-hosted sliced WOFF2 fonts
spec/
  markdown-golden/      # Shared Markdown <-> block-tree JSON corpus verified by both Gleam and Pion
scripts/
  fetch-beamc.sh        # Downloads & SHA256-verifies AFK-surf/beamc v2026.12.7 release binary + runtimes
  build-server-beamc.sh # Gleam + OTP -> server/build/native (beamc-linked release, no Erlang VM)
  smoke-beamc.sh        # HTTP, crypto, ssh_sftp and ssl checks inside that executable
  fetch-pion.sh         # Installs the pinned pionc and invar
  fetch-fonts.sh        # Fetches the self-hosted font presets (pinned, SHA-256 checked) + fonts-css.py
  build-web.sh          # wasm32 web app + kozo.js page bridge + fonts
  ci-lanes.sh           # The two CI lanes (server, ui)
  check-ci-policy.sh    # Enforces single-job <= 3m CI policy
```

## 3. Core Architectural Decisions (D1–D14)
- **D1 Closed Block Set**: 8 `RichDoc` blocks (`Paragraph`, `Heading`, `BulletItem`, `OrderedItem`, `CheckItem`, `Blockquote`, `CodeBlock`, `Divider`) + `Image` + `Video` (`![](assets/….<ext>)`) + `RawBlock`.
- **D2 `RawBlock` Fallback**: Unrecognized constructs (tables, math, HTML, footnotes) stay verbatim in monospace `RawBlock`, editable as plain text. No separate source-mode toggle in v1.
- **D3 Block-Level Source Preservation**: Each block caches its original raw Markdown slice; only edited blocks are re-serialized (`serialize(parse(md)) == md`).
- **D4 Content-Hash Revision**: `rev = sha256(file_bytes)`, `updated_at = stat.mtime`. Frontmatter stores only `id`, `title`, `font`, `tags`.
- **D5 Human-Readable Paths**: `<folder>/<slug>.md` with stable ULID `id` in frontmatter. External files without `id` receive a deterministic path-derived read-only ID without mutating the file until edited or shared. Duplicate `id` from external copy keeps the lexicographically earlier path and treats the copy as un-ID'd.
- **D6 Derived Index & Search**: In-memory ETS index reconciled via `(path, size, mtime)` on list/open; full-text search via `binary:match` (CJK substring native).
- **D7 Control Plane (`ETS + WAL`)**: Pure OTP `GenServer` + `ETS` + length-prefixed checksummed WAL with `datasync` + schema-versioned records + atomic snapshot + separate rotating audit log + single-instance data-dir lock. Multi-node is explicitly out of scope behind the `Store` module boundary.
- **D8 SSH Deploy Key**: Per-workspace server-generated Ed25519 keypair (encrypted at rest via master key AES-256-GCM); UI displays public key for `authorized_keys`; host key pinned via TOFU; zero-downtime key rotation (`workspace.rotate_ssh_key`). No user-supplied private keys or passwords.
- **D9 Immutable Backend & SSRF Guard**: Storage backend chosen at workspace creation. Multi-tenant `LocalFs` is strictly jailed to `<data>/ws/<id>/`. `OtpSsh` and `asset.import_url` share a single DNS-pinning guard (resolve once -> block RFC1918/loopback/link-local/metadata -> connect to resolved IP).
- **D10 SFTP Atomicity**: OTP 29 `ssh_sftp:rename/3` natively uses `posix-rename@openssh.com` when advertised (atomic overwrite). Fallback for servers without it: `write .tmp -> delete -> rename` with crash recovery completing dangling `.tmp`.
- **D11 Bounded Concurrency, Zero Server Disk Cache**: Single SSH connection per workspace with bounded concurrent SFTP channel semaphore. Media Range streaming passes directly through `pread` with `Cache-Control: public, max-age=31536000, immutable`. No ffmpeg/transcoding; image dimensions read from file headers into derived index.
- **D12 Public Share SSR**: `/s/<token>` renders minimal static HTML + inline CSS using the document's font preset, plus `/s/<token>.md` (and `Accept: text/markdown`) for raw Markdown. `/s/<token>/assets/<hash>` strictly whitelists hashes referenced by that document. Live-bound + one-click revoke in v1.
- **D13 Agent Editing & Safety**: String-anchored `doc.edit { edits: [{ old_text, new_text }] }` (unique match required) + `doc.write` with `base_rev` (409 + latest body on conflict). Deletions move to `.trash/`. Large media uploads via Bearer HTTP `PUT` (streaming) or SSRF-checked `asset.import_url`. Human editor receives SSE `doc.changed` and preserves cursor or merges with `pion-packages/diff` (conflict copy fallback, never silent loss).
- **D14 Mechanical Parity**: Web UI calls only `ops.gleam` endpoints + SSE; CI asserts no stray business routes. MCP v1 exposes tools projected from `ops.gleam`.

## 4. Typography & Aesthetic
- Solid paper canvas (`Light` warm paper / `Dark` warm charcoal / `Sepia`), OKLCH muted ink, centered ~680pt measure (adjustable narrow/medium/wide), generous CJK line-height (`1.75–1.85`).
- Vanishing Chrome: floating `packages/lg` Liquid Glass islands fade after 800ms of typing, reappearing on pointer movement or `Cmd+K` / `Esc`.
- Three self-hosted font presets (sliced CJK WOFF2 + Invar `H.setCjkFace` with weight compensation & `pwid`):
  - `sans`: Inter + system PingFang SC / Noto Sans SC
  - `serif`: Source Serif 4 + Noto Serif SC (Source Han Serif)
  - `mono`: JetBrains Mono + Sans CJK companion

## 5. Phased Execution Roadmap
- **Phase 0 (Foundation & Smoke Gate)**: Repo scaffold, `scripts/fetch-beamc.sh` (`v2026.12.7`), `beamc` native build smoke of Gleam + OTP `ssh_sftp`/`ssl`/`crypto` NIF + `mist`/`wisp`, minimal Invar Web paper shell, shared golden Markdown fixture, single-job `< 3m` CI.
- **Phase 1 (Backend Control Plane & Unified Storage)**: `ETS + WAL` store, GitHub OAuth + Cookie/PAT tokens, Multi-Tenant Workspaces + invites, `LocalFs` + `OtpSsh` (`ssh_sftp`, Ed25519 deploy key, rotation, TOFU, DNS-pinned SSRF guard, bounded semaphore).
- **Phase 2 (Document Core, Media, Public Share & `ops.gleam` MCP/API)**: Closed 11-block Markdown engine, readable paths + `.trash/` + derived index/search, `doc.edit`/`doc.write`, content-addressed streaming media + Range `206`, Markdown/ZIP import & export, `/s/<token>` SSR HTML + `.md`, `ops.gleam` -> REST/OpenAPI/MCP + SSE + route audit CI gate.
- **Phase 3 (Invar Web Editor & Top-Tier Minimalist UX)**: 11-block `RichDoc` editor + `Image`/`Video` (`packages/player`) + `RawBlock`, Vanishing Chrome + `Cmd+K` + Workspace/SSH onboarding UI, self-hosted Sans/Serif/Mono + CJK sliced WOFF2 + `setCjkFace`, SSE live sync + `diff` conflict merge, offscreen `film` PNG verification & `lg::assert_apple_ui`.
- **Phase 4 (End-to-End Integration & Polish)**: Full Web + MCP + LocalFs + real OpenSSH/SFTP E2E verification, typography & motion polish, performance & binary size audit.
