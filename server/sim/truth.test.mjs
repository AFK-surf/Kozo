import assert from 'node:assert/strict';
import { test } from 'node:test';
import { Truth } from './truth.mjs';
import { sha } from './world.mjs';

const id = 'ws_sample';
const namespace = 'candidate';
const location = `kozo/workspaces/${id}/.kozo/sync/${namespace}`;
const registration = `kozo/.kozo/workspaces/${id}.json`;
const payload = `${location}/payload/epoch_sample`;
const first = 'line 1\nend\n';

function fixture() {
  const objects = new Map(), world = { store: { objects }, network: { now: 0 }, problems: [] };
  const truth = new Truth(world);
  let previous = '', seq = 0;
  const put = (key, body) => {
    objects.set(key, { body });
    world.stored(key, '10.0.0.1');
  };
  const immutable = (domain, body) => {
    const ref = sha(body);
    put(`${payload}/${domain}/${ref.slice(0, 2)}/${ref}`, body);
    return ref;
  };
  const page = (rows) => immutable('pages', Buffer.from(JSON.stringify({ leaf: true, rows })));
  const activate = () => put(registration, Buffer.from(JSON.stringify({
    v: 1, _kozo_revision: 'rev_sample', entity: { v: 1, id, registration: 'sync_v1', namespace, format: 'head' },
  })));
  const commit = ({ path = 'draft.md', text = first, trash = false, share = false, chunked = false, omitBody = false, publish = true, actor, key = 'write', parent = '', folders = {} } = {}) => {
    const cursor = { epoch: 'epoch_sample', seq: ++seq, commit_id: `commit-${seq}` };
    const doc = { id: 'doc_1', kind: 'doc', name: path, parent, generation: 1, deleted_at: trash ? seq : null,
      body_hash: sha(text), size: Buffer.byteLength(text) };
    const body = chunked ? page([['chunk/000', immutable('body', Buffer.from(text))]]) : `inline:${Buffer.from(text).toString('base64')}`;
    const rows = [['object/646f635f31', JSON.stringify(doc)]];
    for (const [id, name] of Object.entries(folders)) {
      rows.push([`object/${Buffer.from(id).toString('hex')}`, JSON.stringify({ id, kind: 'folder', name, parent: '', generation: 1, deleted_at: null })]);
    }
    if (!omitBody) rows.push([`body/${doc.body_hash}`, body]);
    if (trash) rows.push(['trash/646f635f31', doc.id], ['trash-origin/646f635f31', path]);
    if (share) rows.push(['share/token', JSON.stringify({ token: 'token', target: { id: doc.id, generation: doc.generation } })]);
    const before = seq === 1 ? '' : `commit-${seq - 1}`;
    const record = { cursor, parent: before, parent_ref: previous, records: page(rows), workspace: { id, members: [] } };
    if (actor) {
      const receipt = immutable('receipts', Buffer.from(JSON.stringify({ cursor, key: { key }, decision: { status: 'committed' } })));
      const segment = (text) => Buffer.from(text).toString('hex');
      record.receipt_link = `independent/${segment(actor)}/${segment(key)}/receipt`;
      record.receipts = page([[record.receipt_link, receipt]]);
    }
    const ref = immutable('commits', Buffer.from(JSON.stringify(record)));
    const pointer = Buffer.from(JSON.stringify({ cursor, parent: before, ref }));
    previous = ref;
    if (publish) {
      world.network.now = seq * 10;
      put(`${location}/head`, pointer);
    }
    return cursor;
  };
  return { truth, world, put, activate, commit };
}

test('only an activated head exposes immutable Markdown and its share', () => {
  const { truth, world, activate, commit } = fixture();
  const firstCursor = commit({ share: true });
  assert.deepEqual(truth.files(id), []);
  assert.equal(truth.hasCursor(id, firstCursor), undefined);
  activate();
  assert.deepEqual(truth.versions(id, 'draft.md', 11, 12), [first]);
  assert.equal(truth.hasCursor(id, firstCursor), true);

  const text = `line 1\n${'中'.repeat(2000)}\nend\n`;
  commit({ path: 'new.md', share: true, text, chunked: true });
  assert.deepEqual(truth.files(id), ['new.md']);
  assert.deepEqual(truth.versions(id, 'draft.md', 21, 22), [null]);
  assert.deepEqual(truth.shared(id, 'token', 21, 22), [{ id: 'doc_1', path: 'new.md', text }]);

  commit({ path: 'new.md', trash: true, text, chunked: true });
  assert.deepEqual(truth.trashed(id, 'doc_1', 31, 32), [{ name: 'doc_1', original_path: 'new.md', size: Buffer.byteLength(text) }]);
  assert.deepEqual(truth.shared(id, 'token', 31, 32), [null]);
  assert.deepEqual([...truth.gone], []);

  commit({ path: 'unpublished.md', publish: false });
  assert.deepEqual(truth.files(id, true), ['.trash/doc_1.md']);
  assert.deepEqual(world.problems, []);
});

test('publishing without its body dependency fails even before an HTTP read', () => {
  const { truth, world, activate, commit } = fixture();
  commit();
  activate();
  commit({ text: 'line 2\nend\n', omitBody: true });
  assert.match(world.problems[0], /missing published body index/);
  assert.deepEqual(truth.versions(id, 'draft.md', 21, 21), [first]);
});

test('one operation identity may be used independently by each actor', () => {
  const { truth, world, activate, commit } = fixture();
  commit();
  activate();
  const first = commit({ actor: 'alice' });
  const second = commit({ actor: 'bob' });
  assert.deepEqual(truth.receipt(id, 'alice', 'write').cursor, first);
  assert.deepEqual(truth.receipt(id, 'bob', 'write').cursor, second);
  assert.deepEqual(world.problems, []);
  commit({ actor: 'alice' });
  assert.match(world.problems[0], /receipt alice:write was published twice/);
});

test('the commits of a time are counted', () => {
  const { truth, activate, commit } = fixture();
  commit();
  activate();
  commit({ path: 'second.md' });
  commit({ path: 'third.md' });
  assert.deepEqual([truth.commits(id, 0, 99), truth.commits(id, 20, 29), truth.commits(id, 21, 29)], [3, 1, 0]);
});

test('the root is a folder that never moves', () => {
  const { truth, activate, commit } = fixture();
  commit();
  activate();
  assert.deepEqual(truth.folders(id, '', 0, 99), ['']);
  assert.deepEqual(truth.folders(id, 'plans', 0, 99), [null]);
});

test('a place is known by the id of its folder', () => {
  const { truth, activate, commit } = fixture();
  commit({ parent: 'asked', folders: { asked: 'plans' } });
  activate();
  commit({ parent: 'asked', folders: { asked: 'moved', other: 'plans' } });
  assert.deepEqual(truth.folders(id, 'plans', 0, 99), [null, 'asked', 'other']);
  const at = (path, folder, from, to = 99) => truth.inFolder(id, path, folder, from, to);
  assert(at('plans/draft.md', 'asked', 10, 15));
  assert(at('moved/draft.md', 'asked', 21), 'its folder was moved before the request');
  assert(!at('plans/draft.md', 'asked', 21), 'another folder has its old path');
  assert(!at('moved/draft.md', 'other', 0), 'the wrong folder');
  assert(!at('moved/draft.md', 'asked', 0, 15), 'only moved later');
  assert(!at('nowhere/draft.md', 'asked', 0), 'no folder');
  assert(at('draft.md', null, 0));
  assert(!at('draft.md', 'asked', 0) && !at('moved/draft.md', null, 0), 'the root is one place');
});
