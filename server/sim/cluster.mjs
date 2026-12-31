// node cluster.mjs FILE.wasm SEED [COUNT]: replicas of Kozo, each in an instance of its own, on one model of S3, one of
// Redis and one of GitHub, with users that change the same documents at the same time, while the seed picks faults. The
// run knows what the store held at each moment and what the users were told, and checks one against the other.
import { readFileSync } from 'node:fs';
import { Redis } from './redis.mjs';
import { Network } from './sim_net.mjs';
import { Truth } from './truth.mjs';
import { Client, PASSWORD, gitHub, machine, objectStore, replica, sha } from './world.mjs';

const FAULTS = (process.env.FAULTS ?? 'crash,cut,hub,lag,outage,redis,skew,store').split(',').filter(Boolean);
const ACTIVE_MS = Number(process.env.ACTIVE ?? 300) * 1000;
const START_MS = 15_000;
// The users go on for so long after the last fault, so that what does not recover while it is used is seen.
const QUIET_MS = Math.min(90_000, ACTIVE_MS / 2);
const TITLES = ['Paper and ink', 'Daily', 'Plan', 'Read me', '纸与墨'];
const FOLDERS = ['', '', 'notes', 'notes/daily', 'plans', 'archive'];
const SCOPES = ['read', 'write', 'share', 'admin'];
const q = encodeURIComponent;

class Users {
  constructor(world) {
    Object.assign(this, { world, truth: world.truth, client: new Client(world, '10.0.3.1'), next: 1, accounts: [], workspaces: [], shares: new Map(), added: [], refused: [], turn: Promise.resolve() });
  }

  get now() { return this.world.network.now; }
  below(n) { return this.world.network.below(n); }
  pick(list) { return list.length ? list[this.below(list.length)] : undefined; }
  sleep(ms) { return new Promise((done) => this.world.network.after(ms, done)); }
  problem(text) { this.world.problems.push(text); }
  problemIf(wrong, text) { if (wrong) this.problem(text); }

  /**
   * One request to any replica, as `account`. `outcome`: true, false, or undefined when it may or may not have happened.
   * With `expect`, any other status is a problem.
   */
  async call(account, method, path, body, options = {}) {
    const { world } = this;
    const from = this.now, ip = options.ip ?? this.pick(world.replicas).ip;
    const { ws } = options, member = ws && account && ws.members.get(account), changes = ws?.changes;
    const token = options.token ?? (options.raw ? undefined : account?.token);
    const r = await this.client.fetch(ip, method, options.raw ? path : `/api/v1${path}`, { body, timeout: 300_000, ...options, token });
    Object.assign(r, { from, ip, to: this.now, outcome: r.status === undefined || r.status >= 500 ? undefined : r.status < 400 });
    world.count[r.status ?? 'none'] = (world.count[r.status ?? 'none'] ?? 0) + 1;
    const said = `${method} ${path} from ${from} at ${ip}: ${r.status ?? r.error}${r.status >= 400 ? ` ${r.body.toString().slice(0, 200)}` : ''}`;
    world.log(`${said}${body && !Buffer.isBuffer(body) ? ` to ${JSON.stringify(body).slice(0, 300)}` : ''}`);
    const calm = from > world.calmAt();
    if (r.status === 500 || (calm && !(r.status < 500))) this.problem(`${said}${calm ? ' though nothing was broken' : ''}`);
    if (r.status === 401 && token && token === account?.token) this.problem(`${said} to a valid token`);
    else if (options.expect && r.status < 500 && !options.expect.includes(r.status)) this.problem(said);
    if (r.status === 404 && member && ws.changes === changes && r.json?.message === 'no such workspace') this.problem(`${said} to a member`);
    return r;
  }

  /** Until it is known: for what is safe to repeat. */
  async sure(...args) {
    for (;;) {
      const r = await this.call(...args);
      if (r.outcome !== undefined) return r;
      await this.sleep(500 + this.below(4000));
    }
  }

  /** Changes to accounts and workspaces: in turn, unless all of them go to one replica, which has locks for them. */
  async control(work) {
    if (this.world.sticky) return work({ ip: this.world.replicas[0].ip });
    const before = this.turn;
    let done;
    this.turn = new Promise((f) => { done = f; });
    await before;
    try { return await work({}); } finally { done(); }
  }

  // ---- accounts

  /** A new session: the instance password for the first account, GitHub for the others. */
  async signIn(account, at = {}) {
    const cookies = (r) => Object.fromEntries((r.headers?.['set-cookie'] ?? '').split('\n').map((c) => /^(\w+)=([^;]*)/.exec(c)?.slice(1)).filter(Boolean));
    if (!account.id) {
      const r = await this.call(undefined, 'POST', '/auth/password', { password: PASSWORD }, { raw: true, expect: [200], ...at });
      return r.outcome ? cookies(r) : undefined;
    }
    const start = await this.call(undefined, 'GET', '/auth/github', undefined, { raw: true, expect: [303], ...at });
    if (!start.outcome) return undefined;
    const state = new URL(start.headers.location).searchParams.get('state');
    const r = await this.call(undefined, 'GET', `/auth/github/callback?code=${account.id}-${this.next++}&state=${q(state)}`, undefined, { raw: true, headers: { Cookie: `kozo_oauth=${cookies(start).kozo_oauth}` }, ...at });
    // GitHub may be away, which is no fault of the store.
    if (r.status >= 400 && r.status < 500) this.problem(`GitHub's sign-in answered ${r.status} ${r.body}`);
    return r.outcome ? cookies(r) : undefined;
  }

  cookie(session, name) { return { raw: true, headers: { Cookie: `${name}=${session[name]}` } }; }

  async token(account, session, at) {
    const auth = session ? this.cookie(session, 'kozo_access') : { raw: true, token: account.token };
    const r = await this.call(account, 'POST', '/api/v1/tokens', { name: `token ${this.next++}`, scopes: SCOPES }, { ...auth, expect: [200], ...at });
    return r.outcome ? { secret: r.json.secret, id: r.json.token.id } : undefined;
  }

