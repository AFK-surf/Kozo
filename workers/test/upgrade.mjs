// The old Worker creates the fixture through its HTTP API in real workerd.
// The upgraded Worker reopens that same R2 directory after the old one stops.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { Client, createWorkspace, mp4, newDocument, sha256, snapshot, startWorker } from './harness.mjs';

const password = 'isolated r2 sync';
const vars = { KOZO_PASSWORD: password, KOZO_PUBLIC_URL: 'http://localhost' };
const route = object => ({ headers: { 'x-kozo-test-continent': object } });
const path = 'notes/atlas.md';
// Keep more documents than one migration batch (128 items).
const notes = 132;

export async function seedLegacy(dir, persistTo) {
  const worker = await startWorker({ dir: resolve(dir), persistTo, vars });
  try {
    const client = new Client(worker.base);
    await client.json('POST', '/auth/password', { password });
    const { workspaces } = await client.json('GET', '/api/v1/workspaces');
    assert.equal(workspaces.length, 1, 'old sign-in did not create one default workspace');
    const [original] = workspaces;
    assert.equal(original.sync_mode, 'files');
    const base = `/api/v1/workspaces/${original.id}`;
    const media = mp4(131_089, 42);
    const uploaded = await client.request('PUT', `${base}/assets`, {
      body: media, headers: { 'content-type': 'video/mp4' },
    });
    const asset = await uploaded.json();
    assert.equal(uploaded.status, 201, JSON.stringify(asset));
    assert.equal(asset.hash, await sha256(media));
    const body = `# Atlas\r\n\r\n纸与墨\r\n\r\n![Original](assets/${asset.hash.slice(0, 2)}/${asset.hash}.mp4)\r\n`;
    await client.json('PUT', `${base}/doc`, { path, content: body });
    const { share } = await client.json('POST', `${base}/shares`, { path });
    await client.json('PUT', `${base}/doc`, { path: 'in-trash.md', content: 'original trash bytes\r\n' });
    await client.json('DELETE', `${base}/doc?path=in-trash.md`);
    for (let n = 0; n < notes; n++) {
      await client.json('PUT', `${base}/doc`, { path: `notes/entry-${n}.md`, content: `# Entry ${n}\r\n` });
    }
    const bad = Buffer.alloc(600 * 1024, 97);
    const put = await client.request('PUT', `/__test/r2put?key=workspaces/${original.id}/oversized.md`, { body: bad });
    assert.equal(put.status, 204);
    const unreadable = await client.json('GET', `${base}/doc?path=oversized.md`, undefined, 422);
    assert.equal(unreadable.code, 'not_text');

    const published = await createWorkspace(client, 'Existing synchronized workspace');
    const empty = await snapshot(client, published);
    await client.json('PUT', `${published}/doc`, newDocument(empty, 'already.md', 'existing publication\r\n'));
    const existing = await snapshot(client, published);
    const publicBody = await new Client(worker.base).request('GET', `/s/${share.token}.md`);
    assert.equal(publicBody.status, 200);
    assert.deepEqual(Buffer.from(await publicBody.arrayBuffer()), Buffer.from(body));
    console.log(`PASS old Workers wrote ${notes + 1} documents, trash, ${media.length} original media bytes, a public URL and an existing synchronized root`);
    return { original, base, body, bad, asset, media, share, published, existing };
  } catch (error) {
    console.error(worker.lines.slice(-40).join('\n'));
    throw error;
  } finally {
    await worker.stop();
  }
}

/** Retry only the documented in-progress result returned by automatic upgrade. */
async function afterUpgrade(request, pending = expectPending) {
  const deadline = Date.now() + 90_000;
  for (;;) {
    const reply = await request();
    if (reply.status === 200) return reply;
    await pending(reply);
    assert.ok(Date.now() < deadline, 'workspace upgrade did not finish');
    await delay(1000);
  }
}

async function expectPending(reply) {
  const body = await reply.text();
  assert.equal(reply.status, 503, body);
  assert.equal(reply.headers.get('retry-after'), '1');
  assert.equal(JSON.parse(body).code, 'workspace_upgrading');
}

