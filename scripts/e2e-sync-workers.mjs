// Real workerd and its R2 binding via the existing local test environment.
// The coordinator owns Wrangler's lifetime. The test entry can select and
// restart two Durable Objects. Browser traffic uses the normal routing.
import { spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { Client } from "../workers/test/harness.mjs";
import { verifyUpgrade } from "../workers/test/upgrade.mjs";

const password = "isolated r2 sync";
const upgrading = process.argv[2] === "--upgrade";
const baseURL = upgrading ? null : new URL(process.argv[2]);
if (baseURL && (baseURL.protocol !== "http:" || baseURL.hostname !== "127.0.0.1" || !baseURL.port)) {
  throw new Error("pass the loopback URL for the running Kozo Workers test environment");
}
const client = baseURL ? new Client(baseURL.origin) : null;
const route = (object, bearer) => ({ headers: { "x-kozo-test-continent": object }, bearer });

function insist(condition, message) {
  if (!condition) throw new Error(message);
}

async function mcp(object, name, args, bearer) {
  const envelope = await client.json("POST", "/mcp", {
    jsonrpc: "2.0", id: name, method: "tools/call", params: { name, arguments: args },
  }, 200, route(object, bearer));
  insist(envelope.result && !envelope.result.isError, `${name} failed: ${JSON.stringify(envelope)}`);
  return envelope.result.structuredContent;
}

async function verify() {
  await client.json("POST", "/auth/password", { password }, 200, route("NA"));
  const { secret } = await client.json("POST", "/api/v1/sync/tokens", {
    operation_id: randomUUID(), name: "sync-release-r2", scopes: ["read", "write"],
  }, 200, route("NA"));
  const create = { name: "R2 durable commits", creation_id: randomUUID() };
  const { workspace } = await client.json("POST", "/api/v1/sync/workspaces", create, 200, route("NA", secret));
  const replayCreate = await client.json("POST", "/api/v1/sync/workspaces", create, 200, route("EU", secret));
  insist(workspace.sync_mode === "sync_v1" && workspace.id === replayCreate.workspace.id, "R2 workspace retry diverged");
  const base = `/api/v1/workspaces/${workspace.id}`;
  const snapshot = (object) => client.json("POST", `${base}/sync/snapshot`, {}, 200, route(object, secret));
  const empty = await snapshot("NA");

  async function add(object, name) {
    await mcp(object, "doc_write", {
      workspace_id: workspace.id, path: `${name}.md`, content: `${name}.\r\n`,
      sync: { idempotency_key: randomUUID(), object_id: randomUUID(), parent_id: null,
        members_rev: empty.members_rev, cursor: empty.snapshot },
    }, secret);
  }

  await Promise.all([add("NA", "paper"), add("EU", "ink")]);
  const view = await snapshot("EU");
  const target = view.entries.find((entry) => entry.path === "paper.md");
  insist(view.snapshot.seq === empty.snapshot.seq + 2 && view.entries.length === 2 && target,
    "real R2 lost a concurrent publication or skipped a sequence");
  const body = '周六 "纸"。\n';
  const operations = [["r2-replay", [], ["doc.write", [target.object_id, target.generation],
    target.content_rev, ["inline", body], [view.members_rev, target.share_rev]]]];
  const query = { replica_id: randomUUID(), batch_id: 1, cursor: view.snapshot,
    digest: createHash("sha256").update(JSON.stringify(operations), "utf8").digest("hex") };
  const request = { ...query, consumed: 0, operations };
  const sent = await client.json("POST", `${base}/sync/push`, request, 200, route("NA", secret));
  insist(sent.status === "committed", `R2 sync.push did not commit: ${JSON.stringify(sent)}`);

  for (const object of ["NA", "EU"]) {
    const reply = await client.request("POST", "/__test/reset", route(object));
    await reply.arrayBuffer(); // abort() deliberately discards the test-object response
  }
  const recovered = await client.json("POST", `${base}/sync/status`, query, 200, route("EU", secret));
  const replay = await client.json("POST", `${base}/sync/push`, request, 200, route("EU", secret));
  const originalReceipt = JSON.stringify(sent.receipt);
  insist(recovered.status === "committed" && JSON.stringify(recovered.receipt) === originalReceipt
    && JSON.stringify(replay.receipt) === originalReceipt, "R2 lost the original outcome or replayed it as a new commit");

  const fresh = await snapshot("NA");
  const written = fresh.entries.find((entry) => entry.object_id === target.object_id);
  const response = await client.request("GET", written.body.url, route("NA", secret));
  insist(response.status === 200 && Buffer.from(await response.arrayBuffer()).equals(Buffer.from(body))
    && fresh.snapshot.seq === view.snapshot.seq + 1, "restarted R2 view did not contain exactly one new write and its original bytes");
  console.log("PASS real R2 binding: two objects, concurrent create, object restarts, original receipt and UTF-8 bytes");
}

async function withBrowser(profile, run) {
  const driver = fileURLToPath(new URL("./e2e-sync-browser.mjs", import.meta.url));
  const child = spawn(process.execPath, [driver, profile], {
    stdio: ["pipe", "pipe", "inherit"],
  });
  const closed = new Promise((resolve) => child.once("close", resolve));
  const replies = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const call = async (action, args = {}) => {
    await new Promise((resolve, reject) => {
      child.stdin.write(JSON.stringify({ action, args }) + "\n", (error) =>
        error ? reject(error) : resolve());
    });
    const { value, done } = await replies.next();
    insist(!done, `browser exited during ${action}`);
    const reply = JSON.parse(value);
    insist(reply.ok, `browser ${action}: ${JSON.stringify(reply)}`);
    return reply;
  };
  try {
    await run(call);
  } finally {
    // EOF uses the driver's normal browser-context cleanup.
    child.stdin.end();
    await closed;
  }
}

async function verifyBrowser(profile) {
  const { object: browserObject } = await client.json("GET", "/__test/memory");
  const readerObject = browserObject === "NA" ? "EU" : "NA";
  const reader = route(readerObject);
  const readerIdentity = await client.json("GET", "/__test/memory", undefined, 200, reader);
  insist(browserObject && readerIdentity.object === readerObject && browserObject !== readerObject,
    "the browser and verifier must reach distinct Durable Objects");

  await client.json("POST", "/auth/password", { password }, 200, route(browserObject));
  const { secret } = await client.json("POST", "/api/v1/sync/tokens", {
    operation_id: randomUUID(), name: "r2-browser-fixture", scopes: ["read", "write"],
  }, 200, route(browserObject));
  const name = "Local R2 offline";
  const { workspace } = await client.json("POST", "/api/v1/sync/workspaces", {
    name, creation_id: randomUUID(),
  }, 200, route(browserObject, secret));
  const base = `/api/v1/workspaces/${workspace.id}`;
  const snapshot = (object) => client.json("POST", `${base}/sync/snapshot`, {}, 200, route(object, secret));
  const empty = await snapshot(browserObject);
  const path = "offline-r2.md";
  const oldText = "Friday departure.";
  const newText = '周六从 "R2" 出发。';
  const untouched = "\n\n<!-- original Markdown remains verbatim -->\n";
  const original = oldText + untouched;
  const expected = Buffer.from(newText + untouched);
  const objectId = randomUUID();
  await mcp(browserObject, "doc_write", {
    workspace_id: workspace.id, path, content: original,
    sync: { idempotency_key: randomUUID(), object_id: objectId, parent_id: null,
      members_rev: empty.members_rev, cursor: empty.snapshot },
  }, secret);

  const before = await snapshot(readerObject);
  async function body(view) {
    const item = view.entries.find((entry) => entry.object_id === objectId);
    insist(item?.path === path, "the published document changed identity or path");
    const reply = await client.request("GET", item.body.url, route(readerObject, secret));
    insist(reply.status === 200, `the other Durable Object returned HTTP ${reply.status} for the body`);
    const bytes = Buffer.from(await reply.arrayBuffer());
    insist(bytes.length === item.body.size && createHash("sha256").update(bytes).digest("hex") === item.body.sha256,
      "the other Durable Object returned bytes that differ from its snapshot");
    return bytes;
  }
  insist((await body(before)).equals(Buffer.from(original)), "the seeded Markdown did not round trip");

  const docUrl = `${baseURL.origin}/w/${workspace.id}/${path}`;
  await withBrowser(profile, async (phone) => {
    await phone("launch", { origin: baseURL.origin });
    await phone("signIn", { password });
    await phone("open", { url: docUrl });
    await phone("waitLine", { text: oldText });
    await phone("waitWorkspaceReady", { name });
    console.log("PASS Pion reported Ready offline before closing Chromium");
    await phone("close");
    await phone("launch", { origin: docUrl });
    await phone("waitAuthenticated");
    await phone("waitLine", { text: oldText });
    await phone("offline", { enabled: true });
    await phone("replaceLine", { oldText, newText });
    await phone("waitText", { text: "Offline · Saved locally" });
    await phone("waitLine", { text: newText });
    const during = await snapshot(readerObject);
    insist(during.snapshot.commit_id === before.snapshot.commit_id && (await body(during)).equals(Buffer.from(original)),
      "the offline edit reached the other Durable Object before reconnection");
    console.log("PASS browser saved locally offline; original remote bytes stayed published");
    await phone("close");
    await phone("launch", { origin: docUrl, offline: true });
    await phone("waitLine", { text: newText });
    console.log("PASS offline Chromium cold-start rendered the deep link and retained the unsent edit");
    await phone("offline", { enabled: false });
    await phone("waitText", { text: "Synced" });
    const after = await snapshot(readerObject);
    const bytes = await body(after);
    insist(after.snapshot.seq === before.snapshot.seq + 1 && bytes.equals(expected),
      "the other Durable Object did not read exactly one edit with the original Markdown bytes");
    console.log(`PASS local Workerd Pion offline → reconnect: ${browserObject} wrote; ${readerObject} read ${bytes.length} exact bytes, SHA-256 ${createHash("sha256").update(bytes).digest("hex")}`);
  });
}

const [mode, profile] = process.argv.slice(3);
if (upgrading && mode && !profile) await verifyUpgrade(mode);
else if (!upgrading && mode === "--browser" && profile) await verifyBrowser(profile);
else if (!upgrading && mode === undefined) await verify();
else throw new Error("pass <loopback URL> [--browser <profile>] or --upgrade <old workers directory>");