  async setUp({ accounts, workspaces }) {
    for (let id = 0; id < accounts; ++id) {
      const account = { id };
      this.accounts.push(account);
      await this.control(async (at) => {
        let session, token;
        while (!(session = await this.signIn(account, at))) await this.sleep(1000);
        while (!(token = await this.token(account, session, at))) await this.sleep(1000);
        account.token = token.secret;
        account.kept = [token.id];
      });
    }
    for (let n = 0; n < workspaces; ++n) {
      const owner = this.pick(this.accounts);
      const r = await this.control((at) => this.sure(owner, 'POST', '/workspaces', { name: `Workspace ${n}` }, { expect: [200], ...at }));
      const ws = { n, id: r.json.workspace.id, owner, members: new Map([[owner, true]]), asked: new Map(), changes: 0, moves: [], assets: new Map() };
      this.workspaces.push(ws);
      for (const account of this.accounts) if (account !== owner) while (!ws.members.get(account)) await this.invite(ws, account);
    }
  }

  /** An invite works once, also when two use it at the same time. */
  async invite(ws, account, rival) {
    await this.control(async (at) => {
      const made = await this.call(ws.owner, 'POST', `/workspaces/${ws.id}/invites`, { role: 'admin' }, { ws, expect: [200], ...at });
      if (!made.outcome) return;
      const accept = async (who) => {
        ++ws.changes;
        const asked = this.now, earlier = ws.asked.get(who);
        ws.asked.set(who, asked);
        const r = await this.call(who, 'POST', '/invites/accept', { secret: made.json.secret }, { expect: [200, 404], ...at });
        ++ws.changes;
        if (r.outcome === false && ws.asked.get(who) === asked) ws.asked.set(who, earlier);
        // Refused, someone is what they were: a member still, perhaps, whose removal nobody saw the end of.
        const was = ws.members.get(who);
        ws.members.set(who, r.outcome || (r.outcome === false ? was : was || undefined));
        return r.outcome;
      };
      if (!rival) return void this.problemIf((await accept(account)) === false, `an invite to ${ws.id} was refused at ${this.now}`);
      // At one replica: only there is a lock.
      at.ip ??= this.pick(this.world.replicas).ip;
      const got = await Promise.all([accept(account), accept(rival)]);
      this.problemIf(got.every((x) => x === true) || got.every((x) => x === false), `an invite to ${ws.id} was taken by ${got} at ${this.now}`);
    });
  }

  async memberWork(ws) {
    const others = this.accounts.filter((a) => a !== ws.owner);
    if (!others.length) return;
    const account = this.pick(others);
    if (!ws.members.get(account)) return this.invite(ws, account, this.below(2) ? this.pick(others.filter((a) => a !== account && ws.members.get(a) === false)) : undefined);
    if (this.below(2)) return;
    await this.control(async (at) => {
      if (!account.userId) {
        const me = await this.call(account, 'GET', '/auth/me', undefined, { expect: [200] });
        if (!me.outcome) return;
        account.userId = me.json.user.id;
      }
      ++ws.changes;
      ws.members.set(account, undefined);
      const r = await this.call(ws.owner, 'DELETE', `/workspaces/${ws.id}/members/${account.userId}`, undefined, { expect: [200, 404], ...at });
      ++ws.changes;
      if (r.outcome === undefined) return;
      ws.members.set(account, false);
      const seen = await this.call(account, 'GET', `/workspaces/${ws.id}`, undefined, { expect: [200, 404] });
      // Unless they are asked in again before a slow answer comes, be it that of the removal.
      this.problemIf(seen.status === 200 && !(ws.asked.get(account) >= r.from), `a member that left at ${r.to} sees ${ws.id} at ${seen.from}`);
    });
  }

  /** A token works until it is revoked, and then nowhere. */
  async tokenWork(account) {
    const token = await this.control((at) => this.token(account, undefined, at));
    if (!token) return;
    const read = async (ok) => {
      const r = await this.call(undefined, 'GET', '/auth/me', undefined, { token: token.secret });
      this.problemIf(r.outcome !== undefined && r.outcome !== ok, `token ${token.id} was answered ${r.status} at ${r.from}${ok ? '' : ', after it was revoked'}`);
    };
    await read(true);
    if (this.below(3) === 0) return void account.kept.push(token.id);
    const r = await this.control((at) => this.call(account, 'DELETE', `/tokens/${token.id}`, undefined, { expect: [200], ...at }));
    if (r.outcome) for (let i = 0; i < 3; ++i) await read(false);
  }

  /** A browser: its session is renewed, also by two tabs at once, and ends when it signs out. */
  async sessionWork(account) {
    let session = await this.control((at) => this.signIn(account, at));
    if (!session) return;
    const refresh = (s) => this.call(undefined, 'POST', '/auth/refresh', undefined, this.cookie(s, 'kozo_refresh'));
    for (let i = this.below(3); i >= 0; --i) {
      const me = await this.call(undefined, 'GET', '/api/v1/auth/me', undefined, this.cookie(session, 'kozo_access'));
      this.problemIf(me.outcome === false, `a session was answered ${me.status} at ${me.from}`);
      const all = await Promise.all(Array.from({ length: 1 + (this.below(3) === 0) }, () => refresh(session)));
      const good = all.filter((r) => r.status === 200);
      this.problemIf(all.some((r) => r.status === 401) && !all.some((r) => r.outcome === undefined), `a refresh was answered ${all.map((r) => r.status)} at ${all[0].from}`);
      // Without a new pair nobody knows whether the old one still works.
      if (!good.length) return;
      session = Object.fromEntries(good[0].headers['set-cookie'].split('\n').map((c) => /^(\w+)=([^;]*)/.exec(c).slice(1)));
      await this.sleep(this.below(5000));
    }
    const out = await this.call(undefined, 'POST', '/auth/logout', undefined, this.cookie(session, 'kozo_refresh'));
    if (!out.outcome) return;
    const again = await refresh(session);
    this.problemIf(again.status === 200, `a session was renewed at ${again.from}, after it was signed out from ${out.from} to ${out.to}`);
  }

