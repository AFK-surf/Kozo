<img src="docs/logo.svg" width="64" height="64" alt="Kozo">

# Kozo

*A quiet sheet of paper, shared with your agents.*

[Releases](https://github.com/AFK-surf/Kozo/releases) · [License: MIT](LICENSE) · [Architecture](DESIGN.md)

![Kozo: a Chinese and English document on Light paper in the Serif preset, with only two small glass capsules of chrome](docs/screenshots/hero.png)

Kozo (楮, the mulberry fibre of Japanese paper) is a self-hosted, multi-tenant writing app. Documents keep their original Markdown bytes in a storage you choose; people write in a calm editor on the web, Android, iPhone or iPad, and agents read and write the same files through MCP or REST. The server is one executable with no database.

## Why Kozo

- **Quiet paper, vanishing glass.** The page is solid paper (Light, Sepia, Dark) set in self-hosted Sans, Serif or Mono with careful Chinese/English mixed typesetting. The only chrome is a few Liquid Glass capsules that step back while you type and return when the pointer reaches the top edge.
- **Files you own.** Ordinary-file workspaces let your editor or Git work directly with the Markdown and media directory. Synchronized workspaces use stable document IDs, keep untouched Markdown byte for byte, and offer explicit Markdown and ZIP import and export.
- **Work offline.** A prepared synchronized workspace brings your documents, search, media and trash to your device. Edit and organize there while disconnected. The editor shows when a change is saved on the device or has reached the server. Conflicts that need a decision preserve the original in private recovery.
- **Agents are first-class.** Every server operation is declared once in [`server/src/kozo/ops.gleam`](server/src/kozo/ops.gleam) and projected to REST (`/api/v1`), OpenAPI 3.1 and MCP tools. Agents use scoped tokens, and CI fails if a route bypasses the registry.
- **One file, no database.** `kozo` is a single native executable (Gleam on BEAM, compiled by [`beamc`](https://github.com/AFK-surf/beamc)) with OTP, OpenSSL, the web app and its fonts inside. The process itself is stateless — all documents and control-plane state live in a single storage backend (a local directory, SSH/SFTP, or S3/R2). Multiple instances can serve synchronized workspaces from the same verified storage.

## Screenshots

![Light, Sepia and Dark paper with the Serif, Sans and Mono presets](docs/screenshots/papers.png)

![The workspace drawer with its document tree, and the API token sheet with a ready-to-paste MCP configuration](docs/screenshots/overlays.png)

![Android: server and password sign-in, writing, and the API token sheet](docs/screenshots/mobile.png)

## Quick start

Download the file for your platform from [Releases](https://github.com/AFK-surf/Kozo/releases) — `kozo-linux-amd64`, `kozo-linux-arm64`, `kozo-macos-arm64`, `kozo-openbsd-amd64` or `kozo-openbsd-arm64` — together with `SHA256SUMS.txt`:

```sh
sha256sum -c SHA256SUMS.txt --ignore-missing
chmod +x kozo-linux-amd64 && mv kozo-linux-amd64 kozo
./kozo serve
```

Open <http://127.0.0.1:8080> and sign in with the password Kozo generated on its first start. It is stored in plain text in the storage, at `~/.kozo/.kozo/password` by default (the log on stderr says where); edit the file to change it, no restart needed. To choose the password yourself:

```sh
KOZO_PASSWORD='a long passphrase' ./kozo serve
```

`./kozo version` prints the version and `./kozo smoke` checks the executable's OTP subsystems on this machine (crypto, SSH/SFTP, TLS, zlib). SIGTERM stops it with status 0. Put TLS in front with any reverse proxy and set `KOZO_PUBLIC_URL` to the address browsers use.

**On Cloudflare Workers.** The same server also runs on your Cloudflare account, its storage an R2 bucket (`KOZO_STORAGE=r2://`) and one instance per continent in a Durable Object; it needs only Node.js and `npm`, no Gleam, OTP or beamc. Download `kozo-workers.tar.gz` from the same Releases page and follow its `README.md` (in the repository: `workers/release/README.md`; the full guide is `docs/workers-deploy.md`).

## Storage backends

The storage is chosen once per deployment by `KOZO_STORAGE`. The `.kozo/` control plane and `workspaces/<id>/` live in that storage. An ordinary-file workspace stores Markdown and media at their readable paths. A synchronized workspace publishes immutable records and raw Markdown and media within its workspace format.

**Local disk**

```sh
KOZO_STORAGE=local:///var/lib/kozo \
KOZO_PUBLIC_URL=https://kozo.example.com \
./kozo serve
```

**Cloudflare R2** (or MinIO, or any S3-compatible API: a custom endpoint implies region `auto` and path-style requests)

```sh
export KOZO_STORAGE=s3://kozo-data/prod                         # bucket, then an optional key prefix
export KOZO_S3_ENDPOINT=https://<account_id>.r2.cloudflarestorage.com
export KOZO_S3_ACCESS_KEY_ID=... KOZO_S3_SECRET_ACCESS_KEY=...  # the S3 credentials of an R2 API token
./kozo serve                                                    # a wrong key or bucket refuses to start
```

**AWS S3** (the standard `AWS_*` variables work too)

```sh
export KOZO_STORAGE=s3://kozo-data
export AWS_REGION=eu-west-1 AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...   # AWS_SESSION_TOKEN for STS
./kozo serve
```

Folders are key prefixes; there are no marker objects. Uploads larger than `KOZO_S3_PART_SIZE` stream as multipart uploads in constant memory, and abandoned ones are aborted (a lifecycle rule that aborts incomplete multipart uploads after a day is still a good idea). The IAM policy needs `s3:ListBucket`, `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject` and `s3:AbortMultipartUpload` on the bucket. SigV4 is implemented in Gleam on OTP `httpc`; there is no AWS SDK.

**SSH / SFTP** (any OpenSSH server, or [rsync.net](https://www.rsync.net): only SFTP is used, never a shell)

```sh
export KOZO_STORAGE=ssh://kozo@files.example.com/~/kozo   # /~/ is relative to the login directory
export KOZO_SSH_KEY_FILE=/etc/kozo/id_ed25519
./kozo ssh-fingerprint                                     # trust on first use: prints SHA256:...
export KOZO_SSH_HOST_KEY_FP=SHA256:...                     # pinned: a different host key refuses to start
./kozo serve
```

Writes are atomic on every backend (`posix-rename@openssh.com` over SFTP where the server offers it).

## Workspace modes

Existing workspaces and creation requests without a mode use **ordinary files**. They can coexist with explicitly created **synchronized workspaces** on a suitable backend. A synchronized workspace follows a single published history across devices. A shared link follows the original document when it moves, including when another document takes its old pathname. External changes enter a synchronized workspace through an explicit import.

The app and agents request synchronized creation through `POST /api/v1/sync/workspaces` (MCP `workspace_create_sync`) and reuse the same `creation_id` on retry. Use the returned `sync_v1` workspace after the creation succeeds.

Set up synchronized workspaces on a supported local volume, AWS S3 or R2. For a custom S3 endpoint, leave `KOZO_S3_PUBLICATION` unset for ordinary-file mode or explicitly declare `head` or `append`. AWS S3 defaults to `head`; native Workers R2 uses `append`. Enabling a synchronized workspace requires successful verification of exclusive creation, conditional mismatch and point-read consistency on isolated probe data. Each workspace's stored format determines how to reopen it. SSH/SFTP supports ordinary-file workspaces.

After migration, existing clients can read by path. Writes without synchronization preconditions receive HTTP 428. Keep older offline drafts until they can be associated with a verified document.

**Administrator migration and recovery.** Stop all Kozo instances and external writers using the source storage. Set `KOZO_STORAGE` and the workspace ID for your deployment, then back up the instance to a separate directory or S3 prefix and verify the archive.

```sh
export KOZO_STORAGE=local:///srv/kozo
archive=local:///mnt/backups/kozo-before-sync
workspace=ws_REPLACE_WITH_YOUR_WORKSPACE_ID
./kozo sync backup "$archive" --offline &&
./kozo sync verify-backup "$archive" &&
./kozo sync plan "$workspace" > kozo-sync-plan.json
```

Review the plan, including the document and attachment checks and the reported public links. After approving its `plan_digest`, run the migration and compare the result before restarting the writers.

```sh
plan_digest=$(jq -er '.plan_digest' kozo-sync-plan.json) &&
./kozo sync migrate "$workspace" "$plan_digest" --offline &&
./kozo sync compare "$workspace"
```

For instance recovery, use `./kozo sync restore "$archive" local:///srv/kozo-restored --offline` with an independent empty target. These administrator commands handle the instance data.

**Device offline access and backups.** In the workspace switcher, open **Offline availability** and choose **Download workspace** before going offline. **Ready offline** means this device has verified the workspace's documents and original attachments. **Saved locally** means the current change is stored on this device and may still be waiting to sync. Sharing changes, permissions and credentials need server confirmation.

Choose **Export offline backup** in **Offline availability** to save a device ZIP. To recover one, select **Restore offline backup…** in the workspace switcher and choose the ZIP. Kozo restores it into a separate workspace on this device. Before clearing a browser's site data, export changes awaiting sync and any private recovery drafts you need to keep.

## Search, the Redis index and live events between instances (optional)

The storage above is the only source of truth. Full-text search and listing a whole workspace come from an optional index in Redis, derived from the storage and never the other way round: set `KOZO_REDIS_URL` and Kozo keeps it up to date after every change (best effort: a Redis that is down, slow or failing never fails or delays a write), builds it from the storage on first use (and again after a `FLUSHDB` or lost updates), and reconciles it with the storage every `KOZO_REDIS_RECONCILE_SECONDS` (not on Workers, which has no periodic reconciliation), dropping what was deleted behind Kozo's back. The same Redis also relays live events between instances: with several replicas (or Workers objects on several continents) a change made on one reaches the editors and listings open on every other; without it each instance pushes only its own events, and the others see a change on their next reload. Neither the index nor the relay is a source of truth: an event is not replayed on another instance, where a reconnecting client resyncs.

```sh
# Upstash Redis (TLS; Redis Search with SEARCH.*)
export KOZO_REDIS_URL='rediss://default:<password>@<name>.upstash.io:6379'
# or Redis 8 / Redis Stack (RediSearch FT.*), Valkey or Dragonfly (listing only, without a search module)
export KOZO_REDIS_URL='redis://:<password>@127.0.0.1:6379/0'
```

With Redis off, server-side `doc.search` returns `503 search_unavailable`, as does recursive listing of ordinary files. Synchronized directory reads use the published index. A prepared client searches its local workspace even while disconnected. Search is word-based in any script: CJK text is indexed by pairs of characters (no dictionary), other scripts by words, in any case. `POST /api/v1/workspaces/{id}/index/rebuild` (MCP `index_rebuild`, admin role) reconciles a workspace now.

## Authentication and workspaces

- **Password.** With no other sign-in provider configured, Kozo signs in with one instance password (`KOZO_PASSWORD`, else the generated `.kozo/password`). It signs in a single account, the instance owner. Setting `KOZO_PASSWORD` keeps password sign-in on beside other providers.
- **GitHub.** Create an OAuth app (GitHub → Settings → Developer settings → OAuth Apps) with *Homepage URL* `KOZO_PUBLIC_URL` and *Authorization callback URL* `KOZO_PUBLIC_URL/auth/github/callback`, then set `KOZO_GITHUB_CLIENT_ID` and `KOZO_GITHUB_CLIENT_SECRET`. Optionally restrict which GitHub accounts can sign in with `KOZO_GITHUB_ALLOWED_USERS` (comma-separated GitHub usernames or `id:<numeric_id>`; prefer `id:<numeric_id>` in production so a renamed username cannot be reclaimed by someone else; removing an account only blocks future GitHub OAuth sign-ins while existing refresh sessions and PATs follow their normal lifetime or manual revocation). The first sign-in of an account creates its user and a personal workspace. Each way to sign in is one `AuthProvider` ([`server/src/kozo/auth/provider.gleam`](server/src/kozo/auth/provider.gleam)); nothing else in the server knows which providers exist.
- **Workspaces.** A user can own or join any number of workspaces, each with members in the roles `owner`, `admin` and `member`. Owners and admins invite people with single-use links that expire; the link works for anyone who signs in to the server, on the web or in the Android and iOS apps.
- **Sessions and tokens.** The web app uses a 15-minute signed access token and a rotating 30-day refresh token (reusing a rotated one revokes its whole family). Agents use personal access tokens (`kozo_pat_…`) with the scopes `read`, `write`, `share` and `admin`; only their SHA-256 is stored.
- **Sharing.** A single document can be published at `/s/<token>` as a static page (or raw Markdown) and revoked at any time.

## Agents: MCP and REST

Create a token in the app (*API tokens* in the drawer; the sheet shows the configuration below, ready to copy) or with `POST /api/v1/tokens` from a signed-in session. Then point any MCP client at the Streamable HTTP endpoint:

```json
{
  "mcpServers": {
    "kozo": {
      "type": "http",
      "url": "https://kozo.example.com/mcp",
      "headers": { "Authorization": "Bearer kozo_pat_..." }
    }
  }
}
```

Every operation is an MCP tool (`doc_list`, `doc_get`, `doc_create`, `doc_write`, `doc_edit`, `doc_search`, `doc_move`, `share_create`, `workspace_list`, …) and the same REST call under `/api/v1`, with the same scopes and workspace roles. The full contract is served at `GET /api/v1/openapi.json`:

```sh
curl -H "Authorization: Bearer kozo_pat_..." https://kozo.example.com/api/v1/workspaces
```

## Android

`kozo-android.apk` (Android 8.0+, arm64 phones and x86_64 emulators) is on the same [Releases](https://github.com/AFK-surf/Kozo/releases) page and in `SHA256SUMS.txt`. It is the web app's own program drawn natively with Pion + Invar on GLES3 — no web view — and connects to any Kozo server:

1. Install it: open the downloaded file on the phone, or `adb install kozo-android.apk`.
2. Type the server's address (`kozo.example.com`, `https://kozo.example.com`, or `http://192.168.1.20:8080` on your network), or open an invite link.
3. Sign in the ways the server offers — its password or GitHub — or with an API token (`kozo_pat_…`), which works with any server.
4. For an invitation, open **Needs attention** and choose **Confirm and send** after signing in. Reconnecting leaves the invitation pending until you confirm.

Sessions and tokens are encrypted with a key from the Android Keystore. *Change server* under the sign-in buttons switches servers. Invite links open the app as `kozo://invite?server=<origin>&invite=<secret>`, or share a server's `https://…/?invite=…` link to Kozo.

Releases are signed with the project's key. Your own builds are signed with `android/kozo-selfhosted.jks`, a key that is public on purpose (password `kozo-selfhosted`), so self-hosted builds can upgrade one another without impersonating an official release.

## iPhone and iPad

Kozo for iOS and iPadOS 17+ is the same program again, drawn natively with Pion + Invar on Metal (no web view), with a small Objective-C bridge for HTTP, the Keychain and the system's pickers. It ships through TestFlight (`.github/workflows/ios-testflight.yml`, run by hand). Sign in as on Android: a server's address or an invite link, then its password, GitHub or an API token. Sessions and tokens are kept in the Keychain on this device only. Photos and Files add images and videos; Files imports Markdown and ZIP; an export is saved to Files. Videos play in the system's player. Invite links open the app as `kozo://invite?server=<origin>&invite=<secret>`. iOS lets the app reach a server over `https://`, or over plain `http://` only on your local network (`http://192.168.1.20:8080`, `http://kozo.local`).

To build it yourself on a Mac with Xcode:

```sh
scripts/build-ios-app.sh                      # dist/ios-iphonesimulator/Kozo.app for the iOS Simulator
xcrun simctl install booted dist/ios-iphonesimulator/Kozo.app
scripts/build-ios-app.sh --sdk iphoneos       # the device app, unsigned: scripts/ios-testflight.sh signs and uploads it
```

## Configuration

All configuration is environment variables, read once at start.

| Variable | Default | Meaning |
|---|---|---|
| `KOZO_STORAGE` | `local://$HOME/.kozo` | `local:///path`, `ssh://user@host[:port]/path` or `s3://bucket[/prefix]` |
| `KOZO_BIND` | `127.0.0.1` | address to listen on |
| `KOZO_PORT` | `8080` | port to listen on |
| `KOZO_PUBLIC_URL` | `http://<bind>:<port>` | the URL browsers use; OAuth callbacks and share links are built from it |
| `KOZO_PASSWORD` | — | the instance password, used as it is; without it, password sign-in is on only when no other provider is configured, with `.kozo/password` of the storage |
| `KOZO_GITHUB_CLIENT_ID` / `KOZO_GITHUB_CLIENT_SECRET` | — | GitHub sign-in; off without them |
| `KOZO_GITHUB_ALLOWED_USERS` | — | optional comma-separated allowlist of GitHub usernames (case-insensitive, optional `@`) or `id:<numeric_id>` (recommended in production against username renames); unset/empty allows any GitHub account, any non-empty value with no valid entry fails closed; only blocks future GitHub OAuth sign-ins (existing sessions/PATs stay valid until expiry or revocation) |
| `KOZO_GITHUB_AUTHORIZE_URL` / `KOZO_GITHUB_TOKEN_URL` / `KOZO_GITHUB_API_URL` | GitHub's | only to point GitHub sign-in at a mock (tests, offline) |
| `KOZO_SSH_KEY_FILE` or `KOZO_SSH_KEY` | — | the operator's private key for `ssh://` (a file, or the key text) |
| `KOZO_SSH_HOST_KEY_FP` | — | required for `ssh://`: the server's `SHA256:` host key fingerprint |
| `KOZO_S3_ACCESS_KEY_ID` / `KOZO_S3_SECRET_ACCESS_KEY` | `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | required for `s3://` |
| `KOZO_S3_SESSION_TOKEN` | `AWS_SESSION_TOKEN` | temporary (STS) credentials, sent as `x-amz-security-token` |
| `KOZO_S3_ENDPOINT` | `AWS_ENDPOINT_URL_S3`, `AWS_ENDPOINT_URL`, else `https://s3.<region>.amazonaws.com` | `http(s)://host[:port]` of R2, MinIO or another S3-compatible API |
| `KOZO_S3_REGION` | `AWS_REGION`, `AWS_DEFAULT_REGION`, else `auto` with an endpoint, `us-east-1` without | the SigV4 signing region |
| `KOZO_S3_PATH_STYLE` | `true` with an endpoint or a bucket name with a `.`, else `false` | `https://endpoint/bucket/key` instead of `https://bucket.endpoint/key` |
| `KOZO_S3_PUBLICATION` | AWS S3: `head`; custom endpoints: unset | declare `head` or `append` for conditional publication on an S3-compatible endpoint; enabling sync additionally requires a storage probe |
| `KOZO_S3_PART_SIZE` | `8388608` (8 MiB) | uploads up to this size are one `PUT`; larger ones are multipart in parts of this size (at least 5 MiB) |
| `KOZO_REDIS_URL` | — | the optional index and relay of live events between instances: `redis://[user:password@]host[:port][/db]`, or `rediss://` for TLS (Upstash: `rediss://default:<password>@<name>.upstash.io:6379`); without it search and recursive listings answer 503 |
| `KOZO_REDIS_RECONCILE_SECONDS` | `3600` | how often every indexed workspace is reconciled with the storage; `0` only builds on first use and on `index.rebuild` |

There are no signing-key or encryption-key variables: the instance signing key is created in `.kozo/signing_key.json` of the storage on first start.

## Architecture and development

| Part | Built with |
|---|---|
| Server | Gleam on OTP 29 (mist, wisp), compiled to one native executable by `beamc`; storage over OTP `ssh_sftp` and `httpc` |
| Web app | [Pion](https://github.com/AFK-surf/pion) + [Invar](https://github.com/AFK-surf/invar) compiled to `wasm32`, drawn with WebGL2 |
| Android | the same Pion program on Invar's native GLES3 host, with a small Java bridge for HTTP and the Keystore |
| iOS / iPadOS | the same Pion program on Invar's native Metal host, with a small Objective-C bridge for HTTP and the Keychain |
| Markdown | one closed set of 11 block types, parsed identically in Gleam and Pion against the shared corpus in [`spec/markdown-golden/`](spec/markdown-golden) |

[`DESIGN.md`](DESIGN.md) describes the architecture and its decisions; [`AGENTS.md`](AGENTS.md) holds the rules every change follows.

Building needs Gleam 1.19.2, Erlang/OTP 29.1.2, rebar3, a C compiler and OpenSSL's static `libcrypto.a` (`libssl-dev`, or Homebrew `openssl@3`). The scripts install the pinned `beamc`, `pionc`, `invar` and OTP source under `~/.cache/kozo`.

```sh
cd server && gleam test                                  # server tests
scripts/build-server-beamc.sh                            # the single file -> server/build/native/kozo
scripts/smoke-beamc.sh                                   # run it alone in an empty directory: smoke + end-to-end walk
scripts/build-release.sh openbsd-x86_64 dist/kozo-openbsd-amd64   # a release binary (OpenBSD is cross-built)
scripts/fetch-pion.sh && source scripts/pion-env.sh
$PIONC test --only-pkg ui/packages/kozo_ui               # UI tests
KOZO_SHOTS_OUT=/tmp/shots $PIONC run ui/packages/kozo_shots   # offscreen PNGs (Metal on macOS, GLES3 on Linux)
python3 scripts/readme-screenshots.py /tmp/shots docs/screenshots   # the images in this README (Pillow)
android/bridge-test.sh                                   # the Android bridge's Java tests (JDK 17+)
scripts/build-android-apk.sh dist/kozo-android.apk       # the APK (Android SDK + NDK r27, JDK 17+)
ios/bridge-test.sh                                       # the iOS bridge's Objective-C tests (macOS, Xcode)
ios/testflight-script-test.sh                            # the TestFlight scripts, offline
scripts/build-ios-app.sh [--sdk iphonesimulator|iphoneos]  # Kozo.app (macOS, Xcode)
bash scripts/ci-lanes.sh                                 # everything CI runs
```

## License

Kozo is released under the [MIT License](LICENSE). The bundled fonts keep their own licenses (SIL Open Font License 1.1).
