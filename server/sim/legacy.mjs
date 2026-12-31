// A bucket that an earlier Kozo left: accounts, tokens and workspaces of ordinary files. The server converts such a
// workspace when a member opens it. `Legacy` writes the bucket before the run and knows what must come out of it.
import { EPOCH, sha } from './world.mjs';

const ROOT = 'kozo/';
const CROCKFORD = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const LEVELS = { files: 0, migrating_v1: 1, verified_v1: 2, sync_v1: 3 };
const FIRST_LINE = 1_000_000;

export const png = (size, fill) => {
  const body = Buffer.alloc(size, String(fill));
  Buffer.from('89504e470d0a1a0a0000000d49484452000000100000001008060000001ff3ff61', 'hex').copy(body);
  return body;
};
const same = (a, b) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());
const parents = (path) => path.split('/').slice(0, -1).map((_, i, all) => all.slice(0, i + 1).join('/'));

export class Legacy {
  /** `world.store` gets the bucket. `big` gives the shared workspace hundreds of documents. */
  constructor(world, { accounts, big, disturbed }) {
    Object.assign(this, { world, disturbed, next: 0, order: 0, users: [], workspaces: new Map() });
    this.enveloped = this.below(2) === 0;
    for (let id = 0; id < accounts; ++id) this.user(id);
    for (const user of this.users) this.workspace({ name: `User ${user.id}`, owner: user, members: [], docs: 1 + this.below(3), personal: true });
    const owner = this.pick(this.users), others = this.users.filter((user) => user !== owner);
    // The last of the others has an invite instead.
    this.shared = this.workspace({ name: 'Before', owner, members: others.slice(0, -1), docs: big ? 150 + this.below(150) : 3 + this.below(20), invite: others.length > 0 });
    this.shared.invited = others.at(-1);
    for (const user of this.users) this.control(`users/${user.userId}`, user.record);
    world.truth.legacy = this;
  }

  below(n) { return this.world.network.below(n); }
  pick(list) { return list[this.below(list.length)]; }
  hex(kind) { return sha(`${kind} ${this.world.network.random()} ${this.next++}`); }
  ulid(kind) { return [...Buffer.from(this.hex(kind), 'hex')].slice(0, 26).map((byte) => CROCKFORD[byte % 32]).join(''); }
  /** The bucket is older than the run. */
  past() { return EPOCH - 86_400_000 + 1000 * this.below(80_000); }

  put(key, body, at = this.past()) {
    this.world.store.objects.set(ROOT + key, { body, etag: `"${sha(body).slice(0, 32)}"`, at });
    return at;
  }

  /** Kozo's records of its accounts. A later release put them in an envelope. */
  control(path, entity) {
    this.put(`.kozo/${path}.json`, Buffer.from(JSON.stringify(this.enveloped ? { v: 1, _kozo_revision: `rev_${this.ulid('rev')}`, entity } : entity)));
  }

  user(id) {
    const userId = `usr_${this.ulid('user')}`, at = this.past();
    const [provider, subject, name, email] = id ? ['github', String(id), `User ${id}`, `user${id}@example.com`] : ['password', 'owner', 'Owner', ''];
    const secret = `kozo_pat_${this.hex('token')}`, hash = sha(secret), token = `tok_${hash.slice(0, 16)}`;
    this.control(`identities/${provider}/${sha(subject)}`, { v: 1, user_id: userId, provider, subject });
    this.control(`tokens/${hash}`, { v: 1, id: token, hash, prefix: secret.slice(0, 13), user_id: userId, name: 'old', scopes: ['read', 'write', 'share', 'admin'], created_at: at, expires_at: 0, revoked: false });
    this.users.push({ id, userId, secret, token, record: { v: 1, id: userId, name, email, avatar_url: '', created_at: at,
      identities: [{ provider, subject, display: name, email, linked_at: at }], workspace_ids: [], token_hashes: [hash] } });
  }