  // ---- documents

  home(ws) { return this.world.sticky ? this.world.replicas[ws.n % this.world.replicas.length] : this.pick(this.world.replicas); }
  key(ws, path = '') { return `/workspaces/${ws.id}${path}`; }

  /** A request that changes the documents of a workspace. */
  async change(ws, account, method, path, body, { purge, ...options } = {}) {
    const op = { path: body?.path ?? body?.from, shares: /\/(shares|move)\b/.test(path) || body?.auto_rename === true, ip: this.home(ws).ip, from: this.now, to: Infinity, purge, what: `${method} ${path} ${JSON.stringify(body ?? {}).slice(0, 200)} from ${this.now}` };
    this.truth.of(ws.id).ops.push(op);
    const r = await this.call(account, method, this.key(ws, path), body, { ws, ip: op.ip, ...options });
    // What a replica that was killed had sent may still be on its way.
    op.to = r.error ? this.now + 300 : this.now;
    r.op = op;
    return r;
  }

  line() { return `line ${this.next++}`; }

  /** After a write of `text` with the new `line`: it is there, or it never was. */
  wrote(ws, r, line, path, text, what) {
    if (r.outcome === false) this.refused.push({ line, ws, op: r.op, status: r.status, what: `${what} at ${r.from}, ${r.status}` });
    if (!r.outcome) return;
    this.added.push({ line, ws, what: `${what} at ${r.from}` });
    this.problemIf(!this.truth.versions(ws.id, path, r.from, r.to).includes(text), `${what} at ${r.from} was confirmed, and is not in ${path} of ${ws.id}: ${JSON.stringify(this.truth.versions(ws.id, path, r.from, r.to))}`);
  }

  async read(ws, account, path, options) {
    const r = await this.call(account, 'GET', this.key(ws, `/doc?path=${q(path)}`), undefined, { ws, expect: [200, 404], ...options });
    if (r.status !== 200 && r.status !== 404) return undefined;
    if (r.json?.message === 'no such workspace') return undefined;
    const text = r.json.doc?.content ?? null, had = this.truth.versions(ws.id, path, r.from, r.to);
    this.problemIf(!had.includes(text), `${path} of ${ws.id} was ${JSON.stringify(text)} from ${r.from} to ${r.to} at ${r.ip}, not ${JSON.stringify(had)}`);
    this.problemIf(text !== null && r.json.doc.rev !== sha(text), `${path} of ${ws.id} has the rev ${r.json.doc?.rev} at ${r.from}`);
    return r.json.doc;
  }

  /** A refusal because of what is there now is right only if that was there. */
  refusal(ws, r, path, base) {
    const had = this.truth.versions(ws.id, path, r.from, r.to);
    if (r.status === 404 && r.json?.message === 'no such document') this.problemIf(!had.includes(null), `${r.op.what} was answered 404, but ${path} was there`);
    const { current_rev: rev, current_content: text } = r.json?.details ?? {};
    if (rev) this.problemIf(rev === base || !had.includes(text), `${r.op.what} was answered 409 with ${JSON.stringify(text)}, not ${JSON.stringify(had)}`);
  }

  moved(ws, r, moves) { ws.moves.push({ ...moves, from: r.from, to: r.op.to, op: r.op, ok: r.outcome }); }

  async docWork(ws, account) {
    const n = this.below(24), paths = this.truth.files(ws.id);
    const path = paths.length ? this.pick(paths) : undefined;
    if (!path || n < 4) return this.create(ws, account);
    if (n < 11) return this.write(ws, account, path);
    if (n < 14) return this.edit(ws, account, path);
    if (n < 15) {
      const body = { path, ...(this.below(2) ? { tags: [`tag-${this.next++}`] } : { title: this.pick(TITLES) }) };
      const r = await this.change(ws, account, 'PATCH', '/doc', body, { expect: [200, 404] });
      this.refusal(ws, r, path);
      if (r.status === 200) this.problemIf(!this.truth.versions(ws.id, path, r.from, r.to).includes(r.json.doc.content), `${r.op.what} was confirmed, and is not stored`);
    } else if (n < 17) await this.move(ws, account, path);
    else if (n < 19) {
      const r = await this.change(ws, account, 'DELETE', `/doc?path=${q(path)}`, undefined, { expect: [200, 404] });
      this.refusal(ws, r, path);
      if (r.status !== 200) return;
      const entry = `.trash/${r.json.trashed.name}.md`;
      this.problemIf(this.truth.versions(ws.id, entry, r.from, r.to).every((t) => t === null), `${r.op.what} was confirmed, and ${entry} is not there`);
      this.problemIf(!this.truth.versions(ws.id, path, r.from, r.to).includes(null), `${r.op.what} was confirmed, and it is still there`);
    } else if (n < 21) await this.trashWork(ws, account);
    else if (n < 23) await this.folderWork(ws, account);
    else await this.read(ws, account, path);
  }

  async create(ws, account) {
    const line = this.line(), title = this.pick(TITLES), folder = this.pick(FOLDERS);
    const asset = ws.assets.size && this.below(3) === 0 ? `![](assets/${[...ws.assets.keys()][0].slice(0, 2)}/${[...ws.assets.keys()][0]}.png)\n\n` : '';
    const text = `# ${title}\n\n${asset}${line}\nend\n`;
    const kind = this.below(6);
    if (kind < 4) {
      const r = await this.change(ws, account, 'POST', '/docs', { folder, title, content: text }, { expect: [200, 404] });
      return this.wrote(ws, r, line, r.json?.doc?.path, text, r.op.what);
    }
    if (kind < 5) {
      const r = await this.change(ws, account, 'POST', '/import/markdown', { folder, name: `${title}.md`, content: text }, { expect: [200, 404] });
      return this.wrote(ws, r, line, r.json?.docs?.[0], text, r.op.what);
    }
    // To an exact path, which must be free.
    const path = `${folder ? `${folder}/` : ''}exact-${this.below(4)}.md`;
    const r = await this.change(ws, account, 'PUT', '/doc', { path, content: text }, { expect: [200, 404, 409] });
    if (r.status === 409) this.refusal(ws, r, path);
    this.wrote(ws, r, line, path, text, r.op.what);
  }

