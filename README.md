# Kozo

Kozo（楮纸）是一款极简、沉浸式、Agent-First 的多租户写作应用：
- **前端**：Pion + Invar（Web `wasm32` + WebGL2，实色纸面 + 悬浮液态玻璃岛，中英文顶级排版）
- **后端**：Gleam + `beamc`（单原生可执行文件，零外部数据库/缓存/对象存储）
- **存储**：本地文件系统 & OTP 原生 `ssh_sftp`（兼容普通 Linux/macOS 与 `rsync.net`），开放 Markdown + 内容寻址媒体目录即真相源
- **认证与多租户**：GitHub OAuth + 多 Workspace（`owner` / `admin` / `member`）
- **Agent-First**：`ops.gleam` 单一操作注册表自动投影 REST / OpenAPI / MCP，人类与 Agent 100% 能力对等

详见 [`DESIGN.md`](DESIGN.md) 与 [`AGENTS.md`](AGENTS.md)。

## Self-host: one file

A release is one executable per platform — the server, OTP, OpenSSL, the web app and its fonts are all inside it. Nothing sits beside it and nothing is written beside it: all state lives in the storage `KOZO_STORAGE` names.

Download `kozo-linux-amd64`, `kozo-linux-arm64`, `kozo-macos-arm64`, `kozo-openbsd-amd64` or `kozo-openbsd-arm64` and `SHA256SUMS.txt` from the [releases](https://github.com/AFK-surf/Kozo/releases):

```sh
sha256sum -c SHA256SUMS.txt --ignore-missing
chmod +x kozo-linux-amd64 && mv kozo-linux-amd64 /usr/local/bin/kozo
```

**Local disk**

```sh
KOZO_STORAGE=local:///var/lib/kozo \
KOZO_PUBLIC_URL=https://kozo.example.com \
KOZO_GITHUB_CLIENT_ID=... KOZO_GITHUB_CLIENT_SECRET=... \
kozo serve
```

**SSH / SFTP** (any OpenSSH server or `rsync.net`; only SFTP is used, never a shell)

```sh
export KOZO_STORAGE=ssh://kozo@files.example.com/~/kozo   # /~/ = in the login directory
export KOZO_SSH_KEY_FILE=/etc/kozo/id_ed25519
kozo ssh-fingerprint                                       # trust on first use: prints SHA256:...
export KOZO_SSH_HOST_KEY_FP=SHA256:...                     # pin it; a different host key refuses to start
kozo serve
```

Any number of `kozo serve` replicas may share one storage. `kozo smoke` checks the executable on this machine (crypto, SSH/SFTP, TLS, documents); `kozo version` prints its version. SIGTERM stops it with status 0.

| Variable | Default | |
|---|---|---|
| `KOZO_STORAGE` | `local://$HOME/.kozo` | `local:///path` or `ssh://user@host[:port]/path` |
| `KOZO_BIND` / `KOZO_PORT` | `127.0.0.1` / `8080` | where it listens (put TLS in front: a reverse proxy) |
| `KOZO_PUBLIC_URL` | `http://<bind>:<port>` | the URL browsers use; OAuth callbacks and share links are built from it |
| `KOZO_GITHUB_CLIENT_ID` / `KOZO_GITHUB_CLIENT_SECRET` | — | GitHub sign-in; off without them |
| `KOZO_SSH_KEY_FILE` or `KOZO_SSH_KEY` | — | the operator's key for `ssh://` (file, or the key text) |
| `KOZO_SSH_HOST_KEY_FP` | — | required for `ssh://`: the server's `SHA256:` fingerprint |

**GitHub sign-in**: create an OAuth app (GitHub → Settings → Developer settings → OAuth Apps) with *Homepage URL* = `KOZO_PUBLIC_URL` and *Authorization callback URL* = `KOZO_PUBLIC_URL/auth/github/callback`, then set its client id and secret. The first sign-in of an account creates its user and a personal workspace.

**Agents (MCP)**: create a personal access token in the web app (or `POST /api/v1/tokens` with `{"name": "agent", "scopes": ["read", "write"]}` from a signed-in session) and point an MCP client at the Streamable HTTP endpoint:

```json
{ "mcpServers": { "kozo": { "type": "http", "url": "https://kozo.example.com/mcp",
  "headers": { "Authorization": "Bearer kozo_pat_..." } } } }
```

Every operation is an MCP tool (`doc_list`, `doc_get`, `doc_write`, `doc_edit`, `share_create`, …) and the same REST call under `/api/v1` (`GET /api/v1/openapi.json`).

## Development

Needs Gleam 1.19.2, Erlang/OTP 29.1.2, rebar3, a C compiler and OpenSSL's static `libcrypto.a` (`libssl-dev`; Homebrew `openssl@3`) on the host. The scripts install the pinned `beamc`, `pionc`, `invar` and OTP source under `~/.cache/kozo`.

```sh
cd server && gleam test                          # server tests
scripts/build-server-beamc.sh                    # the single file -> server/build/native/kozo
scripts/smoke-beamc.sh                           # copy it alone into an empty dir: smoke + end-to-end walk
scripts/build-release.sh openbsd-x86_64 dist/kozo-openbsd-amd64   # a release binary (cross for OpenBSD)
scripts/fetch-pion.sh && source scripts/pion-env.sh
$PIONC test --only-pkg ui/packages/kozo_ui       # UI tests
KOZO_SHOTS_OUT=/tmp $PIONC run ui/packages/kozo_shots   # offscreen PNGs (needs the GTK4 development packages on Linux)
bash scripts/ci-lanes.sh                         # everything CI runs
```
