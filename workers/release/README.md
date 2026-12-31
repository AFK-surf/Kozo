# Kozo on Cloudflare Workers

This directory deploys Kozo to your Cloudflare account as it is: no Gleam, OTP or beamc
needed, only Node.js 22+ and `npm`. The full guide is `docs/workers-deploy.md` in the Kozo
repository.

- `build/kozo.wasm`: the Kozo server (one beamc reactor), one VM per continent in a Durable Object
- `build/web/`: the web app, served by Workers Static Assets
- `host/`: the Worker, the Durable Object and the R2 driver (TypeScript, bundled by wrangler)
- `build/beamc-wasm/`: `@beamc/wasm`, the host library of the beamc release the reactor was built with

## Deploy

```sh
npm ci
npx wrangler login
npx wrangler r2 bucket create kozo
# Required: what a failed upload leaves under .kozo/.uploads/ is cleaned up after a day.
npx wrangler r2 bucket lifecycle add kozo kozo-uploads .kozo/.uploads/ \
  --abort-multipart-days 1 --expire-days 1 --force
npx wrangler secret put KOZO_PASSWORD                  # or sign in with GitHub:
# npx wrangler secret put KOZO_GITHUB_CLIENT_ID; npx wrangler secret put KOZO_GITHUB_CLIENT_SECRET
# Optional, search and live events across continents: npx wrangler secret put KOZO_REDIS_URL
npx wrangler deploy --var KOZO_PUBLIC_URL:https://kozo.example.com
```

`KOZO_PUBLIC_URL` is where browsers reach the Worker (the GitHub callback is derived from
it); set it, and `KOZO_GITHUB_ALLOWED_USERS` if you sign in with GitHub, under `[vars]` in
`wrangler.toml` to keep them across deploys. `KOZO_STORAGE` is `r2://` or `r2://<key prefix>`.

## Upgrade a deployment

Keep the existing R2 bucket and prefix. Drain the previous Kozo version across all
continents and stop writes from external tools to the old workspace prefixes before
routing traffic to this release. The first authorized access upgrades each workspace
automatically. Existing workspace IDs and valid public links are preserved. Progress
survives restarts, and the original source files remain in R2.

## Limits

Every request of an object shares one 96 MiB linear memory, so this form has lower limits
than the native `kozo`: operation bodies 8 MiB (ZIP imports included), documents 512 KiB,
media 100 MB (Cloudflare's request body limit on Free and Pro). At most `KOZO_MAX_IN_FLIGHT`
(128) requests run in an object at once: one more answers 503 `busy` (retry). A VM that runs
out of memory answers what was waiting on it 503 `restarted` (retry): the next request
starts a new one with the same data. A runtime defect (`beamc: internal:`) answers 500
`internal` instead, not to be retried: a retry would only repeat it. Without `KOZO_REDIS_URL` (`rediss://…`, e.g. Upstash) there is no
search, and a change reaches the event streams of the same continent's object only. With
Redis, search indexes the published workspace history. Workers do not run periodic index
reconciliation.
