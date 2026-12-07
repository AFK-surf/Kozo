# Kozo

Kozo（楮纸）是一款极简、沉浸式、Agent-First 的多租户写作应用：
- **前端**：Pion + Invar（Web `wasm32` + WebGL2，Android 原生 GLES3 同一套程序；实色纸面 + 悬浮液态玻璃岛，中英文顶级排版）
- **后端**：Gleam + `beamc`（单原生可执行文件，零外部数据库/缓存，无状态进程）
- **存储**：本地文件系统、OTP 原生 `ssh_sftp`（兼容普通 Linux/macOS 与 `rsync.net`）或 S3 兼容对象存储（AWS S3、Cloudflare R2、MinIO；纯 Gleam SigV4，无 SDK），开放 Markdown + 内容寻址媒体目录即真相源
- **认证与多租户**：零配置实例密码登录 / GitHub OAuth + 多 Workspace（`owner` / `admin` / `member`）
- **Agent-First**：`ops.gleam` 单一操作注册表自动投影 REST / OpenAPI / MCP，人类与 Agent 100% 能力对等

详见 [`DESIGN.md`](DESIGN.md) 与 [`AGENTS.md`](AGENTS.md)。

## Self-host: one file

A release is one executable per platform — the server, OTP, OpenSSL, the web app and its fonts are all inside it. Nothing sits beside it and nothing is written beside it: all state lives in the storage `KOZO_STORAGE` names.