  workspace({ name, owner, members, docs, personal = false, invite = false }) {
    const id = `ws_${this.ulid('ws')}`, at = this.past(), files = `workspaces/${id}/`;
    const ws = { id, name, owner, members, personal, level: 0, docs: new Map(), folders: new Set(), trash: [], assets: new Map(), shares: new Map(), issues: [], replaced: 0 };
    this.workspaces.set(id, ws);
    for (const user of [owner, ...members]) user.record.workspace_ids.push(id);
    const line = () => `line ${FIRST_LINE + this.next++}`;

    const pictures = Array.from({ length: personal ? 0 : 1 + this.below(3) }, () => {
      const body = png(2000 + this.below(80_000), this.next++), hash = sha(body), path = `assets/${hash.slice(0, 2)}/${hash}.png`;
      ws.assets.set(hash, body);
      this.put(files + path, body);
      return path;
    });
    const dirs = ['', '', 'notes', 'notes/daily', 'plans', '纸与墨'];
    for (let n = 0; n < docs; ++n) {
      const dir = this.pick(dirs), path = `${dir && `${dir}/`}${this.pick(['old', 'Paper and ink', '日记'])}-${n}.md`;
      const eol = this.below(4) ? '\n' : '\r\n', front = this.below(5) ? '' : `---\ntitle: Old ${n}\ntags: [old]\n---\n`;
      // Kept in the index, in one chunk, or in several.
      const words = 'Paper and ink. '.repeat([0, 20, 600, 9000][Math.min(3, this.below(this.below(4) ? 2 : 4))]);
      const picture = pictures.length && this.below(4) === 0 ? `![](${this.pick(pictures)})${eol}` : '';
      const text = `${front}# Old ${n}${eol}${eol}${words}${eol}${picture}${line()}\nend\n`;
      ws.docs.set(path, [{ at: 0, text, mtime: this.put(files + path, Buffer.from(text)) }]);
    }
    if (!personal) this.oddities(ws, files, line);
    for (const path of ws.docs.keys()) for (const dir of parents(path)) ws.folders.add(dir);

    const record = { v: 1, id, name, created_by: owner.userId, created_at: at,
      members: [{ user_id: owner.userId, role: 'owner', joined_at: at }, ...members.map((user) => ({ user_id: user.userId, role: 'admin', joined_at: at }))], invites: [] };
    if (invite) {
      ws.invite = `kozo_inv.${id}.${this.hex('invite')}`;
      record.invites.push({ id: `inv_${this.ulid('invite')}`, hash: sha(ws.invite), role: 'admin', created_by: owner.userId, created_at: at, expires_at: EPOCH + 30 * 86_400_000 });
    }
    ws.record = record;
    this.control(`workspaces/${id}`, record);
    return ws;
  }

  /** What years of use leave in a folder, and what cannot be converted: that must be reported. */
  oddities(ws, files, line) {
    const paths = [...ws.docs.keys()], owner = ws.owner.userId;
    this.put(`${files}empty/.keep`, Buffer.alloc(0));
    this.put(`${files}attachments/list.txt`, Buffer.from('not a document'));
    ws.folders.add('empty').add('attachments');
    for (let n = this.below(4); n > 0; --n) {
      const name = `${1_700_000_000_000 + n}-old`, text = `# Deleted ${n}\n\n${line()}\nend\n`;
      const origin = this.below(3) ? `${this.pick(['', 'notes/', 'gone/'])}deleted-${n}.md` : null;
      const at = this.put(`${files}.trash/${name}.md`, Buffer.from(text));
      if (origin) this.put(`${files}.trash/${name}.path`, Buffer.from(origin));
      ws.trash.push({ text, origin, at });
    }
    if (this.below(2)) {
      this.put(`${files}plans/latin1.md`, Buffer.from('Caf\xe9\n', 'latin1'));
      ws.folders.add('plans');
      ws.issues.push(['plans/latin1.md', 'document_not_utf8']);
    }
    if (this.below(2)) {
      const hash = this.hex('missing'), path = `assets/${hash.slice(0, 2)}/${hash}.png`, text = `# Broken\n\n![](${path})\n${line()}\nend\n`;
      ws.docs.set('broken.md', [{ at: 0, text, mtime: this.put(`${files}broken.md`, Buffer.from(text)) }]);
      // The file is there, and is not what its name says.
      if (this.below(2)) {
        this.put(files + path, png(3000, 'x'));
        ws.issues.push([path, 'asset_invalid']);
      }
      ws.issues.push(['broken.md', `legacy_asset_missing: ${path}`]);
    }
    const index = [];
    for (let n = 1 + this.below(4); n > 0; --n) {
      const token = Buffer.from(this.hex('share'), 'hex').toString('base64url').slice(0, 32), kind = this.below(6);
      const path = kind === 0 ? `never-${n}.md` : this.pick(paths);
      const share = { v: 1, token, workspace_id: ws.id, path, created_by: owner, created_at: this.past() };
      index.push(share);
      // The locator keeps the path that the document had when it was shared.
      if (kind !== 1) this.control(`shares/${token}`, kind === 2 ? { ...share, path: 'before-it-moved.md' } : share);
      if (kind > 1) ws.shares.set(token, path);
      else ws.issues.push([path, kind ? 'share_locator_mismatch' : 'share_target_missing']);
    }
    this.control(`workspace_shares/${ws.id}`, { v: 1, shares: index });
  }

  /** A program that was not stopped before the upgrade changes or adds a file while the conversion runs. */
  disturb(ws) {
    const line = `line ${FIRST_LINE + this.next++}\nend\n`, fresh = this.below(4) === 0;
    if (fresh) ws.docs.set(`late-${this.next}.md`, [{ order: 0, text: null }]);
    const [path, versions] = fresh ? [...ws.docs].at(-1) : this.pick([...ws.docs]), text = fresh ? `# Late\n\n${line}` : versions.at(-1).text.replace(/end\n$/, line);
    const { now } = this.world.network;
    versions.push({ order: ++this.order, text, mtime: this.put(`workspaces/${ws.id}/${path}`, Buffer.from(text), Math.floor((EPOCH + now) / 1000) * 1000) });
    this.world.log(`${path} of ${ws.id} changes in its old place`);
  }

