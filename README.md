# Kozo

Kozo（楮纸）是一款极简、沉浸式、Agent-First 的多租户写作应用：
- **前端**：Pion + Invar（Web `wasm32` + WebGL2，实色纸面 + 悬浮液态玻璃岛，中英文顶级排版）
- **后端**：Gleam + `beamc`（单原生可执行文件，零外部数据库/缓存/对象存储）
- **存储**：本地文件系统 & OTP 原生 `ssh_sftp`（兼容普通 Linux/macOS 与 `rsync.net`），开放 Markdown + 内容寻址媒体目录即真相源
- **认证与多租户**：GitHub OAuth + 多 Workspace（`owner` / `admin` / `member`）
- **Agent-First**：`ops.gleam` 单一操作注册表自动投影 REST / OpenAPI / MCP，人类与 Agent 100% 能力对等

详见 [`DESIGN.md`](DESIGN.md) 与 [`AGENTS.md`](AGENTS.md)。

## Development

Needs Gleam 1.19.2, Erlang/OTP 29.1.2, rebar3 and a C compiler on `PATH`. The scripts install the pinned `beamc`, `pionc` and `invar` under `~/.cache/kozo`.

```sh
cd server && gleam test                          # server tests
scripts/build-server-beamc.sh                    # native server -> server/build/native/kozo
scripts/smoke-beamc.sh                           # run and check it
scripts/fetch-pion.sh && source scripts/pion-env.sh
$PIONC test --only-pkg ui/packages/kozo_ui       # UI tests
KOZO_SHOTS_OUT=/tmp $PIONC run ui/packages/kozo_shots   # offscreen PNGs (needs the GTK4 development packages on Linux)
bash scripts/ci-lanes.sh                         # everything CI runs
```
