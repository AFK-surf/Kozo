<img src="docs/logo.svg" width="64" height="64" alt="Kozo">

# Kozo

*A quiet sheet of paper, shared with your agents.*

[Releases](https://github.com/AFK-surf/Kozo/releases) · [License: MIT](LICENSE) · [Architecture](DESIGN.md)

![Kozo: a Chinese and English document on Light paper in the Serif preset, with only two small glass capsules of chrome](docs/screenshots/hero.png)

Kozo (楮, the mulberry fibre of Japanese paper) is a self-hosted, multi-tenant writing app. Documents keep their original Markdown bytes in a storage you choose; people write in a calm editor on the web, Android, iPhone or iPad, and agents read and write the same documents through MCP or REST. The server is one executable with no database.

## Why Kozo

- **Quiet paper, vanishing glass.** The page is solid paper (Light, Sepia, Dark) set in self-hosted Sans, Serif or Mono with careful Chinese/English mixed typesetting. The only chrome is a few Liquid Glass capsules that step back while you type and return when the pointer reaches the top edge.
- **Files you own.** Workspaces keep untouched Markdown byte for byte, use stable document IDs, and support Markdown and ZIP import and export for use with an external editor or Git.
- **Work offline.** A prepared workspace brings your documents, search, media and trash to your device. Edit and organize there while disconnected. The editor shows when a change is saved on the device or has reached the server. Conflicts that need a decision preserve the original in private recovery.
- **Agents are first-class.** Every server operation is declared once in [`server/src/kozo/ops.gleam`](server/src/kozo/ops.gleam) and projected to REST (`/api/v1`), OpenAPI 3.1 and MCP tools. Agents use scoped tokens, and CI fails if a route bypasses the registry.
- **One file, no database.** `kozo` is a single native executable (Gleam on BEAM, compiled by [`beamc`](https://github.com/AFK-surf/beamc)) with OTP, OpenSSL, the web app and its fonts inside. The process itself is stateless — all documents and control-plane state live in a single storage backend (a local directory or an S3/R2 bucket). Multiple instances can serve synchronized workspaces from the same verified storage.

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

`./kozo version` prints the version and `./kozo smoke` checks the executable's OTP subsystems on this machine (crypto, TLS, zlib). SIGTERM stops it with status 0. Put TLS in front with any reverse proxy and set `KOZO_PUBLIC_URL` to the address browsers use.

**On Cloudflare Workers.** The same server also runs on your Cloudflare account, its storage an R2 bucket (`KOZO_STORAGE=r2://`) and one instance per continent in a Durable Object; it needs only Node.js and `npm`, no Gleam, OTP or beamc. Download `kozo-workers.tar.gz` from the same Releases page and follow its `README.md` (in the repository: `workers/release/README.md`; the full guide is `docs/workers-deploy.md`).

## Storage backends

Choose the storage for the deployment with `KOZO_STORAGE`. An unsupported scheme fails startup. The `.kozo/` control plane and `workspaces/<id>/` live in that storage. Workspaces publish immutable records, raw Markdown and original media. Each workspace retains its publication format when reopened.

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

## Workspaces and upgrades

Every workspace follows one published history. A shared URL follows the original document when it moves, even when another document takes its former path. Use import and export to exchange Markdown and media with external tools.

Create a workspace with `POST /api/v1/sync/workspaces` or MCP `workspace_create` and reuse the same `creation_id` when retrying. The returned `sync_v1` value identifies the workspace protocol. Document and workspace mutations require current versions and stable targets where applicable. A request missing the required synchronization preconditions returns HTTP 428.

**Upgrading an existing server.** Before bringing up the new version on the same storage, drain in-flight requests and stop **all** old Kozo instances and external writers to the old workspace directories. Upgrade the native apps and reload the web app served by the new version. Old clients are unsupported.

Kozo upgrades each old workspace automatically on the first authorized access, including through an existing valid public URL. During conversion the server can return HTTP 503 `workspace_upgrading` with `Retry-After`; the app retries automatically. Already published workspaces open directly. A successful upgrade keeps the workspace ID, members, valid invitations, document and trash bytes, original media and valid share URLs.

Oversized or non-UTF-8 Markdown files and damaged media stay at their original paths for recovery and are excluded from the published workspace. If an attachment is missing or damaged, Kozo keeps the document's original Markdown and leaves the reference broken. Old public links whose targets cannot be verified stay unavailable. Only the signed-in workspace owner can see each issue's path and reason in **Members → Workspace upgrade** while online. The report omits share tokens and document contents.

Kozo retains the original Markdown, `assets/` and `.trash/` under `workspaces/<id>/`, where they still take up space alongside the published data. Do not delete any original directory until you have verified the migration and a separate backup of the originals. Keep originals that still need recovery, along with all published data and control records. Use explicit import for external changes after upgrade.

**Offline access.** Selecting a workspace starts its download automatically, including original media. In **Offline availability** you can check progress, pause or resume. **Ready offline** means this device has verified the workspace's documents and original attachments. **Saved locally** means the device has durably stored the change. Sharing changes, permissions and credentials need server confirmation. When you upgrade a device, Kozo automatically makes unsent drafts and drafts with an uncertain result available as private, editable local recovery. It preserves their original text and attachments already present on the device.

Choose **Export offline backup** in **Offline availability** to save a device ZIP. To recover one, select **Restore offline backup…** in the workspace switcher and choose the ZIP. Kozo restores it into a separate workspace on this device. Before clearing a browser's site data, export changes awaiting sync and any private recovery drafts you need to keep.

## Back up a running local instance

Run `kozo sync snapshot` on the host that can read the instance's `local://` storage. Kozo pins one complete commit per synchronized workspace while the server continues accepting writes. Workspaces can reflect different times. The command copies frozen originals for legacy workspaces and reports them as legacy. If a workspace is migrating, retry after it finishes.

Use a new destination for each run under an existing private directory outside the live storage and the restic repository. The snapshot can share immutable file inodes with the source. Treat it as read-only. Never change file permissions or ownership within it. Keep external writers away from the live storage. The snapshot contains credentials and private workspace data. Protect both the directory and its independent backup. Configure restic to use your independent repository before running the example.

```bash
mkdir -m 700 /srv/kozo-snapshots
archive=/srv/kozo-snapshots/run-001  # Choose a new path each run.
KOZO_STORAGE=local:///srv/kozo ./kozo sync snapshot "$archive" &&
  restic backup "$archive" --tag kozo
```

Record the exact restic snapshot ID only when `restic backup` exits with status 0. Keep the last successful independent copy if either command fails. A failed restic run can leave an incomplete snapshot. Once restic succeeds, you can remove the local snapshot, including any hard links, by deleting its directory entries.

To recover, set `SNAPSHOT_ID` to a recorded successful restic ID and use a private recovery directory and a separate, empty Kozo destination.

```bash
mkdir -m 700 /srv/kozo-recovery
restic restore "$SNAPSHOT_ID" --target /srv/kozo-recovery &&
  ./kozo sync verify-backup /srv/kozo-recovery/srv/kozo-snapshots/run-001 &&
  ./kozo sync restore /srv/kozo-recovery/srv/kozo-snapshots/run-001 /srv/kozo-restored --offline
```

Before serving the restored instance, review access changes made after the backup, including member removals, token revocations and closed shares. Keep environment settings such as `KOZO_PASSWORD` and OAuth credentials separately. Restore into a directory that no server is using.

For a full offline copy or an S3 source, stop all writers and run `./kozo sync backup <archive> --offline`. This uses the same `verify-backup` and `restore` commands.

## Search, the Redis index and live events between instances (optional)

The published workspace is authoritative. The optional Redis index derives full-text search from published commits. Set `KOZO_REDIS_URL` to enable it. The index builds on first use and reconciles with storage on the configured interval (on native deployments). An unavailable or slow Redis leaves writes unaffected. The same Redis relays live notifications between instances. Clients catch up from published commits after reconnecting or returning to the foreground.

Directory pages, including recursive listings, come from the published index on every deployment. With Redis off, server-side `doc.search` returns `503 search_unavailable`. A prepared client searches its local workspace while disconnected. Search is word-based in any script: CJK text is indexed by pairs of characters (no dictionary), other scripts by words, in any case. `POST /api/v1/workspaces/{id}/index/rebuild` (MCP `index_rebuild`, admin role) reconciles a workspace now.

## Authentication and workspaces

- **Password.** With no other sign-in provider configured, Kozo signs in with one instance password (`KOZO_PASSWORD`, else the generated `.kozo/password`). It signs in a single account, the instance owner. Setting `KOZO_PASSWORD` keeps password sign-in on beside other providers.
- **GitHub.** Create an OAuth app (GitHub → Settings → Developer settings → OAuth Apps) with *Homepage URL* `KOZO_PUBLIC_URL` and *Authorization callback URL* `KOZO_PUBLIC_URL/auth/github/callback`, then set `KOZO_GITHUB_CLIENT_ID` and `KOZO_GITHUB_CLIENT_SECRET`. Optionally restrict which GitHub accounts can sign in with `KOZO_GITHUB_ALLOWED_USERS` (comma-separated GitHub usernames or `id:<numeric_id>`; prefer `id:<numeric_id>` in production so a renamed username cannot be reclaimed by someone else; removing an account only blocks future GitHub OAuth sign-ins while existing refresh sessions and PATs follow their normal lifetime or manual revocation). The first sign-in of an account creates its user and a personal workspace. Each way to sign in is one `AuthProvider` ([`server/src/kozo/auth/provider.gleam`](server/src/kozo/auth/provider.gleam)); nothing else in the server knows which providers exist.
- **Workspaces.** A user can own or join any number of workspaces, each with members in the roles `owner`, `admin` and `member`. Owners and admins invite people with single-use links that expire; the link works for anyone who signs in to the server, on the web or in the Android and iOS apps.
- **Sessions and tokens.** The web app uses a 15-minute signed access token and a rotating 30-day refresh token (reusing a rotated one revokes its whole family). Agents use personal access tokens (`kozo_pat_…`) with the scopes `read`, `write`, `share` and `admin`; only their SHA-256 is stored.
- **Sharing.** A single document can be published at `/s/<token>` as a static page (or raw Markdown) and revoked at any time.

## Agents: MCP and REST

Create a token in the app (*API tokens* in the drawer; the sheet shows the configuration below, ready to copy) or issue it with `POST /api/v1/sync/tokens` (MCP `token_create`) with `name`, `scopes` and a stable `operation_id`. The caller needs a web session or an admin token and can grant only scopes it holds. The secret is returned once. If the response is lost, check `GET /api/v1/tokens/status?operation_id=<id>` under the same principal. The list endpoint is `GET /api/v1/tokens`. Configure the MCP client to use Streamable HTTP.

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

Use `workspace_list`, `doc_list` and `doc_get` to read. For small changes use `doc_edit` (unique text matches) or `doc_update` (metadata).

### Upload a file from an agent

1. Call `sync_snapshot` for the workspace. In `sync`, copy its `snapshot` to `cursor`, copy `members_rev` and choose a fresh `idempotency_key` for this write.
2. Call one tool below with `workspace_id`, `sync` and the indicated metadata. Keep the file on disk. The tool returns an absolute `url`, `method` (`PUT`) and `expires_at_ms` (Unix milliseconds).
3. PUT the raw file once. That request commits the write. It needs no cookies, token or follow-up call.

```sh
curl --fail-with-body -sS --upload-file "$file" "$url"
```

| Tool | File and metadata |
| --- | --- |
| `asset_upload` | Original image or video. Paste the returned `markdown` into the document. The reply also includes `path`, `hash` and the new `cursor`. |
| `doc_create_upload` | UTF-8 Markdown with a `title` and optional `font` and `tags`. An empty file uses the title as a heading. |
| `import_markdown_upload` | UTF-8 Markdown with the original file `name`. |
| `doc_write_upload` | UTF-8 Markdown with the destination `path`. Supports creation and overwrite. |

For a new document add a fresh `object_id` and the destination folder's `parent_id` (`null` at the root) to `sync`. For an overwrite copy the existing entry's `object_id`, `generation`, `content_rev` and `share_rev` from the snapshot. Include `location_rev` for `auto_rename`.

Keep the URL private and omit query strings from access logs. Set `KOZO_PUBLIC_URL` to the externally reachable origin. The URL lasts up to five minutes. On transient errors or a lost reply, repeat the same PUT. If it expired, request another URL using the same metadata and key for that file. On HTTP 409, review the latest snapshot and issue a new write with fresh preconditions and a new key.

For replica batches, `sync_push_upload` takes `workspace_id`, `replica_id`, `batch_id`, `cursor`, `consumed` and `digest`. PUT the frozen JSON operations array matching that digest. Use `sync_cancel` with the same metadata to cancel. MCP rejects inline `content`, `operations` and `cancel` on these upload tools.

REST uses the same scopes and workspace roles. Existing REST document and device sync writes still accept JSON in one request. `POST /api/v1/workspaces/{workspace_id}/assets` issues a media upload URL. See `GET /api/v1/openapi.json` for the REST contract.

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
| `KOZO_STORAGE` | `local://$HOME/.kozo` | `local:///path` or `s3://bucket[/prefix]`. On Workers, `r2://[prefix]` |
| `KOZO_BIND` | `127.0.0.1` | address to listen on |
| `KOZO_PORT` | `8080` | port to listen on |
| `KOZO_PUBLIC_URL` | `http://<bind>:<port>` | the URL browsers use; OAuth callbacks and share links are built from it |
| `KOZO_PASSWORD` | — | the instance password, used as it is; without it, password sign-in is on only when no other provider is configured, with `.kozo/password` of the storage |
| `KOZO_GITHUB_CLIENT_ID` / `KOZO_GITHUB_CLIENT_SECRET` | — | GitHub sign-in; off without them |
| `KOZO_GITHUB_ALLOWED_USERS` | — | optional comma-separated allowlist of GitHub usernames (case-insensitive, optional `@`) or `id:<numeric_id>` (recommended in production against username renames); unset/empty allows any GitHub account, any non-empty value with no valid entry fails closed; only blocks future GitHub OAuth sign-ins (existing sessions/PATs stay valid until expiry or revocation) |
| `KOZO_GITHUB_AUTHORIZE_URL` / `KOZO_GITHUB_TOKEN_URL` / `KOZO_GITHUB_API_URL` | GitHub's | only to point GitHub sign-in at a mock (tests, offline) |
| `KOZO_S3_ACCESS_KEY_ID` / `KOZO_S3_SECRET_ACCESS_KEY` | `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | required for `s3://` |
| `KOZO_S3_SESSION_TOKEN` | `AWS_SESSION_TOKEN` | temporary (STS) credentials, sent as `x-amz-security-token` |
| `KOZO_S3_ENDPOINT` | `AWS_ENDPOINT_URL_S3`, `AWS_ENDPOINT_URL`, else `https://s3.<region>.amazonaws.com` | `http(s)://host[:port]` of R2, MinIO or another S3-compatible API |
| `KOZO_S3_REGION` | `AWS_REGION`, `AWS_DEFAULT_REGION`, else `auto` with an endpoint, `us-east-1` without | the SigV4 signing region |
| `KOZO_S3_PATH_STYLE` | `true` with an endpoint or a bucket name with a `.`, else `false` | `https://endpoint/bucket/key` instead of `https://bucket.endpoint/key` |
| `KOZO_S3_PUBLICATION` | `head` | set `head` or `append` for conditional publication on an S3-compatible endpoint. Kozo verifies the required operations before accepting writes. Existing workspaces keep their stored format |
| `KOZO_S3_PART_SIZE` | `8388608` (8 MiB) | uploads up to this size are one `PUT`; larger ones are multipart in parts of this size (at least 5 MiB) |
| `KOZO_REDIS_URL` | — | the optional index and relay of live events between instances: `redis://[user:password@]host[:port][/db]`, or `rediss://` for TLS (Upstash: `rediss://default:<password>@<name>.upstash.io:6379`); without it server-side full-text search answers 503 |
| `KOZO_REDIS_RECONCILE_SECONDS` | `3600` | how often every indexed workspace is reconciled with the storage; `0` only builds on first use and on `index.rebuild` |

There are no signing-key or encryption-key variables: the instance signing key is created in `.kozo/signing_key.json` of the storage on first start.

## Architecture and development

| Part | Built with |
|---|---|
| Server | Gleam on OTP 29 (mist, wisp), compiled to one native executable by `beamc`; local filesystem and S3 over OTP `httpc` |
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
