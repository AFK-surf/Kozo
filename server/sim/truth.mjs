// Observe committed S3 bytes independently of HTTP replies. Candidate objects
// become visible only through the head selected by the workspace registration.
import assert from 'node:assert/strict';
import { sha } from './world.mjs';

const ROOT = 'kozo/';
const REGISTRATION = /^kozo\/\.kozo\/workspaces\/([^/]+)\.json$/;
const HEAD = /^kozo\/workspaces\/([^/]+)\/\.kozo\/sync\/([^/]+)\/head$/;
export const linesOf = (text) => text.match(/^line \d+$/gm) ?? [];
export const sameCursor = (a, b) => a?.epoch === b?.epoch && a?.seq === b?.seq && a?.commit_id === b?.commit_id;

function need(objects, key) {
  const found = objects.get(key);
  assert(found, `missing published dependency ${key}`);
  return found.body;
}

function immutable(objects, prefix, domain, ref) {
  assert.match(ref, /^[0-9a-f]{64}$/);
  const body = need(objects, `${prefix}/${domain}/${ref.slice(0, 2)}/${ref}`);
  assert.equal(sha(body), ref, `invalid digest for ${domain}/${ref}`);
  return body;
}

function* rows(objects, prefix, root) {
  if (!root) return;
  const page = JSON.parse(immutable(objects, prefix, 'pages', root));
  if (page.leaf) yield* page.rows;
  else for (const [, child] of page.rows) yield* rows(objects, prefix, child);
}

function lookup(objects, prefix, root, key) {
  if (!root) return undefined;
  const page = JSON.parse(immutable(objects, prefix, 'pages', root));
  if (page.leaf) return page.rows.find(([k]) => k === key)?.[1];
  const child = page.rows.find(([end]) => end >= key)?.[1];
  return lookup(objects, prefix, child, key);
}

function markdown(objects, prefix, records, doc) {
  const index = records.get(`body/${doc.body_hash}`);
  assert(index, `missing published body index for ${doc.id}`);
  const bytes = index.startsWith('inline:')
    ? Buffer.from(index.slice('inline:'.length), 'base64')
    : Buffer.concat([...rows(objects, prefix, index)].map(([, chunk]) => immutable(objects, prefix, 'body', chunk)));
  assert.equal(bytes.length, doc.size, `invalid published body size for ${doc.id}`);
  assert.equal(sha(bytes), doc.body_hash, `invalid published body digest for ${doc.id}`);
  return bytes.toString('utf8');
}

function livePath(objects, item) {
  const names = [item.name], seen = new Set([item.id]);
  for (let parent = item.parent; parent;) {
    assert(!seen.has(parent), `cyclic published parent of ${item.id}`);
    seen.add(parent);
    const folder = objects.get(parent);
    assert(folder?.kind === 'folder', `missing published parent of ${item.id}`);
    if (folder.deleted_at !== null) return null;
    names.push(folder.name);
    parent = folder.parent;
  }
  return names.reverse().join('/');
}

function valueAt(versions, from, to, missing = null) {
  const all = versions ?? [{ at: 0, value: missing }];
  return all.filter((v, i) => v.at <= to && (all[i + 1]?.at ?? Infinity) >= from).map((v) => v.value);
}

function remember(history, key, value, at) {
  const versions = history.get(key) ?? [{ at: 0, value: null }];
  const last = versions.at(-1).value;
  if (last === value || (last && value && typeof value === 'object' && JSON.stringify(last) === JSON.stringify(value))) return;
  versions.push({ at, value });
  history.set(key, versions);
}

export class Truth {
  constructor(world) {
    Object.assign(this, { world, workspaces: new Map(), ever: new Map(), gone: new Set() });
    world.stored = (key, by) => this.stored(key, by);
  }

  of(id) {
    if (!this.workspaces.has(id)) this.workspaces.set(id, {
      id, current: new Map(), paths: new Map(), shares: new Map(), liveShares: new Map(), folders: new Set(),
      assets: new Map(), trash: new Map(), trashHistory: new Map(), folderHistory: new Map(), published: new Map(), receipts: new Map(), ops: [], places: new Set(),
    });
    return this.workspaces.get(id);
  }