  async write(ws, account, path) {
    const doc = await this.read(ws, account, path);
    if (!doc) return;
    if (this.below(3) === 0) await this.sleep(this.below(3000));
    const send = async () => {
      const line = this.line(), rename = this.below(4) === 0;
      let text = doc.content.replace(/end\n$/, `${line}\nend\n`);
      if (rename) text = text.replace(/^# .*$/m, `# ${this.pick(TITLES)}`);
      const r = await this.change(ws, account, 'PUT', '/doc', { path, content: text, base_rev: doc.rev, auto_rename: rename }, { expect: [200, 404, 409] });
      this.refusal(ws, r, path, doc.rev);
      const at = r.json?.doc?.path;
      if (rename && at !== path) this.moved(ws, r, { source: path, dest: at });
      this.wrote(ws, r, line, at, text, r.op.what);
      return r;
    };
    // Two that read the same revision: only one of them may win.
    await Promise.all(Array.from({ length: 1 + (this.below(4) === 0) }, send));
  }

  async edit(ws, account, path) {
    const base = this.below(2) ? await this.read(ws, account, path) : undefined;
    const line = this.line();
    const r = await this.change(ws, account, 'POST', '/doc/edit', { path, edits: [{ old_text: '\nend\n', new_text: `\n${line}\nend\n` }], ...(base && { base_rev: base.rev }) }, { expect: [200, 404, 409] });
    this.refusal(ws, r, path, base?.rev);
    this.wrote(ws, r, line, path, r.json?.doc?.content, r.op.what);
  }

  async move(ws, account, path) {
    const folder = this.pick(FOLDERS);
    const to = this.below(2) ? (folder && `${folder}/`) : `${folder ? `${folder}/` : ''}${this.pick(TITLES)}`;
    const r = await this.change(ws, account, 'POST', '/doc/move', { from: path, to }, { expect: [200, 404] });
    this.refusal(ws, r, path);
    if (r.status !== 404) this.moved(ws, r, { source: path, dest: r.json?.to });
    if (r.status === 200) this.problemIf(this.truth.versions(ws.id, r.json.to, r.from, r.to).every((t) => t === null), `${r.op.what} was confirmed, and ${r.json.to} is not there`);
  }

  async trashWork(ws, account) {
    const r = await this.call(account, 'GET', this.key(ws, '/trash'), undefined, { ws, expect: [200, 404] });
    if (r.status !== 200) return;
    const entries = r.json.trash.map((t) => `.trash/${t.name}.md`);
    for (const entry of entries) this.problemIf(this.truth.versions(ws.id, entry, r.from, r.to).every((t) => t === null), `the trash of ${ws.id} has ${entry} at ${r.from}`);
    // It may go while the list is made.
    for (const { name, original_path: origin } of r.json.trash) this.problemIf(!origin && !this.truth.busy(ws.id, r, (o) => /^POST \/trash/.test(o.what)) && r.from > this.world.calmAt(), `nobody knows where ${name} came from`);
    if (!entries.length) return;
    const { name, original_path: origin } = this.pick(r.json.trash), entry = `.trash/${name}.md`;
    if (this.below(4) === 0) {
      const all = this.below(3) === 0;
      await this.change(ws, account, 'POST', '/trash/purge', all ? {} : { name }, { purge: all || name, expect: [200, 404] });
      return;
    }
    const back = await this.change(ws, account, 'POST', '/trash/restore', { name }, { expect: [200, 404] });
    this.refusal(ws, back, entry);
    if (back.status !== 200) return;
    const folder = (p) => p.split('/').slice(0, -1).join('/');
    this.problemIf(origin && folder(back.json.doc.path) !== folder(origin), `${name} of ${origin} was restored to ${back.json.doc.path} at ${back.from}`);
  }

  async folderWork(ws, account) {
    const folder = this.pick(FOLDERS.filter(Boolean)), n = this.below(4);
    if (n === 0) await this.change(ws, account, 'POST', '/folders', { path: folder }, { expect: [200, 404, 409] });
    else if (n < 3) {
      const to = this.below(2) ? this.pick(FOLDERS.filter(Boolean)) : `moved-${this.next++}`;
      if (to === folder || to.startsWith(`${folder}/`)) return;
      const r = await this.change(ws, account, 'POST', '/folders/move', { from: folder, to }, { expect: [200, 404, 409] });
      if (r.outcome !== false) this.moved(ws, r, { source: `${folder}/`, dest: `${to}/` });
      if (r.status === 404) this.gone(ws, r, folder);
    } else {
      const r = await this.change(ws, account, 'DELETE', `/folders?path=${q(folder)}&recursive=true`, undefined, { expect: [200, 404] });
      if (r.status === 404) this.gone(ws, r, folder);
    }
  }

  /** A folder that holds a document all the time is there. */
  gone(ws, r, folder) {
    if (r.json?.message === 'no such workspace') return;
    const kept = this.truth.files(ws.id).find((p) => p.startsWith(`${folder}/`) && !this.truth.versions(ws.id, p, r.from, r.to).includes(null));
    this.problemIf(kept, `${r.op.what} was answered 404, but ${kept} was there`);
  }

  async listWork(ws, account) {
    const mine = await this.call(account, 'GET', '/workspaces', undefined, { expect: [200] });
    const { changes } = ws;
    if (mine.status === 200 && ws.members.get(account) && ws.changes === changes) {
      const kept = this.workspaces.filter((w) => w.members.get(account) && !(w.changedAt >= mine.from));
      for (const w of kept) this.problemIf(!mine.json.workspaces.some((x) => x.id === w.id), `${w.id} is not in the list of a member at ${mine.from}`);
    }
    const folder = this.pick(FOLDERS);
    const r = await this.call(account, 'GET', this.key(ws, `/docs?recursive=false&folder=${q(folder)}`), undefined, { ws, expect: [200, 404] });
    // With an index the listing is the index's, which is behind now and then.
    if (r.status !== 200 || this.world.redis) return;
    const listed = r.json.docs.map((d) => d.path);
    for (const path of listed) this.problemIf(this.truth.versions(ws.id, path, r.from, r.to).every((t) => t === null), `${folder} of ${ws.id} lists ${path} at ${r.from}`);
    for (const path of this.truth.files(ws.id)) {
      if (path.split('/').slice(0, -1).join('/') !== folder || listed.includes(path)) continue;
      this.problemIf(!this.truth.versions(ws.id, path, r.from, r.to).includes(null), `${folder} of ${ws.id} does not list ${path} at ${r.from}`);
    }
  }

  // ---- shares

  /** Whether a request that may take a document elsewhere is about the one at `path`. */
  takes(op, path) { return Boolean(op.path) && (path === op.path || path.startsWith(`${op.path}/`)); }

  /** Where the document of a share is after the moves until now; undefined when nobody can say. */
  shared(share) {
    let { path } = share;
    const moves = share.ws.moves.filter((m) => m.to >= share.from).sort((a, b) => a.to - b.to);
    const covers = (m, at) => (m.source.endsWith('/') ? at.startsWith(m.source) : at === m.source);
    for (const m of moves) {
      if (!covers(m, path)) continue;
      if (m.ok !== true || m.from <= share.to || this.truth.contended(share.ws.id, m.op)) return undefined;
      // Made while another replica wrote the list of shares it may not be in there, and then stays behind.
      if (!this.world.sticky && this.truth.busy(share.ws.id, share, (o) => o.shares && o.ip !== share.ip)) return undefined;
      // The link of a document that is in the trash waits for it where it was.
      const there = this.truth.versions(share.ws.id, path, m.from, m.to);
      if (!there[0]) { if (there.length > 1) return undefined; continue; }
      const next = m.source.endsWith('/') ? m.dest + path.slice(m.source.length) : m.dest;
      // Of two at the same time the first may be the last to be answered.
      if (moves.some((x) => x !== m && x.from <= m.to && x.to >= m.from && (covers(x, path) || covers(x, next)))) return undefined;
      // A delete can win the workspace lock after the folder move was requested.
      // Only the files actually copied to the new folder take their links with them.
      if (m.source.endsWith('/') && there.includes(null) && !this.truth.copied(share.ws.id, path, next, m)) continue;
      path = next;
    }
    return path;
  }

  async open(share, options) {
    const before = this.shared(share), was = share.revoked;
    const r = await this.call(undefined, 'GET', `/s/${share.token}.md`, undefined, { raw: true, expect: [200, 404], ...options });
    const path = this.shared(share);
    if (r.status === 200) {
      this.problemIf(was, `the share ${share.token} was open at ${r.from}, after it was revoked at ${share.revokedAt}`);
      // While a move, or a write that renames, has not been answered the link may be that of the new document already.
      const { ws } = share, text = r.body.toString(), shows = (at) => this.truth.versions(ws.id, at, r.from, r.to).includes(text);
      const moving = path && this.truth.busy(ws.id, r, (o) => o.shares && this.takes(o, path));
      if (path && path === before) this.problemIf(!shows(path) && !(moving && [...this.truth.of(ws.id).paths.keys()].some(shows)), `the share ${share.token} of ${path} showed ${JSON.stringify(text.slice(0, 200))} at ${r.from}`);
    }
    if (r.status === 404 && path && path === before && !share.touched) this.problemIf(!this.truth.versions(share.ws.id, path, r.from, r.to).includes(null) && !share.ws.moves.some((m) => m.op.to >= r.from), `the share of ${path} was answered 404 at ${r.from}`);
    return r;
  }

  async shareWork(ws, account) {
    const mine = [...this.shares.values()].filter((s) => s.ws === ws && !s.touched), n = this.below(6);
    const paths = this.truth.files(ws.id);
    if (!mine.length || n < 2) {
      if (!paths.length) return;
      const path = this.pick(paths);
      const r = await this.change(ws, account, 'POST', '/shares', { path }, { expect: [200, 404] });
      this.refusal(ws, r, path);
      if (r.status !== 200) return;
      const { token } = r.json.share, known = this.shares.get(token);
      this.problemIf(known?.revoked && known.revokedAt < r.from, `${r.op.what} gave the share ${token} that was revoked at ${known?.revokedAt}`);
      if (!known) this.shares.set(token, { token, ws, path: r.json.share.path, ip: r.ip, from: r.from, to: r.to });
    } else if (n < 5) await this.open(this.pick(mine));
    else {
      const share = this.pick(mine);
      share.touched = true;
      const r = await this.change(ws, account, 'DELETE', `/shares/${share.token}`, undefined, { expect: [200, 404] });
      if (r.status === 404 && r.json.message === 'no such share') this.problemIf(!this.truth.contended(ws.id, r.op), `the share ${share.token} of ${share.path} could not be revoked at ${r.from}`);
      if (!r.outcome) return;
      // The shares of a workspace are one object: the last of two replicas that write it wins, and may bring the share
      // back into the list, but its link only if it was about this very document.
      const path = this.shared(share), rival = (which) => !this.world.sticky && this.truth.busy(ws.id, r.op, (o) => o.shares && o.ip !== r.ip && which(o));
      if (rival((o) => o.path && (!path || this.takes(o, path)))) return;
      Object.assign(share, { revoked: true, revokedAt: this.now, relisted: rival(() => true) });
      await this.open(share);
    }
  }

  // ---- files and events

  async assetWork(ws, account) {
    const [hash, body] = ws.assets.size && this.below(2) ? this.pick([...ws.assets]) : [];
    if (!hash) {
      const size = this.world.large && this.below(4) === 0 ? 5_300_000 + this.below(500_000) : 5000 + this.below(100_000);
      const png = Buffer.alloc(size, String(this.next++));
      Buffer.from('89504e470d0a1a0a0000000d49484452000000100000001008060000001ff3ff61', 'hex').copy(png);
      const r = await this.call(account, 'PUT', this.key(ws, '/assets'), png, { ws, expect: [201, 404], headers: { 'Content-Type': 'image/png' } });
      if (r.status !== 201) return;
      this.problemIf(r.json.hash !== sha(png), `an upload of ${sha(png)} was answered ${r.body}`);
      ws.assets.set(sha(png), png);
      return;
    }
    const at = this.below(body.length), end = Math.min(body.length - 1, at + this.below(4000));
    const range = this.below(2) ? { Range: `bytes=${at}-${end}` } : {};
    const r = await this.call(account, 'GET', this.key(ws, `/assets/${hash}`), undefined, { ws, headers: range });
    if (r.outcome === undefined || r.json?.message === 'no such workspace') return;
    const want = range.Range ? body.subarray(at, end + 1) : body;
    this.problemIf(!r.body.equals(want), `the file ${hash} was answered ${r.status} at ${r.from}, with ${r.body.length} bytes`);
  }

  /** The events of a workspace: `seen` gets the name and the data of each. */
  listen(ws, account, ip, seen) {
    let text = '', open = true;
    const close = this.client.open(ip, 'GET', `/api/v1${this.key(ws, '/events')}`, { Authorization: `Bearer ${account.token}` }, Buffer.alloc(0), {
      onHead: (status) => { this.world.log(`events of ${ws.id} at ${ip}: ${status}`); open = status === 200; },
      onBody: (bytes) => {
        text += bytes.toString();
        for (let at; open && (at = text.indexOf('\n\n')) >= 0; text = text.slice(at + 2)) {
          const [, name, data] = /^event: (.*)\ndata: (.*)$/m.exec(text.slice(0, at)) ?? [];
          if (!name) continue;
          const event = JSON.parse(data);
          this.world.log(`event at ${ip}: ${name} ${data}`);
          this.problemIf(name === 'doc.changed' && !this.truth.had(ws.id, event.path, event.rev), `an event of ${ws.id} at ${this.now} has what was never stored: ${data}`);
          seen.push({ name, ...event });
        }
      },
      onEnd: () => {} });
    return close;
  }

  async eventWork(ws, account) {
    const close = this.listen(ws, account, this.pick(this.world.replicas).ip, []);
    await this.sleep(this.below(60_000));
    close();
  }

  async work(until) {
    while (this.now < until) {
      await this.sleep(this.below(this.pause));
      const ws = this.pick(this.workspaces), account = this.pick(this.accounts.filter((a) => ws.members.get(a)));
      const n = this.below(24);
      if (n < 14) await this.docWork(ws, account);
      else if (n < 17) await this.shareWork(ws, account);
      else if (n < 18) await this.listWork(ws, account);
      else if (n < 19) await this.memberWork(ws);
      else if (n < 20) await this.tokenWork(account);
      else if (n < 21) await this.sessionWork(account);
      else if (n < 23) await this.assetWork(ws, account);
      else await this.eventWork(ws, account);
    }
  }

  // ---- the end

  /** What the users were told, what the store has, and what every replica says. */
  async verify() {
    const { world, truth } = this;
    for (const { line, ws, what } of this.added) this.problemIf(!truth.gone.has(line) && !truth.of(ws.id).places.get(line), `${what} was confirmed, and ${line} is nowhere`);
    // What another replica takes away before the one that wrote it has looked at it again is answered 404: the new file,
    // or the old one of a rename.
    for (const { line, ws, op, status, what } of this.refused) {
      const first = truth.ever.get(line);
      this.problemIf(first && !(status === 404 && [op.path, first.path].some((path) => truth.rivalled(ws.id, op, path))), `${what} was refused, and ${line} is in ${first?.path} at ${first?.at}`);
    }
    for (const ws of this.workspaces) await this.live(ws);
    await Promise.all(world.replicas.map(async ({ ip }) => {
      for (const ws of this.workspaces) await this.verifyWorkspace(ws, ip);
      for (const account of this.accounts) {
        const { json } = await this.call(account, 'GET', '/tokens', undefined, { ip, expect: [200] });
        for (const id of account.kept) this.problemIf(!json?.tokens?.some((t) => t.id === id), `token ${id} is not in the list of ${account.id} at ${ip}`);
        const { json: mine } = await this.call(account, 'GET', '/workspaces', undefined, { ip, expect: [200] });
        for (const ws of this.workspaces) if (ws.members.get(account) !== undefined) this.problemIf(mine?.workspaces?.some((x) => x.id === ws.id) !== ws.members.get(account), `the list of ${account.id} at ${ip} is wrong about ${ws.id}`);
      }
    }));
  }

  /** Whoever listens hears of a change: at its replica, and with Redis at every one. */
  async live(ws) {
    const { replicas } = this.world, heard = replicas.map(() => []);
    const closes = replicas.map(({ ip }, i) => this.listen(ws, ws.owner, ip, heard[i]));
    await this.sleep(2000);
    const line = this.line(), text = `# Last\n\n${line}\nend\n`;
    const r = await this.change(ws, ws.owner, 'POST', '/docs', { title: 'Last', content: text }, { expect: [200] });
    await this.sleep(10_000);
    for (const close of closes) close();
    if (r.status !== 200) return;
    replicas.forEach(({ ip }, i) => {
      if (ip !== r.ip && !this.world.redis) return;
      this.problemIf(!heard[i].some((e) => e.name === 'doc.changed' && e.rev === sha(text)), `nobody heard at ${ip} of what was written at ${r.ip} at ${r.from}: ${JSON.stringify(heard[i])}`);
    });
  }

  async verifyWorkspace(ws, ip) {
    const { world, truth } = this, { owner } = ws, at = { ws, ip, expect: [200] };
    const paths = truth.files(ws.id), docs = new Map(), same = (a, b) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());
    for (const path of paths) docs.set(path, await this.read(ws, owner, path, at));
    const folders = new Set(), listed = [];
    const walk = async (folder) => {
      const { json } = await this.call(owner, 'GET', this.key(ws, `/docs?recursive=false&folder=${q(folder)}`), undefined, at);
      for (const d of json?.docs ?? []) listed.push(d.path);
      for (const f of json?.folders ?? []) { folders.add(f.path); await walk(f.path); }
    };
    await walk('');
    this.problemIf(!same(listed, paths), `${ws.id} lists ${listed} at ${ip}, not ${paths}`);
    this.problemIf(!same(folders, truth.folders(world.store.objects, ws.id)), `${ws.id} lists the folders ${[...folders]} at ${ip}, not ${truth.folders(world.store.objects, ws.id)}`);
    const trash = await this.call(owner, 'GET', this.key(ws, '/trash'), undefined, at);
    this.problemIf(!same(trash.json?.trash?.map((t) => `.trash/${t.name}.md`) ?? [], truth.files(ws.id, true)), `the trash of ${ws.id} is ${trash.body} at ${ip}, not ${truth.files(ws.id, true)}`);
    if (world.redis) {
      const r = await this.call(owner, 'GET', this.key(ws, '/docs'), undefined, at);
      const facts = (d) => JSON.stringify([d.path, d.title, d.size, d.tags, d.updated_at]);
      this.problemIf(!same((r.json?.docs ?? []).map(facts), [...docs.values()].filter(Boolean).map(facts)), `the index of ${ws.id} at ${ip} has ${(r.json?.docs ?? []).map(facts)}, not ${[...docs.values()].filter(Boolean).map(facts)}`);
    }
    for (const [hash, body] of ws.assets) {
      const r = await this.call(owner, 'GET', this.key(ws, `/assets/${hash}`), undefined, at);
      this.problemIf(!r.body?.equals(body), `the file ${hash} is ${r.status} at ${ip}`);
    }
    const { json } = await this.call(owner, 'GET', this.key(ws, '/shares'), undefined, at);
    const known = [...this.shares.values()].filter((s) => s.ws === ws);
    for (const share of known) {
      const found = json?.shares?.find((s) => s.token === share.token), path = this.shared(share);
      const r = await this.open(share, { ip });
      if (share.revoked && !share.relisted) this.problemIf(found, `the share ${share.token} is listed at ${ip}, after it was revoked at ${share.revokedAt}`);
      if (share.touched || !path || truth.contended(ws.id, share)) continue;
      this.problemIf(found?.path !== path, `the share ${share.token} of ${path} is listed as ${JSON.stringify(found)} at ${ip}`);
      this.problemIf((r.status === 200) !== (truth.text(ws.id, path) !== null), `the share ${share.token} of ${path} is answered ${r.status} at ${ip}`);
    }
  }
}