Download `kozo-linux-amd64`, `kozo-linux-arm64`, `kozo-macos-arm64`, `kozo-openbsd-amd64` or `kozo-openbsd-arm64` and `SHA256SUMS.txt` from the [releases](https://github.com/AFK-surf/Kozo/releases):

```sh
sha256sum -c SHA256SUMS.txt --ignore-missing
chmod +x kozo-linux-amd64 && mv kozo-linux-amd64 /usr/local/bin/kozo
```

**Zero configuration**

```sh
kozo serve        # storage local://$HOME/.kozo; sign in at http://127.0.0.1:8080 with the password in
cat ~/.kozo/.kozo/password     # generated on the first start (stderr says where)
```

With no other sign-in provider configured, Kozo signs in with one instance password: `KOZO_PASSWORD` if set, else the plain-text file `.kozo/password` of the storage (created with a random password on the first start; edit it to change the password, no restart needed). It signs in one account, the instance owner.

**Local disk**

```sh
KOZO_STORAGE=local:///var/lib/kozo \
KOZO_PUBLIC_URL=https://kozo.example.com \
KOZO_PASSWORD='a long passphrase' \
kozo serve        # or KOZO_GITHUB_CLIENT_ID=... KOZO_GITHUB_CLIENT_SECRET=... for GitHub sign-in
```

**SSH / SFTP** (any OpenSSH server or `rsync.net`; only SFTP is used, never a shell)

```sh
export KOZO_STORAGE=ssh://kozo@files.example.com/~/kozo   # /~/ = in the login directory
export KOZO_SSH_KEY_FILE=/etc/kozo/id_ed25519
kozo ssh-fingerprint                                       # trust on first use: prints SHA256:...
export KOZO_SSH_HOST_KEY_FP=SHA256:...                     # pin it; a different host key refuses to start
kozo serve
```

**Cloudflare R2** (any S3-compatible store: a custom endpoint means region `auto` and path-style requests)

```sh
export KOZO_STORAGE=s3://kozo-data/prod                    # bucket, then an optional key prefix
export KOZO_S3_ENDPOINT=https://<account_id>.r2.cloudflarestorage.com
export KOZO_S3_ACCESS_KEY_ID=... KOZO_S3_SECRET_ACCESS_KEY=...   # an R2 API token's S3 credentials
kozo serve                                                 # a wrong key or bucket refuses to start
```

**AWS S3** (the standard `AWS_*` variables work too)

```sh
export KOZO_STORAGE=s3://kozo-data
export AWS_REGION=eu-west-1 AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...   # AWS_SESSION_TOKEN for STS credentials
kozo serve
```

The bucket holds objects only (`<prefix>/.kozo/…`, `<prefix>/workspaces/<id>/…`); folders are the key prefixes. Uploads above `KOZO_S3_PART_SIZE` go up as multipart uploads in constant memory; abandoned ones are aborted, but a lifecycle rule that aborts incomplete multipart uploads after a day is still a good idea. The IAM policy needs `s3:ListBucket`, `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject` and `s3:AbortMultipartUpload` on the bucket.

Any number of `kozo serve` replicas may share one storage. `kozo smoke` checks the executable on this machine (crypto, SSH/SFTP, TLS, S3 SigV4, documents); `kozo version` prints its version. SIGTERM stops it with status 0.

| Variable | Default | |
|---|---|---|
| `KOZO_STORAGE` | `local://$HOME/.kozo` | `local:///path`, `ssh://user@host[:port]/path` or `s3://bucket[/prefix]` |
| `KOZO_BIND` / `KOZO_PORT` | `127.0.0.1` / `8080` | where it listens (put TLS in front: a reverse proxy) |
| `KOZO_PUBLIC_URL` | `http://<bind>:<port>` | the URL browsers use; OAuth callbacks and share links are built from it |
| `KOZO_PASSWORD` | — | the instance password, used as it is; without it, password sign-in is on only when no other provider is configured, with `.kozo/password` of the storage |
| `KOZO_GITHUB_CLIENT_ID` / `KOZO_GITHUB_CLIENT_SECRET` | — | GitHub sign-in; off without them |
| `KOZO_SSH_KEY_FILE` or `KOZO_SSH_KEY` | — | the operator's key for `ssh://` (file, or the key text) |
| `KOZO_SSH_HOST_KEY_FP` | — | required for `ssh://`: the server's `SHA256:` fingerprint |
| `KOZO_S3_ACCESS_KEY_ID` / `KOZO_S3_SECRET_ACCESS_KEY` | `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | required for `s3://` |
| `KOZO_S3_SESSION_TOKEN` | `AWS_SESSION_TOKEN` | temporary (STS) credentials: sent as `x-amz-security-token` |
| `KOZO_S3_ENDPOINT` | `AWS_ENDPOINT_URL_S3`, `AWS_ENDPOINT_URL`, else `https://s3.<region>.amazonaws.com` | `http(s)://host[:port]` of R2, MinIO or another S3-compatible API |
| `KOZO_S3_REGION` | `AWS_REGION`, `AWS_DEFAULT_REGION`, else `auto` with an endpoint, `us-east-1` without | the SigV4 signing region |
| `KOZO_S3_PATH_STYLE` | `true` with an endpoint or a bucket with a `.`, else `false` | `https://endpoint/bucket/key` instead of `https://bucket.endpoint/key` |
| `KOZO_S3_PART_SIZE` | `8388608` (8 MiB) | uploads up to this size are one `PUT`, larger ones multipart in parts of this size (at least 5 MiB) |

**GitHub sign-in**: create an OAuth app (GitHub → Settings → Developer settings → OAuth Apps) with *Homepage URL* = `KOZO_PUBLIC_URL` and *Authorization callback URL* = `KOZO_PUBLIC_URL/auth/github/callback`, then set its client id and secret. The first sign-in of an account creates its user and a personal workspace.

**Agents (MCP)**: create a personal access token in the web app (or `POST /api/v1/tokens` with `{"name": "agent", "scopes": ["read", "write"]}` from a signed-in session) and point an MCP client at the Streamable HTTP endpoint:

```json
{ "mcpServers": { "kozo": { "type": "http", "url": "https://kozo.example.com/mcp",
  "headers": { "Authorization": "Bearer kozo_pat_..." } } } }
```

Every operation is an MCP tool (`doc_list`, `doc_get`, `doc_write`, `doc_edit`, `share_create`, …) and the same REST call under `/api/v1` (`GET /api/v1/openapi.json`).

## Android

`kozo-android.apk` (Android 8.0+, arm64 phones and x86_64 emulators) is on the same [releases](https://github.com/AFK-surf/Kozo/releases) page, in `SHA256SUMS.txt` too. It is the web app's program drawn natively (Invar's GLES3 host, no web view) and connects to any Kozo server:

1. Install it: open the downloaded file on the phone (allow installing from your browser or file manager), or `adb install kozo-android.apk`.
2. Type your server's address (`kozo.example.com`, `https://kozo.example.com`, or `http://192.168.1.20:8080` on your network), or paste an invite link to it: the invite is accepted once you are signed in.
3. Sign in with the server's ways: its password, GitHub (in a sign-in screen whose session the app keeps), or **Sign in with an API token** — a `kozo_pat_…` token made under *Tokens* in the web app works with any server, nothing to configure there.

The session and the token are kept encrypted with a key of the device's Keystore; *Change server* under the sign-in buttons switches servers (and forgets the previous one's session). Invite links open the app as `kozo://invite?server=<origin>&invite=<secret>`, or share a server's `https://…/?invite=…` link to Kozo.

Releases are signed with the project's key when the repository has its secrets (`KOZO_ANDROID_KEYSTORE_BASE64`, `KOZO_ANDROID_KEYSTORE_PASSWORD`, `KOZO_ANDROID_KEY_ALIAS`, `KOZO_ANDROID_KEY_PASSWORD`); otherwise, and for your own builds, with `android/kozo-selfhosted.jks`, a key that is public on purpose (password `kozo-selfhosted`): such builds install over one another, and none claims to be anyone's.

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
android/bridge-test.sh                           # the Android bridge's pure-Java tests (JDK 17+)
scripts/build-android-apk.sh dist/kozo-android.apk  # the APK (Android SDK + NDK r27, JDK 17+)
bash scripts/ci-lanes.sh                         # everything CI runs
```
