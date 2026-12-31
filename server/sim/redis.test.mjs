import assert from 'node:assert/strict';
import { test } from 'node:test';
import { Network } from './sim_net.mjs';
import { Redis } from './redis.mjs';

const wireString = (value) => Buffer.from(value, 'utf8').toString('latin1');

test('a derived index update holds the current lease and preserves UTF-8 paths', () => {
  const world = { network: new Network({ seed: 1 }), problems: [] };
  const redis = new Redis(world), doc = '纸与墨.md';
  const commands = wireString(JSON.stringify([
    ['HSET', doc, 'path', doc],
    ['ZADD', 'documents', '0', doc],
    ['SET', 'cursor', '{"seq":2}'],
    ['DEL', 'lock'],
  ]));
  const apply = (token) => redis.script('-- kozo:sync-index v1', ['lock'], [token, '300', commands]);
  redis.run(['SET', 'lock', 'previous', 'EX', '300']);
  redis.run(['SET', 'lock', 'current', 'EX', '300']);
  assert.equal(apply('previous'), 0);
  assert.equal(redis.get('cursor'), undefined);
  assert.equal(redis.run(['ZCARD', 'documents']), 0);
  assert.equal(apply('current'), 1);
  assert.equal(redis.get('cursor'), '{"seq":2}');
  assert.equal(redis.get('lock'), undefined);
  assert.equal(redis.get(wireString(doc)).get('path'), wireString(doc));
  assert.equal(redis.run(['ZCARD', 'documents']), 1);
  assert.deepEqual([...redis.get('documents')], [wireString(doc)]);
  assert.deepEqual(world.problems, []);
});