async function expectPublicPending(reply) {
  const body = await reply.text();
  assert.equal(reply.status, 503, body);
  assert.equal(reply.headers.get('retry-after'), '1');
  assert.match(body, /http-equiv=["']refresh["']/i);
}

async function seeCheckpoint(anon) {
  const deadline = Date.now() + 45_000;
  for (;;) {
    const state = await anon.json('GET', '/__test/upgrade', undefined, 200, route('NA'));
    if (state.durable && state.paused) return state.checkpoint;
    assert.ok(Date.now() < deadline, `first imported checkpoint did not reach R2: ${JSON.stringify(state)}`);
    await delay(100);
  }
}

export async function verifyUpgrade(dir) {
  const state = mkdtempSync(join(tmpdir(), 'kozo-r2-upgrade-'));
  try {
    const fixture = await seedLegacy(dir, state);
    const { original, base, body, bad, asset, media, share, published, existing } = fixture;
    const worker = await startWorker({ persistTo: state, vars });
    try {
      const client = new Client(worker.base);
      const anon = new Client(worker.base);
      await client.json('POST', '/auth/password', { password });
      const { workspaces } = await client.json('GET', '/api/v1/workspaces');
      assert.deepEqual(workspaces.map(ws => ws.id).sort(), [original.id, published.split('/').at(-1)].sort());
      assert.equal(workspaces.find(ws => ws.id === original.id).name, original.name);
      assert.deepEqual((await snapshot(client, published, route('EU'))).snapshot, existing.snapshot);
      const prefix = `workspaces/${original.id}/.kozo/sync/`;
      const registrationUrl = `/__test/r2get?key=.kozo/workspaces/${original.id}.json`;
      const beforeAccess = await anon.request('GET', registrationUrl, route('NA'));
      assert.equal(beforeAccess.status, 200);
      const oldRegistration = Buffer.from(await beforeAccess.arrayBuffer());
      const oldRecord = JSON.parse(oldRegistration).entity;
      assert.equal(oldRecord.id, original.id, 'login and listing should leave the old registration in place');
      assert.ok(Array.isArray(oldRecord.members), 'legacy ACL disappeared before an authorized workspace access');
      const barrier = await anon.request('POST', `/__test/upgrade?prefix=${encodeURIComponent(prefix)}`, route('NA'));
      assert.equal(barrier.status, 204);
      const denied = await anon.request('POST', `${base}/sync/snapshot`, { ...route('NA'), body: {} });
      assert.equal(denied.status, 401);
      await denied.arrayBuffer();
      const afterDenied = await anon.request('GET', registrationUrl, route('NA'));
      assert.equal(afterDenied.status, 200);
      assert.deepEqual(Buffer.from(await afterDenied.arrayBuffer()), oldRegistration);

      // The public URL alone can trigger the upgrade. A successful first-batch checkpoint
      // is readable directly from R2 while the same DO is blocked on the next slot.
      const oldSharePath = `/s/${share.token}`;
      const first = await anon.request('GET', oldSharePath, route('NA'));
      await expectPublicPending(first);
      const checkpoint = await seeCheckpoint(anon);
      assert.ok(checkpoint.startsWith(prefix) && checkpoint.endsWith('/migration/slots/2'), checkpoint);
      const reset = await anon.request('POST', '/__test/reset', route('NA'));
      assert.equal(reset.status, 503);
      await reset.arrayBuffer();

      const [publicPage, euReply] = await Promise.all([
        afterUpgrade(() => anon.request('GET', oldSharePath, route('NA')), expectPublicPending),
        afterUpgrade(() => client.request('POST', `${base}/sync/snapshot`, { ...route('EU'), body: {} })),
      ]);
      assert.match(await publicPage.text(), /纸与墨/);
      const eu = await euReply.json();
      const na = await snapshot(client, base, route('NA'));
      assert.deepEqual(na.snapshot, eu.snapshot);
      assert.equal(eu.snapshot.seq, 1, 'automatic conversion did not publish one genesis');
      const entries = [...eu.entries];
      let page = eu;
      while (page.next_page_token) {
        page = await client.json('POST', `${base}/sync/snapshot`, {
          snapshot: eu.snapshot, page_token: page.next_page_token,
        }, 200, route('EU'));
        entries.push(...page.entries);
      }
      const item = entries.find(entry => entry.path === path);
      assert.ok(item, 'migrated document missing from snapshot');
      assert.equal(entries.filter(entry => entry.kind === 'doc' && entry.path?.startsWith('notes/')).length, notes + 1);
      for (const object of ['NA', 'EU']) {
        const originalBody = await client.request('GET', item.body.url, route(object));
        assert.equal(originalBody.status, 200);
        assert.deepEqual(Buffer.from(await originalBody.arrayBuffer()), Buffer.from(body));
        const oldUrl = await anon.request('GET', `${oldSharePath}.md`, route(object));
        assert.equal(oldUrl.status, 200);
        assert.deepEqual(Buffer.from(await oldUrl.arrayBuffer()), Buffer.from(body));
        const publicAsset = await anon.request('GET', `${oldSharePath}/assets/${asset.hash}`, route(object));
        assert.equal(publicAsset.status, 200);
        assert.ok(Buffer.from(await publicAsset.arrayBuffer()).equals(media),
          `${object} returned different bytes from the old attachment`);
        const retained = await anon.request('GET', `/__test/r2get?key=workspaces/${original.id}/oversized.md`, route(object));
        assert.equal(retained.status, 200);
        assert.deepEqual(Buffer.from(await retained.arrayBuffer()), bad);
      }
      const nextSlot = checkpoint.replace(/\/2$/, '/3');
      const next = await anon.request('GET', `/__test/r2get?key=${encodeURIComponent(nextSlot)}`, route('EU'));
      assert.equal(next.status, 200, 'upgrade did not continue in the interrupted candidate');
      await next.arrayBuffer();
      const details = await client.json('GET', base, undefined, 200, route('EU'));
      assert.equal(details.workspace.id, original.id);
      assert.equal(details.workspace.sync_mode, 'sync_v1');
      assert.ok(details.upgrade_issues?.some(issue => issue.path === 'oversized.md' && issue.reason),
        JSON.stringify(details.upgrade_issues));
      const trash = await client.json('GET', `${base}/trash`, undefined, 200, route('EU'));
      assert.ok(trash.trash.some(item => item.path === 'in-trash.md' || item.original_path === 'in-trash.md'), JSON.stringify(trash));
      console.log(`PASS automatic R2 upgrade: NA interrupted after ${checkpoint}; NA/EU resumed the same candidate, read root ${eu.snapshot.commit_id}, ${Buffer.byteLength(body)} Markdown bytes and ${media.length} original media bytes, retained ${bad.length} oversized source bytes and trash`);
    } catch (error) {
      console.error(worker.lines.slice(-80).join('\n'));
      throw error;
    } finally {
      await worker.stop();
    }
  } finally {
    rmSync(state, { recursive: true, force: true });
  }
}