  stored(key, by) {
    const registration = REGISTRATION.exec(key), head = HEAD.exec(key);
    if (!registration && !head) return;
    const id = (registration ?? head)[1], { objects } = this.world.store;
    const raw = objects.get(`${ROOT}.kozo/workspaces/${id}.json`)?.body;
    if (!raw) return;
    try {
      const stored = JSON.parse(raw);
      const location = Object.hasOwn(stored, '_kozo_revision') ? stored.entity : stored;
      if (location?.registration !== 'sync_v1') {
        if (this.of(id).ref && location?.registration !== 'retired') throw Error('active registration reverted');
        return;
      }
      if (head && head[2] !== location.namespace) return;
      this.publish(id, location, by);
    } catch (error) {
      this.world.problems.push(`${id} at ${this.world.network.now}: ${error.message}`);
    }
  }

  publish(id, location, by) {
    const ws = this.of(id), { store: { objects }, network: { now } } = this.world;
    assert.equal(location.format, 'head', 'simulated S3 uses conditional head writes');
    const base = `${ROOT}workspaces/${id}`;
    const publication = `${base}/.kozo/sync/${location.namespace}`;
    const pointer = JSON.parse(need(objects, `${publication}/head`));
    if (pointer.ref === ws.ref) return;
    const prefix = `${publication}/payload/${pointer.cursor.epoch}`;
    const commit = JSON.parse(immutable(objects, prefix, 'commits', pointer.ref));
    assert(sameCursor(pointer.cursor, commit.cursor), 'head cursor differs from commit');
    assert.equal(commit.workspace.id, id, 'head points to another workspace');
    assert.equal(commit.parent, pointer.parent, 'head parent differs from commit');
    if (ws.ref) {
      assert.equal(commit.parent_ref, ws.ref, 'new head does not extend the previous publication');
      assert.equal(commit.parent, ws.commit.cursor.commit_id, 'published parent identity changed');
      assert.equal(commit.cursor.epoch, ws.commit.cursor.epoch, 'published epoch changed');
      assert.equal(commit.cursor.seq, ws.commit.cursor.seq + 1, 'published sequence skipped or repeated');
    }

    const records = new Map(rows(objects, prefix, commit.records));
    const items = new Map(), assets = new Map(), tokens = [];
    for (const [key, value] of records) {
      if (key.startsWith('object/')) {
        const item = JSON.parse(value);
        items.set(item.id, item);
      } else if (key.startsWith('share/')) tokens.push(JSON.parse(value));
      else if (key.startsWith('asset/')) {
        const asset = JSON.parse(value);
        // Verify bytes once when the published reference changes.
        if (ws.assets.get(asset.sha256)?.payload_path !== asset.payload_path) {
          const payload = need(objects, `${base}/${asset.payload_path}`);
          assert.equal(payload.length, asset.size, `invalid asset size for ${asset.sha256}`);
          assert.equal(sha(payload), asset.sha256, `invalid asset digest for ${asset.sha256}`);
        }
        assets.set(asset.sha256, asset);
      }
    }
    const files = new Map(), docs = new Map(), folders = new Map(), places = new Set(), trash = new Map();
    for (const [key, id] of records) {
      if (!key.startsWith('trash/')) continue;
      const item = items.get(id);
      assert(item?.deleted_at != null, `trash references absent or live object ${id}`);
      const origin = records.get(`trash-origin/${key.slice('trash/'.length)}`);
      assert(origin, `missing original path of ${id}`);
      trash.set(id, { name: id, original_path: origin, size: item.size });
    }
    for (const item of items.values()) {
      const path = item.deleted_at === null ? livePath(items, item) : null;
      assert.equal(trash.has(item.id), item.deleted_at !== null, `inconsistent trash entry for ${item.id}`);
      if (item.kind === 'folder') {
        if (path !== null) folders.set(path, item.id);
        continue;
      }
      assert.equal(item.kind, 'doc', `unknown object kind for ${item.id}`);
      const at = path ?? `.trash/${item.id}.md`;
      const text = ws.docs?.get(item.id)?.hash === item.body_hash
        ? ws.docs.get(item.id).text
        : markdown(objects, prefix, records, item);
      assert(!files.has(at), `published duplicate path ${at}`);
      files.set(at, { id: item.id, text });
      docs.set(item.id, { path, text, hash: item.body_hash, generation: item.generation });
      for (const line of linesOf(text)) {
        places.add(line);
        if (!this.ever.has(line)) this.ever.set(line, { path: at, at: now });
      }
    }

    if (commit.receipt_link) {
      const ref = lookup(objects, prefix, commit.receipts, commit.receipt_link);
      const receipt = JSON.parse(immutable(objects, prefix, 'receipts', ref));
      assert(sameCursor(receipt.cursor, commit.cursor), 'published receipt points to a different commit');
      const actor = Buffer.from(commit.receipt_link.split('/')[1], 'hex').toString('utf8');
      const key = `${actor}:${receipt.key.key ?? `${receipt.key.replica_id}/${receipt.key.batch_id}`}`;
      assert(!ws.receipts.has(key), `receipt ${key} was published twice`);
      ws.receipts.set(key, receipt);
    }
    for (const id of new Set([...ws.trash.keys(), ...trash.keys()])) {
      remember(ws.trashHistory, id, trash.get(id) ?? null, now);
    }

    const active = ws.ops.filter((op) => op.from <= now && op.to >= now);
    for (const [path, old] of ws.current) {
      for (const line of linesOf(old.text)) {
        if (places.has(line) || this.gone.has(line)) continue;
        this.gone.add(line);
        if (path.startsWith('.trash/') && active.some((op) => op.ip === by && op.purge?.has(old.id))) continue;
        this.world.problems.push(`${path} of ${id} lost ${line} when commit ${commit.cursor.seq} published at ${now} by ${by}`);
      }
    }
    for (const path of new Set([...ws.current.keys(), ...files.keys()])) {
      remember(ws.paths, path, files.get(path)?.text ?? null, now);
    }
    const shares = new Map(tokens.map((share) => {
      const doc = docs.get(share.target.id);
      const live = doc && doc.path !== null && doc.generation === share.target.generation;
      return [share.token, { id: share.target.id, path: live ? doc.path : null, text: live ? doc.text : null }];
    }));
    for (const path of new Set([...ws.folders, ...folders.keys()])) {
      remember(ws.folderHistory, path, folders.get(path) ?? null, now);
    }
    for (const token of new Set([...ws.liveShares.keys(), ...shares.keys()])) {
      remember(ws.shares, token, shares.get(token) ?? null, now);
    }
    ws.published.set(commit.cursor.seq, { at: now, cursor: commit.cursor, parent: commit.parent });
    Object.assign(ws, { ref: pointer.ref, commit, current: files, docs, folders: new Set(folders.keys()), assets, trash, places, liveShares: shares });
  }