const outputOf = (r) => r.node.output.split('\n').filter(Boolean).map((line) => `${r.ip} ${line}\n`).join('');

export async function simulate(module, seed, { faults = FAULTS, deadline = Infinity } = {}) {
  const network = new Network({ seed, maxDelay: 3 });
  const size = { replicas: 2 + network.below(2), users: 1 + network.below(6), accounts: 1 + network.below(4), workspaces: 1 + network.below(2), pause: [300, 1500, 4000][network.below(3)] };
  const sticky = network.below(2) === 0, redis = network.below(3) > 0;
  if (network.below(2)) faults = faults.filter(() => network.below(2));
  if (!redis) faults = faults.filter((f) => f !== 'redis' && f !== 'lag');
  const together = network.below(4) === 0;
  const lines = [];
  const world = { network, sticky, problems: [], count: {}, replicas: [], brokenUntil: 0, outageUntil: 0, large: network.below(4) === 0,
    log: (text) => { lines.push(`${network.now} ${text}`); if (process.env.LOG === '2') console.log(lines.at(-1)); },
    // Retries and new connections need a moment after the last fault.
    calmAt: () => world.brokenUntil + 45_000 };
  if (process.env.LOG === '3') world.trace = world.log;
  const end = START_MS + ACTIVE_MS, lastFault = end - QUIET_MS;
  const broken = (ms) => { world.brokenUntil = Math.max(world.brokenUntil, network.now + ms); };
  const trouble = (kind, odds) => () => {
    if (!faults.includes(kind) || network.now < START_MS || network.now > lastFault || network.below(odds)) return undefined;
    const how = ['503', 'lost', 'cut', 'slow'][network.below(4)];
    broken(how === 'slow' ? 40_000 : 0);
    return how;
  };
  const storeTrouble = trouble('store', 60);
  world.trouble = () => (network.now < world.outageUntil ? '503' : storeTrouble());
  world.truth = new Truth(world);
  world.store = objectStore(world);
  const hub = gitHub(world, { trouble: trouble('hub', 6) });
  if (redis) world.redis = new Redis(world);
  const env = redis ? { KOZO_REDIS_URL: 'redis://10.0.0.201:6379', KOZO_REDIS_RECONCILE_SECONDS: '60' } : {};
  let output = '';
  const start = (r) => { r.node = replica(network, module, { ip: r.ip, clock: r.clock, env }); broken(5000); };
  const stop = (r, why) => {
    if (!r.node) return;
    world.log(`${r.ip} ${why}`);
    if (network.nodes.includes(r.node)) r.node.crash(network.below(2) === 0);
    output += outputOf(r);
    r.node = undefined;
    const ms = 500 + network.below(10_000);
    broken(ms + 5000);
    network.after(ms, () => start(r));
  };
  for (let i = 1; i <= size.replicas; ++i) {
    const r = { ip: `10.0.0.${i}`, clock: faults.includes('skew') ? network.below(4001) - 2000 : 0 };
    world.replicas.push(r);
    if (together) start(r);
    else network.after(i * 2000, () => start(r));
  }
  const supervise = () => {
    for (const r of world.replicas) if (r.node?.exitCode !== undefined) {
      // A replica that finds no store while it starts gives up, for its supervisor to start it again.
      const early = !r.node.output.includes('listening') && network.now < world.calmAt();
      if (!early) world.problems.push(`${r.ip} exited with ${r.node.exitCode} at ${network.now}: ${r.node.output.slice(-300)}`);
      stop(r, `exited with ${r.node.exitCode}`);
    }
    network.after(500, supervise);
  };
  supervise();

  const fault = () => {
    if (network.now > lastFault) return;
    const kinds = faults.filter((f) => !['skew', 'store', 'hub'].includes(f));
    if (!kinds.length) return;
    const kind = kinds[network.below(kinds.length)], r = world.replicas[network.below(world.replicas.length)];
    const cut = (to, what, ms) => {
      if (network.isCut(machine(r.ip), to)) return;
      world.log(`cut ${r.ip} from ${what} for ${ms} ms`);
      broken(ms);
      network.cut(machine(r.ip), to, true);
      network.after(ms, () => network.cut(machine(r.ip), to, false));
    };
    const ms = 20 + network.below(network.below(3) ? 3000 : 40_000);
    if (kind === 'crash') stop(r, 'killed');
    else if (kind === 'lag') cut(world.redis.service, 'Redis', ms);
    else if (kind === 'cut') cut(world.store.service, 'the object store', ms);
    else if (kind === 'outage') {
      const all = 2000 + network.below(18_000);
      world.log(`the object store is out for ${all} ms`);
      world.outageUntil = network.now + all;
      broken(all);
    } else {
      const empty = network.below(3) === 0;
      world.log(`Redis starts anew${empty ? ', empty' : ''}`);
      broken(0);
      world.redis.service.reset();
      if (empty) world.redis.flush();
    }
    network.after(1000 + network.below(25_000), fault);
  };
  network.after(START_MS + 5000, fault);

  const users = new Users(world);
  users.pause = size.pause;
  let verified = false, leftOut = false;
  const main = async () => {
    await users.sleep(START_MS - 5000);
    await users.setUp(size);
    await Promise.all(Array.from({ length: size.users }, () => users.work(end)));
    await users.sleep(Math.max(0, world.calmAt() - network.now) + 1000);
    // The index is made anew once the lock of a dead replica is over (300 s), and then read again.
    // An index that Redis lost is built again when somebody asks for it, once the lock of a dead replica is over.
    for (let i = 0; redis && i < 4; ++i) {
      for (const ws of users.workspaces) await users.client.fetch(users.pick(world.replicas).ip, 'GET', `/api/v1${users.key(ws, '/docs')}`, { token: ws.owner.token });
      await users.sleep(120_000);
    }
    await users.verify();
    verified = true;
  };
  main().catch((error) => { world.problems.push(`model: ${error.stack}`); verified = true; });
  try {
    await network.runWith({ settle: () => new Promise((done) => setImmediate(done)), budget: 20_000n,
      until: () => verified || (leftOut = Date.now() > deadline) || network.now > end + 3_600_000 || (process.env.STOP && network.now > Number(process.env.STOP)) });
    if (!verified && !leftOut) world.problems.push('the run does not end');
  } catch (error) {
    world.problems.unshift(error.stack.slice(0, 1500));
  }
  for (const r of world.replicas) if (r.node) output += outputOf(r);
  const crash = /CRASH REPORT|crashed|\b(?:badmatch|function_clause|let_assert|case_clause|undef)\b/.exec(output);
  if (crash) world.problems.push(`the output has a crash: ${output.slice(Math.max(0, crash.index - 300), crash.index + 900)}`);
  const hash = sha(`${network.now} ${network.sequence} ${lines.join('\n')} ${output}`).slice(0, 12);
  const stats = `${size.replicas} replicas${sticky ? ' sticky' : ''}${redis ? ' redis' : ''} ${size.users} users ${size.accounts} accounts ${size.workspaces} workspaces ${size.pause} ms ${faults.join(',') || 'no faults'}: ` +
    `${users.added.length} lines ${world.truth.gone.size} gone ${users.shares.size} shares ${world.store.objects.size} objects ${world.store.uploads.size} open uploads ${Object.entries(world.count).map(([s, n]) => `${s}x${n}`).join(' ')}`;
  hub.reset();
  return { problems: world.problems, leftOut, hash, lines, output, stats, now: network.now };
}

if (process.argv[1].endsWith('cluster.mjs')) {
  const [file, seed, count = '1'] = process.argv.slice(2);
  const module = new WebAssembly.Module(readFileSync(file));
  for (let i = 0; i < Number(count); ++i) {
    const started = Date.now();
    const deadline = process.env.DEADLINE ? started + Number(process.env.DEADLINE) * 1000 : Infinity;
    const r = await simulate(module, Number(seed) + i, { deadline });
    console.log(`seed ${Number(seed) + i} ${r.problems.length ? 'FAIL' : r.leftOut ? `left out at ${r.now} ms` : 'ok'} ${r.stats} (${Date.now() - started} ms) ${r.hash}`);
    for (const p of r.problems.slice(0, 40)) console.log(`  ${p}`);
    if (process.env.LOG === '1' || process.env.LOG === '3') console.log(r.lines.join('\n'));
    if (process.env.SHOW) console.log(r.output.slice(-Number(process.env.SHOW)));
  }
  process.exit(0);
}