  /** `by` read an object. The last look at a document before a candidate is chosen decides which text it must have. */
  read(key, by) {
    const [, id, path] = /^kozo\/workspaces\/([^/]+)\/(.+)$/.exec(key) ?? [];
    const versions = this.workspaces.get(id)?.docs.get(path);
    if (versions) (versions.reads ??= new Map()).set(by, ++this.order);
  }

  /** `by` stored an object of a candidate. It looks at the old files again after the last of them, but for the report of what is wrong. */
  built(key, by) {
    const [, id, namespace, name] = /^kozo\/workspaces\/([^/]+)\/\.kozo\/sync\/([^/]+)\/(.+)$/.exec(key) ?? [];
    const ws = this.workspaces.get(id);
    // A request that was sent twice can arrive late: the first counts.
    if (!ws || name === 'migration/issues.json' || (ws.built ??= new Map()).has(key)) return;
    ws.built.set(key, 0).set(`${namespace} ${by}`, ++this.order);
  }

  /** `by` stored an object: a registration only goes forward, and the old files stay as they are. */
  stored(key, by) {
    const ws = this.workspaces.get(/^kozo\/(?:\.kozo\/)?workspaces\/([^/]+?)(?:\.json)?(?:\/|$)/.exec(key)?.[1]);
    if (!ws) return;
    if (key.startsWith(`${ROOT}workspaces/`)) {
      if (!key.startsWith(`${ROOT}workspaces/${ws.id}/.kozo/`)) throw Error(`${by} changed the old file ${key}`);
      this.built(key, by);
      return;
    }
    const raw = JSON.parse(this.world.store.objects.get(key)?.body ?? '{}'), record = raw.entity ?? raw;
    const kind = record.registration ?? 'files', level = LEVELS[kind];
    if (level === undefined || level < ws.level || level > ws.level + 1) throw Error(`the registration went from ${Object.keys(LEVELS)[ws.level]} to ${kind}`);
    if (level === ws.level && level !== LEVELS.migrating_v1) throw Error(`the registration was written again as ${kind}`);
    if (level === LEVELS.migrating_v1) {
      if (level === ws.level) ws.replaced++;
      else if (!ws.personal && this.disturbed) this.world.network.after(this.below(this.below(2) ? 2000 : 30_000), () => { if (ws.level < LEVELS.sync_v1) this.disturb(ws); });
    }
    if (level === LEVELS.verified_v1) {
      ws.location = record.location;
      const { now } = this.world.network;
      // What this replica read since a change shows the change, and it must have looked at every file since it built the candidate.
      const built = ws.built?.get(`${record.location.namespace} ${by}`) ?? 0;
      ws.chosen = new Map([...ws.docs].map(([path, versions]) =>
        [path, versions.filter((version, i) => i === 0 || version.order < Math.max(built, versions.reads?.get(by) ?? 0)).at(-1)]));
      // What changes from here to the activation is not looked at again: the candidate has what was verified.
      if (!ws.personal && this.disturbed && this.below(2)) this.world.network.after(this.below(500), () => { if (ws.level === level) this.disturb(ws); });
      this.world.log(`${ws.id} is verified by ${by} at ${now}`);
    }
    ws.level = level;
    if (level === LEVELS.sync_v1) ws.activeAt = this.world.network.now;
  }

  /** What the first publication does not have as the old files had it. */
  check(id, location, { commit, items, files, folders, assets, shares, trash }) {
    const ws = this.workspaces.get(id);
    if (!ws) return [];
    const wrong = [], expect = (ok, what) => { if (!ok) wrong.push(what); };
    expect(['namespace', 'format', 'migration'].every((key) => location[key] === ws.location?.[key]), 'another candidate than the verified one');
    const { v, ...record } = ws.record;
    expect(JSON.stringify(Object.entries(record).sort()) === JSON.stringify(Object.entries(commit.workspace).filter(([key]) => key !== 'v').sort()), 'the name, members or invites');
    const live = [...files].filter(([path]) => !path.startsWith('.trash/'));
    const had = [...ws.chosen].filter(([, { text }]) => text !== null).map(([path]) => path);
    expect(same(live.map(([path]) => path), had), `the documents: ${live.length} of ${had.length}`);
    for (const [path, { id: object, text }] of live) {
      const chosen = ws.chosen.get(path);
      expect(chosen?.text === text, `the bytes of ${path}`);
      expect(chosen?.mtime === items.get(object).updated_at, `the time of ${path}`);
    }
    expect(same(folders, ws.folders), `the folders ${[...folders]}`);
    const fact = (origin, text, at) => JSON.stringify([origin, text, at]);
    expect(same([...trash].map(([object, { original_path }]) => fact(original_path, files.get(`.trash/${object}.md`).text, items.get(object).deleted_at)),
      ws.trash.map(({ origin, text, at }) => fact(origin, text, at))), 'the trash');
    expect(same(assets.keys(), ws.assets.keys()), 'the pictures');
    expect(same([...shares].map(([token, share]) => `${token} ${share.path}`), [...ws.shares].map((share) => share.join(' '))), 'the shares');
    return wrong.slice(0, 5).map((what) => `the conversion of ${id} changed ${what}`);
  }
}