  versions(id, path, from, to) { return valueAt(this.of(id).paths.get(path), from, to); }
  /** The ids of the folders at a path. The root is always there and has none. */
  folders(id, path, from, to) { return path === '' ? [''] : valueAt(this.of(id).folderHistory.get(path), from, to); }
  /** What was at `path` then was in the folder with this id, or in the root without one, whatever the folder's name. */
  inFolder(id, path, folder, from, to) {
    return this.folders(id, path.slice(0, Math.max(0, path.lastIndexOf('/'))), from, to).includes(folder ?? '');
  }
  shared(id, token, from, to) { return valueAt(this.of(id).shares.get(token), from, to); }

  trashed(id, objectId, from, to) { return valueAt(this.of(id).trashHistory.get(objectId), from, to); }

  receipt(id, actor, key) { return this.of(id).receipts.get(`${actor}:${key}`); }

  files(id, trash = false) {
    return [...this.of(id).current.keys()].filter((path) => path.startsWith('.trash/') === trash).sort();
  }

  commits(id, from, to) { return [...this.of(id).published.values()].filter(({ at }) => at >= from && at <= to).length; }

  hasCursor(id, cursor, from = 0, to = Infinity) {
    const hit = this.of(id).published.get(cursor?.seq);
    return hit && sameCursor(hit.cursor, cursor) && hit.at >= from && hit.at <= to;
  }
}
