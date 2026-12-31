// node cluster.mjs FILE.wasm SEED [COUNT]: replicas of Kozo, each in an instance of its own, on one model of S3, one of
// Redis and one of GitHub, with users that change the same documents at the same time, while the seed picks faults. The
// run knows what the store held at each moment and what the users were told, and checks one against the other.
import { readFileSync } from 'node:fs';
import { Legacy, png } from './legacy.mjs';
import { Redis } from './redis.mjs';
import { Network } from './sim_net.mjs';
import { index, sameCursor, Truth } from './truth.mjs';
import { Client, PASSWORD, gitHub, machine, objectStore, replica, sha } from './world.mjs';

const FAULTS = (process.env.FAULTS ?? 'crash,cut,hub,lag,outage,redis,skew,store').split(',').filter(Boolean);
const ACTIVE_MS = Number(process.env.ACTIVE ?? 300) * 1000;
const START_MS = 15_000;
// The users go on for so long after the last fault, so that what does not recover while it is used is seen.
const QUIET_MS = Math.min(90_000, ACTIVE_MS / 2);
const TITLES = ['Paper and ink', 'Daily', 'Plan', 'Read me', '纸与墨'];
const FOLDERS = ['', '', 'notes', 'notes/daily', 'plans', 'archive'];
const SCOPES = ['read', 'write', 'share', 'admin'];
const REDIS_SNIPPET_BYTES = 16_384;
const q = encodeURIComponent;
const parentPath = (path) => path.split('/').slice(0, -1).join('/');
const target = ({ object_id, generation, content_rev, location_rev, share_rev, tree_rev }) =>
  ({ object_id, generation, content_rev, location_rev, share_rev, tree_rev });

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
    // A download stops when its reader leaves the workspace.
    const left = ws?.leaving?.get(account) >= from, stopped = left && /^closed after 20[06]$/.test(r.error);
    // A write gives up after it lost to eight others, and is sent again as it was. Then eight were published meanwhile.
    const others = ws && (body?.sync || path === this.key(ws, '/sync/push')) && r.status === 503 && r.json?.code === 'unavailable'
      && r.json.message === 'workspace publication busy; retry original batch' ? this.truth.commits(ws.id, from, r.to) : undefined;
    this.problemIf(others < 8, `${said} after ${others} commits`);
    const upgrading = r.status === 503 && (r.json?.code ?? r.json?.error) === 'workspace_upgrading';
    if (upgrading) this.problemIf(!this.old(ws).some((old) => !(old.activeAt < from)), `${said} though it was ready`);
    const expectedUnavailable = upgrading || others >= 8 || r.status === 503 && options.unavailable?.includes(r.json?.code)
      || r.status === 504 && options.pending && r.json?.code === 'outcome_unknown';
    if (r.status === 500 || (calm && !(r.status < 500) && !expectedUnavailable && !stopped)) this.problem(`${said}${calm ? ' though nothing was broken' : ''}`);
    if (r.status === 401 && token && token === account?.token) this.problem(`${said} to a valid token`);
    else if (options.expect && r.status < 500 && !options.expect.includes(r.status)) this.problem(said);
    if (r.status === 404 && member && !left && ws.changes === changes && r.json?.message === 'no such workspace') this.problem(`${said} to a member`);
    return r;
  }

  /** The workspaces of an earlier Kozo that a request to `ws`, or to none in particular, can be about. */
  old(ws) { return [...this.world.legacy?.workspaces.values() ?? []].filter((old) => !ws || old.id === ws.id); }

  /** Until it is known: for what is safe to repeat. */
  async sure(...args) {
    for (let attempts = 1; ; ++attempts) {
      const r = await this.call(...args);
      if (r.outcome !== undefined) return { ...r, attempts };
      await this.sleep(500 + this.below(4000));
    }
  }

  /** Serialize roster and account bookkeeping. The two invite consumers
   * deliberately race inside this turn, on separate replicas. */
  async control(work) {
    const before = this.turn;
    let done;
    this.turn = new Promise((f) => { done = f; });
    await before;
    try { return await work(this.world.sticky ? { ip: this.world.replicas[0].ip } : {}); } finally { done(); }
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
    const operation_id = this.id('token');
    const body = { name: operation_id, scopes: SCOPES, operation_id };
    const issue = async () => {
      const r = await this.call(account, 'POST', '/api/v1/sync/tokens', body, { ...auth, expect: [200, 409], ...at });
      this.problemIf(r.status === 200 && !(r.json?.secret && r.json.token?.id), `${operation_id} was issued at ${r.from} without its secret or ID`);
      return r;
    };
    const issued = (r) => (r.status === 200 && r.json?.secret && r.json.token?.id ? { secret: r.json.secret, id: r.json.token.id } : undefined);
    const first = await issue();
    this.problemIf(first.status === 409, `the new operation ${operation_id} was answered 409 at ${first.from}`);
    if (first.outcome !== undefined) return issued(first);
    // As the app does: ask what became of it, and repeat the request if it was not completed. That completes it, but
    // the secret of the first request is lost: 409. From then on the token is there to be found, and is revoked.
    for (let complete = false; ;) {
      const r = await this.call(account, 'GET', `/api/v1/tokens/status?operation_id=${q(operation_id)}`, undefined,
        { ...auth, expect: complete ? [200] : [200, 404], pending: !complete, ...at });
      if (r.status === 200) {
        const token = r.json?.token;
        if (!token?.id || token.name !== operation_id) return void this.problem(`the status of ${operation_id} at ${r.from} has another token`);
        await this.sure(account, 'DELETE', `/api/v1/tokens/${token.id}`, undefined, { ...auth, expect: [200], ...at });
        return undefined;
      }
      const unknown = r.status === 504 && r.json?.code === 'outcome_unknown', none = r.status === 404 && r.json?.code === 'not_found';
      if (complete ? r.outcome === false || (unknown && r.json.message.startsWith('issuance reserved')) : r.outcome === false && !none) {
        return void this.problem(`${operation_id}${complete ? ' was completed, but' : ''} has no status at ${r.from}: ${r.status} ${r.body}`);
      }
      if (!complete && (unknown || none)) {
        const again = await issue();
        if (again.status === 200) return issued(again);
        if (again.outcome === false && again.status !== 409) return undefined;
        complete = again.status === 409;
      }
      await this.sleep(500 + this.below(4000));
    }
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
        const me = await this.sure(account, 'GET', '/auth/me', undefined, { expect: [200], ...at });
        account.userId = me.json.user.id;
        const mine = await this.sure(account, 'GET', '/workspaces', undefined, { expect: [200], ...at });
        const before = this.world.legacy?.users[id];
        if (before) {
          const same = JSON.stringify(mine.json.workspaces.map((ws) => ws.id).sort()) === JSON.stringify([...before.record.workspace_ids].sort());
          this.problemIf(before.userId !== account.userId || !same, `account ${id} of an earlier Kozo came back as ${account.userId} with ${mine.body}`);
          this.problemIf(this.old().some((ws) => ws.level), 'a list of workspaces converts one');
          const known = await this.sure(undefined, 'GET', '/auth/me', undefined, { token: before.secret, expect: [200], ...at });
          this.problemIf(known.json.user?.id !== account.userId, `the token of an earlier Kozo is of ${known.body}`);
          account.kept.push(before.token);
          return;
        }
        const owned = mine.json.workspaces.filter((ws) => ws.role === 'owner');
        this.problemIf(owned.length !== 1 || owned[0].sync_mode !== 'sync_v1' || !this.truth.of(owned[0].id).commit,
          `first sign-in of account ${id} did not publish exactly one synchronized personal workspace`);
      });
    }
    // One of an earlier Kozo that everybody has, and one that is somebody's own. The end opens the others.
    for (const old of this.old().filter((ws) => !ws.personal || ws.owner.id === 0)) {
      const members = new Map(this.accounts.map((account) => [account, [old.owner, ...old.members].some((user) => user.id === account.id)]));
      const ws = { n: this.workspaces.length, id: old.id, old, owner: this.accounts[old.owner.id], members, changes: 0, leaving: new Map(), assets: new Map(old.assets) };
      this.workspaces.push(ws);
      for (const token of old.shares.keys()) this.shares.set(token, { token, ws });
      if (this.below(2)) await Promise.all(this.world.replicas.map(({ ip }) => this.call(ws.owner, 'GET', this.key(ws), undefined, { ws, ip, expect: [200] })));
    }
    for (let i = 0; i < workspaces; ++i) {
      const n = this.workspaces.length;
      const owner = this.pick(this.accounts);
      const body = { name: `Workspace ${n}`, creation_id: this.id('workspace') };
      const r = await this.control((at) => this.sure(owner, 'POST', '/sync/workspaces', body, { expect: [200], ...at }));
      const replay = await this.sure(owner, 'POST', '/sync/workspaces', body, { expect: [200], ip: this.pick(this.world.replicas.filter(({ ip }) => ip !== r.ip)).ip });
      const { id, sync_mode } = r.json.workspace;
      this.problemIf(id !== replay.json.workspace.id || sync_mode !== 'sync_v1' || !this.truth.of(id).commit,
        `workspace creation ${body.creation_id} did not publish one synchronized workspace`);
      const ws = { n, id, owner, members: new Map([[owner, true]]), changes: 0, leaving: new Map(), assets: new Map() };
      this.workspaces.push(ws);
      const peers = this.accounts.filter((account) => account !== owner);
      if (peers.length >= 2) await this.invite(ws, peers[0], peers[1]);
      for (const account of peers) while (!ws.members.get(account)) await this.invite(ws, account);
    }
  }

  /** An invite works once, also when two use it at the same time. */
  async invite(ws, account, rival) {
    await this.control(async (at) => {
      if (ws.members.get(account)) return;
      if (rival && ws.members.get(rival)) rival = undefined;
      const base = await this.snapshot(ws, ws.owner, at);
      if (!base) return;
      const made = await this.change(ws, ws.owner, 'POST', '/invites', { role: 'admin' }, base,
        { if_revision: base.workspace_revision }, { ...at, expect: [200, 409] });
      if (!made.outcome) {
        const lost = made.status === 409 && made.json.message === 'invite already created; its secret cannot be recovered'
          && this.truth.receipt(ws.id, ws.owner.userId, made.op.key)?.decision.status === 'committed';
        this.problemIf(!lost, `an invite could not be created: ${made.status} ${made.body}`);
        return;
      }
      const accept = async (who, ip) => {
        ++ws.changes;
        const r = await this.sure(who, 'POST', '/invites/accept', { secret: made.json.secret }, { expect: [200, 404], ip });
        ++ws.changes;
        if (r.outcome) {
          this.problemIf(r.json.workspace.id !== ws.id, `invite joined a different workspace at ${r.from}`);
          ws.members.set(who, true);
        } else {
          // A reply may have been lost after accepting. Check the roster
          // instead of reusing the invite or guessing from a 404.
          const listed = await this.sure(who, 'GET', this.key(ws), undefined, { expect: [200, 404], ip });
          ws.members.set(who, listed.status === 200);
        }
        return ws.members.get(who);
      };
      const first = at.ip ?? this.pick(this.world.replicas).ip;
      if (!rival) return void this.problemIf(!(await accept(account, first)), `an invite to ${ws.id} was refused at ${this.now}`);
      const second = this.pick(this.world.replicas.filter(({ ip }) => ip !== first)).ip;
      const got = await Promise.all([accept(account, first), accept(rival, second)]);
      this.problemIf(got.filter(Boolean).length !== 1, `an invite to ${ws.id} was taken by ${got} at ${this.now}`);
    });
  }

  /** An invite that was made before the conversion works after it. */
  async oldInvite(ws) {
    const account = this.accounts[ws.old?.invited?.id], secret = ws.old?.invite;
    if (!secret) return;
    ws.old.invite = undefined;
    await this.control(async (at) => {
      ++ws.changes;
      const r = await this.sure(account, 'POST', '/invites/accept', { secret }, { expect: [200, 404], ...at });
      ++ws.changes;
      const listed = await this.sure(account, 'GET', this.key(ws), undefined, { expect: [200, 404], ...at });
      ws.members.set(account, listed.status === 200);
      this.problemIf(!ws.members.get(account), `an invite of an earlier Kozo to ${ws.id} was refused at ${r.from}: ${r.status}`);
    });
  }

  /** A workspace of an earlier Kozo opens, and tells its owner alone what could not be converted. */
  async verifyOld(old) {
    const member = old.members[0] && this.accounts[old.members[0].id];
    const r = await this.sure(this.accounts[old.owner.id], 'GET', `/workspaces/${old.id}`, undefined, { ws: { id: old.id, members: new Map() }, expect: [200] });
    this.problemIf(!old.activeAt || !this.truth.of(old.id).commit, `${old.id} was opened and is not converted`);
    const facts = (issues) => JSON.stringify(issues.map((issue) => issue.join(': ')).sort());
    const issues = (r.json.upgrade_issues ?? []).map(({ path, reason }) => [path, reason]);
    this.problemIf(facts(issues) !== facts(old.issues), `${old.id} tells ${facts(issues)} of its conversion, not ${facts(old.issues)}`);
    if (!member) return;
    const other = await this.sure(member, 'GET', `/workspaces/${old.id}`, undefined, { expect: [200, 404] });
    this.problemIf(other.json.upgrade_issues, `a member of ${old.id} sees what its conversion left`);
  }

  async memberWork(ws) {
    if (ws.old?.invite && this.below(2)) return this.oldInvite(ws);
    const others = this.accounts.filter((a) => a !== ws.owner);
    if (!others.length) return;
    const account = this.pick(others);
    if (!ws.members.get(account)) return this.invite(ws, account, this.below(2) ? this.pick(others.filter((a) => a !== account && ws.members.get(a) === false)) : undefined);
    if (this.below(2)) return;
    await this.control(async (at) => {
      if (!ws.members.get(account)) return;
      const base = await this.snapshot(ws, ws.owner, at);
      if (!base) return;
      ++ws.changes;
      // Until when a request of theirs can meet this.
      ws.leaving.set(account, Infinity);
      const r = await this.change(ws, ws.owner, 'DELETE', `/members/${account.userId}`, {}, base,
        { if_revision: base.members_rev }, { ...at, expect: [200] });
      ++ws.changes;
      if (r.outcome !== undefined) ws.leaving.set(account, r.to);
      if (!r.outcome) return;
      ws.members.set(account, false);
      const seen = await this.sure(account, 'GET', this.key(ws), undefined, { expect: [404] });
      this.problemIf(seen.status === 200, `a member that left at ${r.to} sees ${ws.id} at ${seen.from}`);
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

  id(kind) { return `sim-${kind}-${this.next++}`; }
  hexId(kind) { return sha(this.id(kind)).slice(0, 32); }

  async snapshot(ws, account, options = {}) {
    const path = this.key(ws, '/sync/snapshot'), at = { ws, expect: [200, 404, 409], ...options };
    const first = await this.call(account, 'POST', path, { limit: 100 }, at);
    if (!first.outcome) return undefined;
    const { snapshot: cursor, members_rev, workspace_revision } = first.json;
    this.problemIf(!this.truth.hasCursor(ws.id, cursor, 0, first.to), `snapshot of ${ws.id} was never published`);
    const entries = [], seen = new Set(), tokens = new Set();
    let page = first.json;
    for (;;) {
      this.problemIf(!sameCursor(page.snapshot, cursor) || page.members_rev !== members_rev, `snapshot of ${ws.id} crossed commits`);
      for (const item of page.entries) {
        const id = item.object_id ?? `${item.sha256}.${item.ext}:${item.retained}`;
        this.problemIf(seen.has(id), `snapshot of ${ws.id} repeated ${id}`);
        seen.add(id);
        entries.push(item);
      }
      const token = page.next_page_token;
      if (!token) break;
      if (tokens.has(token)) {
        this.problem(`snapshot of ${ws.id} repeated its continuation token`);
        return undefined;
      }
      tokens.add(token);
      const next = await this.call(account, 'POST', path, { limit: 100, snapshot: cursor, page_token: token }, at);
      if (!next.outcome) return undefined;
      page = next.json;
    }
    return { cursor, members_rev, workspace_revision,
      entries, live: new Map(entries.filter((item) => item.deleted_at === null && item.path).map((item) => [item.path, item])) };
  }

  /** Freeze request arguments and replica before issuing a synchronized mutation. */
  async change(ws, account, method, path, body, base, guard, options = {}) {
    const { purge, ...at } = options;
    const request = { ...body, sync: { idempotency_key: this.id('write'), cursor: base.cursor, members_rev: base.members_rev, ...guard } };
    const ip = at.ip ?? this.home(ws).ip, from = this.now;
    const op = { ip, from, to: Infinity, purge, key: request.sync.idempotency_key, what: `${method} ${path} ${JSON.stringify(request).slice(0, 220)} from ${from}` };
    if (purge) this.truth.of(ws.id).ops.push(op);
    const r = await this.sure(account, method, this.key(ws, path), request, { ws, ip, ...at });
    op.to = this.now;
    const receipt = this.truth.receipt(ws.id, account.userId, op.key);
    if (r.outcome) this.problemIf(receipt?.decision.status !== 'committed' || !sameCursor(receipt.base, base.cursor),
      `${op.what} succeeded without a committed receipt for its original base`);
    if (r.status === 409 && r.json?.details?.cursor) this.problemIf(receipt?.decision.status !== 'rejected'
      || receipt.decision.reason !== r.json.code || !sameCursor(receipt.cursor, r.json.details.cursor),
    `${op.what} returned a rejection that is not in its durable receipt`);
    // Someone who left is told no more, though the write may have been published: by an earlier attempt, or by this one
    // when the store's answer to it was lost and they left before the server looked again.
    const outcome = (r.attempts > 1 || ws.leaving.get(account) >= from) && r.status === 404 && r.json?.message === 'no such workspace'
      ? undefined : r.outcome;
    return { ...r, from, op, outcome };
  }

  line() { return `line ${this.next++}`; }

  /** An accepted edit must actually publish the exact bytes. */
  wrote(ws, r, line, path, text, body) {
    if (r.outcome === false) this.refused.push({ line, what: `${r.op.what}, ${r.status}` });
    if (!r.outcome) return;
    this.added.push({ line, ws, what: r.op.what });
    this.problemIf(!body?.split('\n').includes(line) || (text !== undefined && body !== text),
      `${r.op.what} returned the wrong body`);
    this.problemIf(!path || !this.truth.versions(ws.id, path, r.from, r.to).includes(body),
      `${r.op.what} was confirmed but did not publish the returned bytes at ${path}`);
  }

  /** What is created or restored is in the folder that was asked for by its id, wherever that was moved meanwhile. */
  placed(ws, r, parent_id, got) {
    this.problemIf(r.outcome && (!got || !this.truth.inFolder(ws.id, got, parent_id, r.from, r.to)),
      `${r.op.what} was put at ${got}, not in ${parent_id ?? 'the root'}`);
  }

  /** What is new gets the name that was asked for, with a number if something had it meanwhile. */
  named(ws, r, path, got) {
    if (!r.outcome || !got) return;
    const dir = parentPath(got), name = path.slice(path.lastIndexOf('/') + 1), end = name.endsWith('.md') ? '.md' : '';
    const other = got.slice(dir && dir.length + 1);
    if (other === name) return;
    const stem = `${name.slice(0, name.length - end.length)}-`, wanted = dir ? `${dir}/${name}` : name;
    this.problemIf(!other.startsWith(stem) || !/^([2-9]|[1-9]\d+)$/.test(other.slice(stem.length, other.length - end.length)) || !other.endsWith(end)
      || this.truth[end ? 'versions' : 'folders'](ws.id, wanted, r.from, r.to).every((had) => had === null), `${r.op.what} was put at ${got}, but ${wanted} was free`);
  }

  async read(ws, account, path, options) {
    const r = await this.call(account, 'GET', this.key(ws, `/doc?path=${q(path)}`), undefined, { ws, expect: [200, 404], ...options });
    if (r.status !== 200 && r.status !== 404) return undefined;
    if (r.json?.message === 'no such workspace') return undefined;
    const text = r.json.doc?.content ?? null, had = this.truth.versions(ws.id, path, r.from, r.to);
    this.problemIf(!had.includes(text), `${path} of ${ws.id} was ${JSON.stringify(text)} from ${r.from} to ${r.to} at ${r.ip}, not ${JSON.stringify(had)}`);
    this.problemIf(text !== null && (r.json.doc.rev !== sha(text) || r.json.doc.size !== Buffer.byteLength(text)),
      `${path} of ${ws.id} returned the wrong revision or size at ${r.from}`);
    return r.json.doc;
  }

  async pinnedBody(ws, account, item, options) {
    const r = await this.call(account, 'GET', item.body.url, undefined, { ws, raw: true, token: account.token, expect: [200, 404], ...options });
    if (!r.outcome) return undefined;
    this.problemIf(r.body.length !== item.body.size || sha(r.body) !== item.body.sha256,
      `body of ${item.object_id} does not match its pinned snapshot`);
    return r.body.toString();
  }

  parent(base, folder) {
    if (!folder) return null;
    const item = base.live.get(folder);
    return item?.kind === 'folder' ? item.object_id : undefined;
  }

  async docWork(ws, account) {
    const base = await this.snapshot(ws, account);
    if (!base) return;
    const n = this.below(24);
    const doc = this.pick([...base.live.values()].filter((item) => item.kind === 'doc'));
    if (!doc || n < 4) return this.create(ws, account, base);
    if (n < 11) return this.write(ws, account, base, doc);
    if (n < 14) return this.edit(ws, account, base, doc);
    if (n < 15) {
      const body = { path: doc.path, ...(this.below(2) ? { tags: [this.id('tag')] } : { title: this.pick(TITLES) }) };
      const r = await this.change(ws, account, 'PATCH', '/doc', body, base, target(doc), { expect: [200, 404, 409] });
      if (r.outcome) this.problemIf(!this.truth.versions(ws.id, r.json.doc.path, r.from, r.to).includes(r.json.doc.content),
        `${r.op.what} was confirmed but is absent from the published history`);
    } else if (n < 17) await this.move(ws, account, base, doc);
    else if (n < 19) {
      const r = await this.change(ws, account, 'DELETE', `/doc?path=${q(doc.path)}`, {}, base, target(doc), { expect: [200, 404, 409] });
      if (!r.outcome) return;
      const entry = `.trash/${doc.object_id}.md`;
      this.problemIf(r.json.trashed.name !== doc.object_id || this.truth.versions(ws.id, entry, r.from, r.to).every((t) => t === null),
        `${r.op.what} did not trash its stable target`);
      this.problemIf(!this.truth.versions(ws.id, doc.path, r.from, r.to).includes(null), `${r.op.what} was confirmed but its path was never removed`);
    } else if (n < 21) await this.trashWork(ws, account, base);
    else if (n < 23) await this.folderWork(ws, account, base);
    else await this.read(ws, account, doc.path);
  }

  async create(ws, account, base) {
    const line = this.line(), title = this.pick(TITLES);
    const folder = this.pick([null, ...[...base.live.values()].filter((item) => item.kind === 'folder')]);
    const parent_id = folder ? folder.object_id : null;
    const asset = ws.assets.size && this.below(3) === 0 ? `![](assets/${[...ws.assets.keys()][0].slice(0, 2)}/${[...ws.assets.keys()][0]}.png)

` : '';
    const text = `# ${title}

${asset}${line}
end
`;
    const guard = { object_id: this.id('doc'), parent_id };
    const options = { expect: [200, 404, 409] };
    const kind = this.below(6), dir = folder ? folder.path : '';
    if (kind < 4) {
      const r = await this.change(ws, account, 'POST', '/docs', { folder: dir, title, content: text }, base, guard, options);
      this.placed(ws, r, parent_id, r.json?.doc?.path);
      return this.wrote(ws, r, line, r.json?.doc?.path, text, r.json?.doc?.content);
    }
    if (kind < 5) {
      const r = await this.change(ws, account, 'POST', '/import/markdown', { folder: dir, name: `${title}.md`, content: text }, base, guard, options);
      this.placed(ws, r, parent_id, r.json?.docs?.[0]);
      return this.wrote(ws, r, line, r.json?.docs?.[0], text, text); // the answer has no text
    }
    const path = `${dir ? `${dir}/` : ''}exact-${this.below(4)}.md`;
    const r = await this.change(ws, account, 'PUT', '/doc', { path, content: text }, base, guard, options);
    this.wrote(ws, r, line, r.json?.doc?.path, text, r.json?.doc?.content);
    this.placed(ws, r, parent_id, r.json?.doc?.path);
    this.named(ws, r, path, r.json?.doc?.path);
  }

  async write(ws, account, base, doc) {
    const before = await this.pinnedBody(ws, account, doc);
    if (before === undefined) return;
    if (this.below(3) === 0) await this.sleep(this.below(3000));
    const send = async (ip) => {
      const line = this.line(), rename = this.below(4) === 0;
      let text = before.replace(/end\n$/, `${line}
end
`);
      if (rename) text = text.replace(/^# .*$/m, `# ${this.pick(TITLES)}`);
      const r = await this.change(ws, account, 'PUT', '/doc', { path: doc.path, content: text, auto_rename: rename },
        base, target(doc), { ip, expect: [200, 404, 409] });
      this.wrote(ws, r, line, r.json?.doc?.path, text, r.json?.doc?.content);
      return r;
    };
    const ip = this.home(ws).ip;
    if (this.below(4)) return send(ip);
    const other = this.world.sticky ? ip : this.pick(this.world.replicas.filter((r) => r.ip !== ip)).ip;
    const race = await Promise.all([send(ip), send(other)]);
    this.problemIf(race.every((r) => r.outcome), `two writes to ${doc.object_id} revision ${doc.content_rev} succeeded`);
  }

  async edit(ws, account, base, doc) {
    const before = await this.pinnedBody(ws, account, doc);
    if (before === undefined) return;
    const line = this.line(), old_text = '\nend\n', new_text = `
${line}
end
`;
    const r = await this.change(ws, account, 'POST', '/doc/edit', { path: doc.path, edits: [{ old_text, new_text }] },
      base, target(doc), { expect: [200, 404, 409] });
    this.wrote(ws, r, line, r.json?.doc?.path, before.replace(old_text, new_text), r.json?.doc?.content);
  }

  async move(ws, account, base, doc) {
    const folder = this.pick(['', ...[...base.live.values()].filter((item) => item.kind === 'folder').map((item) => item.path)]);
    const dir = folder && `${folder}/`;
    const to = this.below(2) ? dir : `${dir}moved-${this.next++}.md`;
    const r = await this.change(ws, account, 'POST', '/doc/move', { from: doc.path, to }, base,
      { ...target(doc), parent_id: this.parent(base, folder) }, { expect: [200, 404, 409] });
    if (r.outcome) this.problemIf(this.truth.versions(ws.id, r.json.to, r.from, r.to).every((t) => t === null),
      `${r.op.what} was confirmed but its destination was never published`);
  }

  async trashWork(ws, account, base) {
    const r = await this.call(account, 'GET', this.key(ws, '/trash'), undefined, { ws, expect: [200, 404] });
    if (!r.outcome) return;
    for (const { name, original_path, size } of r.json.trash) {
      this.problemIf(!this.truth.trashed(ws.id, name, r.from, r.to).some((item) => item?.original_path === original_path && item.size === size),
        `trash of ${ws.id} returned ${name} without its published identity and origin`);
    }
    const items = base.entries.filter((item) => item.kind === 'doc' && item.deleted_at !== null);
    const doc = this.pick(items);
    if (!doc) return;
    if (this.below(4) === 0) {
      const selected = this.below(3) === 0 ? items : [doc];
      const targets = selected.map(({ object_id, generation, tree_rev }) => ({ object_id, generation, tree_rev }));
      const purge = new Set(targets.map((item) => item.object_id));
      const out = await this.change(ws, account, 'POST', '/trash/purge', {}, base, { targets }, { purge, expect: [200, 404, 409] });
      if (out.outcome) this.problemIf(out.json.purged !== targets.length || targets.some(({ object_id }) =>
        !this.truth.versions(ws.id, `.trash/${object_id}.md`, out.from, out.to).includes(null)),
      `${out.op.what} did not purge its selected targets`);
      return;
    }
    const item = r.json.trash.find(({ name }) => name === doc.object_id);
    if (!item) return;
    // An old workspace's trash does not always say where a document was: then it needs a name, and goes to the root.
    const name = item.original_path ? undefined : `back-${this.below(3)}.md`;
    const parent_id = name ? null : this.parent(base, parentPath(item.original_path)) ?? null;
    const back = await this.change(ws, account, 'POST', '/trash/restore', { name: doc.object_id }, base,
      { ...target(doc), parent_id, ...name && { destination_name: name } }, { expect: [200, 404, 409] });
    if (back.outcome) {
      this.placed(ws, back, parent_id, back.json.doc.path);
      if (name) this.named(ws, back, name, back.json.doc.path);
      this.problemIf(!this.truth.versions(ws.id, back.json.doc.path, back.from, back.to).includes(back.json.doc.content),
        `${back.op.what} was confirmed but its bytes were never restored`);
    }
  }

  async folderWork(ws, account, base) {
    const folders = [...base.live.values()].filter((item) => item.kind === 'folder'), n = this.below(4);
    const folder = this.pick(folders);
    if (!folder || n === 0) {
      const path = this.pick(FOLDERS.filter(Boolean)), parent_id = this.parent(base, parentPath(path));
      if (parent_id === undefined) return;
      const object_id = this.id('folder');
      const r = await this.change(ws, account, 'POST', '/folders', { path }, base,
        { object_id, parent_id }, { expect: [200, 404, 409] });
      const got = r.json?.folder?.path;
      this.placed(ws, r, parent_id, got);
      this.named(ws, r, path, got);
      if (r.outcome) this.problemIf(!this.truth.folders(ws.id, got, r.from, r.to).includes(object_id), `${r.op.what} was confirmed but did not publish ${got}`);
    } else if (n < 3) {
      const to = `moved-${this.next++}`;
      const r = await this.change(ws, account, 'POST', '/folders/move', { from: folder.path, to }, base,
        { ...target(folder), parent_id: null }, { expect: [200, 404, 409] });
      if (r.outcome) this.problemIf(r.json.to !== to, `${r.op.what} moved to the wrong folder`);
    } else {
      const r = await this.change(ws, account, 'DELETE', `/folders?path=${q(folder.path)}&recursive=true`, {}, base,
        target(folder), { expect: [200, 404, 409] });
      if (r.outcome) this.problemIf(r.json.path !== folder.path, `${r.op.what} removed the wrong folder`);
    }
  }

  async listWork(ws, account) {
    const changes = new Map(this.workspaces.map((workspace) => [workspace, workspace.changes]));
    const mine = await this.call(account, 'GET', '/workspaces', undefined, { expect: [200] });
    if (mine.outcome) {
      for (const [other, before] of changes) {
        if (other.members.get(account) && other.changes === before && !(other.leaving.get(account) >= mine.from)) this.problemIf(
          !mine.json.workspaces.some((item) => item.id === other.id), `${other.id} is absent from a member's list at ${mine.from}`);
      }
    }
    const folder = this.pick(['', ...this.truth.of(ws.id).folders]);
    const path = this.key(ws, `/docs?recursive=false&folder=${q(folder)}`);
    const r = await this.call(account, 'GET', path, undefined, { ws, expect: [200, 404] });
    if (!r.outcome) return;
    const listed = r.json.docs.map((doc) => doc.path);
    for (const path of listed) this.problemIf(this.truth.versions(ws.id, path, r.from, r.to).every((t) => t === null),
      `${folder} of ${ws.id} lists unpublished ${path} at ${r.from}`);
    if (r.json.has_more) return;
    for (const path of this.truth.files(ws.id)) {
      if (parentPath(path) !== folder || listed.includes(path)) continue;
      this.problemIf(!this.truth.versions(ws.id, path, r.from, r.to).includes(null), `${folder} of ${ws.id} does not list ${path} at ${r.from}`);
    }
  }

  // ---- shares

  async open(share, options) {
    const r = await this.call(undefined, 'GET', `/s/${share.token}.md`, undefined, { raw: true, expect: [200, 404], ...options });
    if (r.outcome === undefined) return r;
    const versions = this.truth.shared(share.ws.id, share.token, r.from, r.to);
    const bytes = r.status === 200 ? r.body.toString() : null;
    this.problemIf(!versions.some((item) => (item?.text ?? null) === bytes),
      `share ${share.token} returned ${r.status} with content inconsistent with its published identity at ${r.from}`);
    return r;
  }

  async shareWork(ws, account) {
    const base = await this.snapshot(ws, account);
    if (!base) return;
    const known = [...this.shares.values()].filter((share) => share.ws === ws), n = this.below(6);
    // An earlier Kozo knew the path alone.
    for (const share of known) share.object_id ??= this.truth.of(ws.id).liveShares.get(share.token)?.id;
    const doc = this.pick([...base.live.values()].filter((item) => item.kind === 'doc'));
    if (!known.length || n < 2) {
      if (!doc) return;
      const r = await this.change(ws, account, 'POST', '/shares', { path: doc.path }, base, { ...target(doc), nonce: this.hexId('share') }, { expect: [200, 404, 409] });
      if (!r.outcome) return;
      const { token, object_id, path } = r.json.share;
      const share = { token, ws, object_id };
      this.problemIf(object_id !== doc.object_id || !this.truth.shared(ws.id, token, r.from, r.to).some((item) => item?.id === object_id && item.path === path),
        `${r.op.what} did not publish a link to its stable target`);
      this.shares.set(token, share);
      await this.open(share);
    } else {
      const share = this.pick(known);
      const item = base.entries.find((item) => item.object_id === share.object_id && item.deleted_at === null);
      if (n < 5 || !item || share.revoked) return void await this.open(share);
      const r = await this.change(ws, account, 'DELETE', `/shares/${share.token}`, {}, base, target(item), { expect: [200, 404, 409] });
      if (!r.outcome) return;
      share.revoked = true;
      this.problemIf(this.truth.of(ws.id).liveShares.has(share.token), `${r.op.what} confirmed revocation but the share is still published`);
      await this.open(share);
    }
  }

  // ---- files and events

  async assetWork(ws, account, large = false) {
    const [hash, body] = ws.assets.size && this.below(2) ? this.pick([...ws.assets]) : [];
    if (hash) {
      const at = this.below(body.length), end = Math.min(body.length - 1, at + this.below(4000));
      const range = this.below(2) ? { Range: `bytes=${at}-${end}` } : {};
      const expected = range.Range ? 206 : 200;
      const r = await this.call(account, 'GET', this.key(ws, `/assets/${hash}`), undefined, { ws, headers: range, expect: [expected, 404] });
      if (r.outcome === undefined || r.json?.message === 'no such workspace') return;
      const want = range.Range ? body.subarray(at, end + 1) : body;
      this.problemIf(r.status !== expected || !r.body.equals(want), `the file ${hash} was answered ${r.status} at ${r.from}, with ${r.body.length} bytes`);
      return;
    }

    const size = large || (this.world.large && this.below(4) === 0) ? 5_300_000 + this.below(500_000) : 5000 + this.below(100_000);
    const picture = png(size, this.next++);
    const base = await this.snapshot(ws, account);
    if (!base) return;
    const upload_id = this.hexId('asset'), digest = sha(picture), options = { ws, expect: [200, 404, 409] };
    const stage = this.key(ws, `/stages/${upload_id}`);
    const plan = { upload_id, kind: 'asset', size, sha256: digest, members_rev: base.members_rev };
    const start = await this.sure(account, 'POST', this.key(ws, '/stages'), plan, options);
    if (!start.outcome) return;
    const partSize = start.json.part_bytes;
    if (!Number.isSafeInteger(partSize) || partSize < 1) throw Error('invalid upload part size');
    for (let offset = 0; offset < size; offset += partSize) {
      const chunk = picture.subarray(offset, offset + partSize);
      const part = await this.sure(account, 'PUT', `${stage}/parts/${offset}`, chunk,
        { ...options, headers: { 'Content-Type': 'application/octet-stream' } });
      if (!part.outcome) return;
      this.problemIf(part.json.next_offset !== offset + chunk.length, `stage ${upload_id} advanced past the sent bytes`);
    }
    const seal = await this.sure(account, 'POST', `${stage}/seal`, {}, options);
    if (!seal.outcome) return;
    const operations = [[this.id('op'), [], ['asset.publish', upload_id, digest, 'png', null, [base.members_rev, 0]]]];
    const batch = { replica_id: this.id('replica'), batch_id: 1, consumed: 0, cursor: base.cursor, digest: sha(JSON.stringify(operations)), operations };
    const path = this.key(ws, '/sync/push');
    const push = await this.sure(account, 'POST', path, batch, options);
    if (!push.outcome) return;
    if (push.json.status === 'rejected') {
      this.problemIf(this.truth.of(ws.id).commit.members_rev === base.members_rev, `unchanged audience rejected an asset: ${push.body}`);
      return;
    }
    this.problemIf(push.json.status !== 'committed', `an asset batch was answered ${push.body}`);
    if (push.json.status !== 'committed') return;
    const receipt = push.json.receipt;
    const durable = this.truth.receipt(ws.id, account.userId, `${batch.replica_id}/${batch.batch_id}`);
    this.problemIf(durable?.decision.status !== 'committed' || !sameCursor(durable.cursor, receipt.cursor)
      || receipt.digest !== batch.digest || !this.truth.hasCursor(ws.id, receipt.cursor, 0, push.to) || !this.truth.of(ws.id).assets.has(digest),
      `asset ${digest} was acknowledged without its published bytes and receipt`);
    const query = { replica_id: batch.replica_id, batch_id: batch.batch_id, digest: batch.digest, cursor: base.cursor };
    const status = await this.sure(account, 'POST', this.key(ws, '/sync/status'), query, options);
    if (status.outcome) this.problemIf(status.json.status !== 'committed' || status.json.receipt?.digest !== batch.digest
      || !sameCursor(status.json.receipt.cursor, receipt.cursor), `asset ${digest} receipt changed after publication`);
    ws.assets.set(digest, picture);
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
    const required = ['absent:200', 'absent:412', 'matching:200', 'matching:412', 'read'];
    const probes = [...this.world.store.probes.values()];
    for (const { ip } of this.world.replicas) this.problemIf(
      !probes.some((probe) => probe.by === ip && required.every((step) => probe.steps.has(step))),
      `${ip} started without verifying conditional S3 publication`);
    for (const old of this.old()) await this.verifyOld(old);
    for (const ws of this.workspaces) if (ws.old) await this.oldInvite(ws);
    for (const ws of this.workspaces) await this.live(ws);
    for (const { line, ws, what } of this.added) {
      this.problemIf(!this.truth.gone.has(line) && !this.truth.of(ws.id).places.has(line), `${what} was confirmed but ${line} is missing`);
    }
    for (const { line, what } of this.refused) {
      const first = this.truth.ever.get(line);
      this.problemIf(first, `${what} was refused but ${line} was published in ${first?.path} at ${first?.at}`);
    }
    for (const ws of this.workspaces) if (this.world.redis) await this.verifyIndex(ws);
    await Promise.all(this.world.replicas.map(async ({ ip }) => {
      for (const ws of this.workspaces) await this.verifyWorkspace(ws, ip);
      for (const account of this.accounts) {
        const { json } = await this.call(account, 'GET', '/tokens', undefined, { ip, expect: [200] });
        for (const id of account.kept) this.problemIf(!json?.tokens?.some((t) => t.id === id), `token ${id} is not in the list of ${account.id} at ${ip}`);
        const { json: mine } = await this.call(account, 'GET', '/workspaces', undefined, { ip, expect: [200] });
        for (const ws of this.workspaces) {
          const expected = Boolean(ws.members.get(account));
          const published = this.truth.of(ws.id).commit.workspace.members.some((member) => member.user_id === account.userId);
          this.problemIf(expected !== published, `workspace membership of ${account.id} in ${ws.id} differs from the confirmed changes`);
          this.problemIf(mine?.workspaces?.some((item) => item.id === ws.id) !== published,
            `the list of ${account.id} at ${ip} is wrong about ${ws.id}`);
        }
      }
    }));
  }

  async verifyIndex(ws) {
    const path = this.key(ws, '/search?q=paper');
    const index = this.world.redis, state = this.truth.of(ws.id);
    const cursorKey = `kozo:idx:v1:${ws.id}:sync_cursor`;
    const readCursor = () => JSON.parse(index.get(cursorKey) ?? 'null')?.cursor;
    const deadline = this.now + 370_000; // 300 s abandoned lock, plus the 60 s retry cooldown.
    do {
      await this.call(ws.owner, 'GET', path, undefined,
        { ws, expect: [200], unavailable: ['index_building', 'search_unavailable'] });
      if (sameCursor(readCursor(), state.commit.cursor)) break;
      await this.sleep(5000);
    } while (this.now < deadline);
    this.problemIf(!sameCursor(readCursor(), state.commit.cursor), `Redis index for ${ws.id} did not catch up`);
    const paths = this.truth.files(ws.id), folders = [...state.folders];
    const utf8 = (bytes) => Buffer.from(bytes, 'latin1').toString('utf8');
    const latin1 = (text) => Buffer.from(text, 'utf8').toString('latin1');
    const prefix = `kozo:idx:v1:${ws.id}:`;
    const docPrefix = `kozo:idx:v1:doc:${ws.id}:`;
    const same = (a, b) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());
    this.problemIf(!same([...(index.get(`${prefix}all:docs`) ?? [])].map(utf8), paths) || !same([...(index.get(`${prefix}all:dirs`) ?? [])].map(utf8), folders),
      `Redis index for ${ws.id} does not equal the published directory`);
    this.problemIf(!same([...index.keys.keys()].filter((key) => key.startsWith(docPrefix)).map((key) => utf8(key.slice(docPrefix.length))), paths),
      `Redis hashes for ${ws.id} contain missing or stale paths`);
    for (const path of paths) {
      const row = index.get(docPrefix + latin1(path));
      const body = Buffer.from(state.current.get(path).text);
      let end = Math.min(body.length, REDIS_SNIPPET_BYTES);
      while (end < body.length && (body[end] & 0xc0) === 0x80) end--;
      this.problemIf(row?.get('ws') !== ws.id || row?.get('path') !== latin1(path)
        || row?.get('snippet_src') !== body.subarray(0, end).toString('latin1'),
      `Redis indexed the wrong workspace, path or Markdown snippet for ${path} of ${ws.id}`);
    }
  }

  /** A lost conditional write response must be established by the same key.
   * A listener wakes and pulls the published commit from its own replica. */
  async live(ws) {
    const { replicas } = this.world, heard = replicas.map(() => []);
    const first = replicas[0].ip, second = replicas[1].ip;
    const at = { expect: [200] };
    if (!ws.assets.size) await this.assetWork(ws, ws.owner, this.world.large && ws.n === 0);
    this.world.trace?.(`linear memory bytes after staging an original in ${ws.id}: ${memoryOf(replicas)}`);
    const [hash, asset] = [...ws.assets][0] ?? [];
    if (!hash) throw Error(`workspace ${ws.id} has no published staged original`);
    const base = await this.snapshot(ws, ws.owner, at);
    if (!base) return;
    const closes = replicas.map(({ ip }, i) => this.listen(ws, ws.owner, ip, heard[i]));
    await this.sleep(2000);
    const line = this.line(), text = `# Last\n\n${'Paper and ink. '.repeat(3500)}\n\n![](assets/${hash.slice(0, 2)}/${hash}.png)\n\n${line}\nend\n`;
    const object_id = this.id('last-doc');
    const path = `${object_id}.md`;
    this.world.loseHeadReply = `/store/kozo/workspaces/${ws.id}/.kozo/sync/`;
    const r = await this.change(ws, ws.owner, 'PUT', '/doc', { path, content: text }, base, { object_id, parent_id: null }, { ...at, ip: first });
    this.wrote(ws, r, line, path, text, r.json?.doc?.content);
    this.problemIf(this.world.loseHeadReply !== undefined, `the selected head response for ${ws.id} was not lost`);
    this.world.loseHeadReply = undefined;
    await this.sleep(10_000);
    for (const close of closes) close();
    if (!r.outcome) return;

    const published = await this.snapshot(ws, ws.owner, at);
    const { seq: after, epoch, commit_id } = base.cursor;
    for (const [i, { ip }] of replicas.entries()) {
      if (ip === r.ip || this.world.redis) this.problemIf(
        !heard[i].some((e) => e.name === 'workspace.changed' && e.reason === 'sync'),
        `nobody heard at ${ip} of the publication by ${r.ip} at ${r.from}`);
      const pulled = await this.call(ws.owner, 'POST', this.key(ws, '/sync/pull'),
        { epoch, after, commit_id, through: published.cursor }, { ws, ip, ...at });
      const commits = pulled.json?.commits ?? [];
      this.problemIf(pulled.json?.status !== 'ok' || pulled.json.next_page_token || !sameCursor(pulled.json.cursor, published.cursor)
        || commits.length !== 1 || commits[0].parent_commit_id !== commit_id
        || !commits[0].changes.some((item) => item.object_id === object_id && item.body?.sha256 === sha(text)),
      `a pull from ${ip} did not return exactly the new commit and body for ${ws.id}`);
    }

    const doc = published.live.get(path);
    const shared = await this.change(ws, ws.owner, 'POST', '/shares', { path }, published,
      { ...target(doc), nonce: this.hexId('share') }, { ...at, ip: first });
    if (!shared.outcome) return;
    const share = { token: shared.json.share.token, ws, object_id };
    this.shares.set(share.token, share);
    const folder = this.id('folder'), folderId = this.id('dir');
    const folderBase = await this.snapshot(ws, ws.owner, at);
    await this.change(ws, ws.owner, 'POST', '/folders', { path: folder }, folderBase,
      { object_id: folderId, parent_id: null }, { ...at, ip: second });
    const beforeMove = await this.snapshot(ws, ws.owner, at);
    const to = `${folder}/${object_id}-moved.md`;
    await this.change(ws, ws.owner, 'POST', '/doc/move', { from: path, to }, beforeMove,
      { ...target(beforeMove.live.get(path)), parent_id: folderId }, { ...at, ip: second });
    // Reuse the original path with different bytes. The public link must
    // continue showing its own object after the move on the other replica.
    const afterMove = await this.snapshot(ws, ws.owner, at);
    const replacement = this.line(), bytes = `# Replacement\n\n${replacement}\nend\n`;
    const replaced = await this.change(ws, ws.owner, 'PUT', '/doc', { path, content: bytes }, afterMove,
      { object_id: this.id('replacement'), parent_id: null }, { ...at, ip: first });
    this.wrote(ws, replaced, replacement, path, bytes, replaced.json?.doc?.content);
    const publicRead = await this.open(share, { ip: first, expect: [200] });
    this.problemIf(publicRead.body.toString() !== text, `share ${share.token} no longer follows ${object_id} after path reuse`);
    const original = `/s/${share.token}/assets/${hash}.png`;
    this.world.trace?.(`linear memory bytes before downloading ${asset.length} public asset bytes in ${ws.id}: ${memoryOf(replicas)}`);
    const sharedAsset = await this.call(undefined, 'GET', original, undefined, { raw: true, ip: first, expect: [200] });
    this.problemIf(!sharedAsset.body.equals(asset), `share ${share.token} returned altered or missing original bytes`);
    const beforeRevoke = await this.snapshot(ws, ws.owner, at);
    const revoked = await this.change(ws, ws.owner, 'DELETE', `/shares/${share.token}`, {}, beforeRevoke,
      target(beforeRevoke.live.get(to)), { ...at, ip: second });
    if (revoked.outcome) {
      share.revoked = true;
      await this.open(share, { ip: first, expect: [404] });
      await this.call(undefined, 'GET', original, undefined, { raw: true, ip: first, expect: [404] });
    }
    const frozen = await this.snapshot(ws, ws.owner, at);
    const candidate = frozen.live.get(path);
    const write = async (ip) => {
      const line = this.line(), content = bytes.replace(/end\n$/, `${line}\nend\n`);
      const result = await this.change(ws, ws.owner, 'PUT', '/doc', { path, content }, frozen,
        target(candidate), { ip, expect: [200, 409] });
      this.wrote(ws, result, line, result.json?.doc?.path, content, result.json?.doc?.content);
      return result.status;
    };
    const outcomes = (await Promise.all([write(first), write(second)])).sort();
    this.problemIf(outcomes[0] !== 200 || outcomes[1] !== 409,
      `a two-replica write to ${candidate.object_id} revision ${candidate.content_rev} returned ${outcomes}`);
  }

  async verifyWorkspace(ws, ip) {
    const { truth } = this, { owner } = ws, at = { ws, ip, expect: [200] };
    const stored = truth.of(ws.id), paths = truth.files(ws.id);
    const same = (a, b) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());
    const pages = async (path) => {
      const visited = new Set(), pages = [];
      let cursor;
      do {
        const suffix = cursor ? `&cursor=${q(cursor)}` : '';
        const { json } = await this.call(owner, 'GET', this.key(ws, path + suffix), undefined, at);
        if (!json) break;
        pages.push(json);
        cursor = json.next_cursor;
        if (cursor && visited.has(cursor)) throw Error(`repeated cursor for ${path} of ${ws.id}`);
        visited.add(cursor);
      } while (cursor);
      return pages;
    };
    const folders = new Set(), listed = new Map();
    const walk = async (folder) => {
      for (const page of await pages(`/docs?recursive=false&detail=true&limit=100&folder=${q(folder)}`)) {
        for (const doc of page.docs) {
          if (listed.has(doc.path)) throw Error(`repeated document ${doc.path} of ${ws.id}`);
          listed.set(doc.path, doc);
        }
        for (const child of page.folders) {
          if (folders.has(child.path)) throw Error(`repeated directory ${child.path} of ${ws.id}`);
          folders.add(child.path);
          await walk(child.path);
        }
      }
    };
    await walk('');
    this.problemIf(!same(listed.keys(), paths), `${ws.id} lists ${[...listed.keys()]} at ${ip}, not ${paths}`);
    this.problemIf(!same(folders, stored.folders), `${ws.id} lists the folders ${[...folders]} at ${ip}, not ${[...stored.folders]}`);
    const trash = (await pages('/trash?limit=100')).flatMap((page) => page.trash);
    const trashFacts = (item) => JSON.stringify([item.name, item.original_path, item.size]);
    this.problemIf(!same(trash.map(trashFacts), [...stored.trash.values()].map(trashFacts)),
      `the trash of ${ws.id} at ${ip} differs from storage`);
    for (const path of paths) {
      const doc = await this.read(ws, owner, path, at);
      const facts = (item) => [item.path, item.title, item.size, item.tags, item.updated_at];
      const summary = listed.get(path);
      this.problemIf(!doc || !summary || JSON.stringify(facts(summary)) !== JSON.stringify(facts(doc)),
        `the published list and document read disagree for ${path} of ${ws.id} at ${ip}`);
      if (!doc || !this.world.redis || ip !== this.world.replicas[0].ip) continue;
      const key = Buffer.from(`kozo:idx:v1:doc:${ws.id}:${path}`).toString('latin1');
      const row = this.world.redis.get(key);
      this.problemIf(row?.get('title') !== Buffer.from(doc.title).toString('latin1'),
        `Redis indexed the wrong title for ${path} of ${ws.id}`);
    }
    const snapshot = await this.snapshot(ws, owner, at);
    const documents = snapshot?.entries.filter((item) => item.kind === 'doc') ?? [];
    this.problemIf(!same(documents.map((item) => item.object_id), stored.docs.keys()), `snapshot of ${ws.id} at ${ip} has different document identities`);
    this.problemIf(!same(snapshot?.entries.filter((item) => item.kind === 'folder' && item.deleted_at === null).map((item) => item.path) ?? [], stored.folders),
      `snapshot of ${ws.id} at ${ip} has different folders`);
    for (const item of documents) {
      const expected = stored.docs.get(item.object_id);
      this.problemIf(!expected || (item.deleted_at === null ? item.path : null) !== expected.path || item.generation !== expected.generation
        || (await this.pinnedBody(ws, owner, item, at)) !== expected.text, `snapshot body or identity differs for ${item.object_id} at ${ip}`);
    }
    const assets = (await pages('/assets?limit=100')).flatMap((page) => page.assets);
    this.problemIf(!same(assets.map((item) => item.hash), stored.assets.keys()), `asset listing in ${ws.id} at ${ip} differs from storage`);
    for (const [hash, asset] of stored.assets) {
      const r = await this.call(owner, 'GET', this.key(ws, `/assets/${hash}`), undefined, at);
      this.problemIf(r.body.length !== asset.size || sha(r.body) !== hash || (ws.assets.has(hash) && !r.body.equals(ws.assets.get(hash))),
        `the original asset ${hash} does not match at ${ip}`);
    }
    const shares = (await pages('/shares?limit=100')).flatMap((page) => page.shares);
    this.problemIf(!same(shares.map((share) => share.token), stored.liveShares.keys()), `share listing in ${ws.id} at ${ip} differs from storage`);
    for (const share of shares) {
      const expected = stored.liveShares.get(share.token);
      this.problemIf(share.path !== expected?.path || share.object_id !== expected?.id, `share ${share.token} has the wrong path or object at ${ip}`);
    }
    for (const share of this.shares.values()) if (share.ws === ws) {
      this.problemIf(share.revoked && stored.liveShares.has(share.token), `revoked share ${share.token} returned to storage`);
      await this.open(share, { ip });
    }
  }
}

const memoryOf = (replicas) => replicas.map(({ ip, node }) => `${ip}=${node?.wasm?.memory.buffer.byteLength ?? 'stopped'}`).join(' ');
const outputOf = (r) => r.node.output.split('\n').filter(Boolean).map((line) => `${r.ip} ${line}\n`).join('');

export async function simulate(module, seed, { faults = FAULTS, deadline = Infinity } = {}) {
  const network = new Network({ seed, maxDelay: 3 });
  const size = { replicas: 2 + network.below(2), users: 1 + network.below(6), accounts: 1 + network.below(4), workspaces: 1 + network.below(2), pause: [300, 1500, 4000][network.below(3)] };
  const sticky = network.below(2) === 0, redis = network.below(3) > 0;
  if (network.below(2)) faults = faults.filter(() => network.below(2));
  // Which way Kozo publishes, and whether an earlier Kozo left the bucket.
  const publication = network.below(3) ? 'head' : 'append', legacy = network.below(2) === 0;
  if (legacy) size.workspaces = network.below(2);
  if (!redis) faults = faults.filter((f) => f !== 'redis' && f !== 'lag');
  const together = network.below(4) === 0;
  const lines = [];
  const world = { network, sticky, publication, problems: [], count: {}, replicas: [], brokenUntil: 0, outageUntil: 0, large: network.below(4) === 0,
    log: (text) => { lines.push(`${network.now} ${text}`); if (process.env.LOG === '2') console.log(lines.at(-1)); },
    // Retries and new connections need a moment after the last fault.
    calmAt: () => world.brokenUntil + 45_000 };
  if (process.env.LOG === '3') world.trace = world.log;
  let end = START_MS + ACTIVE_MS, scheduledFault = false;
  const lastFault = () => end - QUIET_MS;
  const broken = (ms) => { world.brokenUntil = Math.max(world.brokenUntil, network.now + ms); };
  const trouble = (kind, odds) => () => {
    if (!faults.includes(kind) || network.now < START_MS || network.now > lastFault() || network.below(odds)) return undefined;
    const how = ['503', 'lost', 'cut', 'slow'][network.below(4)];
    broken(how === 'slow' ? 40_000 : 0);
    return how;
  };
  const storeTrouble = trouble('store', 60);
  world.trouble = ({ method, url, head }) => {
    if (world.loseHeadReply && method === 'PUT' && /^if-(none-)?match:/im.test(head) &&
        new URL(url, 'http://store').pathname.startsWith(world.loseHeadReply) && /\/(head|slots\/\d+)$/.test(url)) {
      world.log(`lose the response to the publication ${url}`);
      world.loseHeadReply = undefined;
      broken(0);
      return 'lost';
    }
    return network.now < world.outageUntil ? '503' : storeTrouble();
  };
  world.truth = new Truth(world);
  world.store = objectStore(world);
  index.depth = 0;
  if (legacy) world.legacy = new Legacy(world, { accounts: 1 + network.below(size.accounts), big: network.below(4) === 0, disturbed: network.below(3) === 0 });
  const hub = gitHub(world, { trouble: trouble('hub', 6) });
  if (redis) world.redis = new Redis(world);
  const env = { ...(redis && { KOZO_REDIS_URL: 'redis://10.0.0.201:6379', KOZO_REDIS_RECONCILE_SECONDS: '60' }), ...(publication === 'append' && { KOZO_S3_PUBLICATION: publication }) };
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

  const scheduleFault = (ms) => {
    scheduledFault = true;
    network.after(ms, fault);
  };
  const fault = () => {
    scheduledFault = false;
    if (network.now > lastFault()) return;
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
    scheduleFault(1000 + network.below(25_000));
  };
  scheduleFault(START_MS + 5000);

  const users = new Users(world);
  users.pause = size.pause;
  let verified = false, leftOut = false;
  const main = async () => {
    await users.sleep(START_MS - 5000);
    await users.setUp(size);
    world.trace?.(`linear memory bytes after setup: ${memoryOf(world.replicas)}`);
    // Setup can outlast a client timeout during a fault. Give the workload
    // its full active period after the accounts and workspaces are ready.
    end = network.now + ACTIVE_MS;
    if (!scheduledFault) scheduleFault(5000);
    await Promise.all(Array.from({ length: size.users }, () => users.work(end)));
    world.trace?.(`linear memory bytes after workload: ${memoryOf(world.replicas)}`);
    await users.sleep(Math.max(0, world.calmAt() - network.now) + 1000);
    await users.verify();
    verified = true;
  };
  main().catch((error) => { world.problems.push(`model: ${error.stack}`); verified = true; });
  try {
    await network.runWith({ settle: () => new Promise((done) => setImmediate(done)), budget: 20_000n,
      until: () => verified || (leftOut = Date.now() > deadline) || network.now > end + 3_600_000 || (process.env.STOP && network.now > Number(process.env.STOP)) });
    if (!verified && !leftOut) world.problems.push('the run does not end');
  } catch (error) {
    world.problems.unshift(`${error.stack.slice(0, 1500)}
    virtual time ${network.now}; linear memory bytes: ${memoryOf(world.replicas)}`);
  }
  for (const r of world.replicas) if (r.node) output += outputOf(r);
  const crash = /CRASH REPORT|crashed|\b(?:badmatch|function_clause|let_assert|case_clause|undef)\b/.exec(output);
  if (crash) world.problems.push(`the output has a crash: ${output.slice(Math.max(0, crash.index - 300), crash.index + 900)}`);
  const hash = sha(`${network.now} ${network.sequence} ${lines.join('\n')} ${output}`).slice(0, 12);
  const old = [...world.legacy?.workspaces.values() ?? []];
  const converted = old.length ? ` ${old.filter((ws) => ws.activeAt).length} of ${old.length} converted (${old.reduce((n, ws) => n + ws.docs.size, 0)} documents, ${old.reduce((n, ws) => n + ws.replaced, 0)} started anew)` : '';
  const stats = `${size.replicas} replicas${sticky ? ' sticky' : ''}${redis ? ' redis' : ''} ${publication} ${size.users} users ${size.accounts} accounts ${size.workspaces} workspaces${converted} ${size.pause} ms ${faults.join(',') || 'no faults'}: ` +
    `${users.added.length} lines ${world.truth.gone.size} gone ${users.shares.size} shares ${world.store.objects.size} objects ${world.store.uploads.size} open uploads ${[...world.truth.workspaces.values()].reduce((n, ws) => n + ws.receipts.size, 0)} durable receipts index depth ${index.depth} ${Object.entries(world.count).map(([s, n]) => `${s}x${n}`).join(' ')}`;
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
