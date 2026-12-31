// Redis as Kozo uses it: the commands of `kozo/index` and `kozo/events/relay`. It has no full-text search. Kozo's Lua
// scripts are known by their first line, which has their version. Texts are bytes, one in each character.
import { EPOCH } from './world.mjs';
import { Service } from './sim_net.mjs';

const OK = { simple: 'OK' };
const fail = (text) => ({ error: text });

function encode(reply) {
  if (reply === null) return '$-1\r\n';
  if (typeof reply === 'number') return `:${reply}\r\n`;
  if (typeof reply === 'string') return `$${reply.length}\r\n${reply}\r\n`;
  if (Array.isArray(reply)) return `*${reply.length}\r\n${reply.map(encode).join('')}`;
  return reply.error ? `-${reply.error}\r\n` : `+${reply.simple}\r\n`;
}

/** The arguments of the first command in `text` and where the next one starts; undefined while it is not all there. */
function decode(text) {
  const line = (at) => {
    const end = text.indexOf('\r\n', at);
    return end < 0 ? undefined : { value: Number(text.slice(at + 1, end)), next: end + 2 };
  };
  const count = line(0);
  if (!count) return undefined;
  const args = [];
  let at = count.next;
  for (let i = 0; i < count.value; ++i) {
    const size = line(at);
    if (!size || text.length < size.next + size.value + 2) return undefined;
    args.push(text.slice(size.next, size.next + size.value));
    at = size.next + size.value + 2;
  }
  return { args, next: at };
}

export class Redis {
  constructor(world) {
    this.world = world;
    this.keys = new Map(); // the value: a string, or a Map, Set or array
    this.expiry = new Map();
    this.waiting = new Set(); // blocked reads of the stream
    this.last = [0, 0];
    this.service = new Service(world.network, { ip: '10.0.0.201', port: 6379, accept: (write, close) => this.connect(write, close) });
  }

  get now() { return this.world.network.now; }

  flush() {
    this.keys.clear();
    this.expiry.clear();
  }

  connect(write, close) {
    let input = '', busy = false, gone = false, wait;
    const reply = (value) => write(Buffer.from(encode(value), 'latin1'));
    const next = () => {
      if (busy || gone) return;
      const got = decode(input);
      if (!got) return;
      input = input.slice(got.next);
      busy = true;
      this.world.network.after(this.world.network.below(3), () => {
        const done = (value) => { busy = false; wait = undefined; if (!gone) { reply(value); next(); } };
        if (gone) return;
        if (got.args[0].toUpperCase() === 'XREAD') { wait = this.xread(got.args, done); return; }
        done(this.run(got.args));
      });
    };
    return { closed: () => { gone = true; this.waiting.delete(wait); }, data: (chunk) => { input += chunk.toString('latin1'); next(); } };
  }

  get(key) {
    if (this.expiry.get(key) <= this.now) this.del(key);
    return this.keys.get(key);
  }

  of(key, Kind) {
    let value = this.get(key);
    if (!value) this.keys.set(key, value = new Kind());
    return value;
  }

  del(key) {
    this.expiry.delete(key);
    return Number(this.keys.delete(key));
  }

  /** Takes a member out of a set or a sorted set, which is gone when it is empty. */
  take(key, member) {
    const set = this.get(key);
    const was = Number(Boolean(set?.delete(member)));
    if (set && !set.size) this.del(key);
    return was;
  }

  run([name, ...a]) {
    switch (name.toUpperCase()) {
      case 'GET': return this.get(a[0]) ?? null;
      case 'SET': {
        const options = a.slice(2).map((x) => x.toUpperCase());
        if (options.includes('NX') && this.get(a[0]) !== undefined) return null;
        this.del(a[0]);
        this.keys.set(a[0], a[1]);
        const ex = options.indexOf('EX');
        if (ex >= 0) this.expiry.set(a[0], this.now + Number(a[ex + 3]) * 1000);
        return OK;
      }
      case 'DEL': return a.reduce((n, key) => n + (this.get(key) === undefined ? 0 : this.del(key)), 0);
      case 'HSET': { const hash = this.of(a[0], Map); for (let i = 1; i < a.length; i += 2) hash.set(a[i], a[i + 1]); return (a.length - 1) / 2; }
      case 'HMGET': return a.slice(1).map((field) => this.get(a[0])?.get(field) ?? null);
      case 'SADD': case 'ZADD': {
        // Every score is 0: a sorted set is a set in order.
        const set = this.of(a[0], Set), members = name.toUpperCase() === 'SADD' ? a.slice(1) : a.slice(1).filter((_, i) => i % 2);
        return members.reduce((n, m) => n + (set.has(m) ? 0 : (set.add(m), 1)), 0);
      }
      case 'SREM': case 'ZREM': return a.slice(1).reduce((n, m) => n + this.take(a[0], m), 0);
      case 'SMEMBERS': return [...this.get(a[0]) ?? []];
      case 'ZCARD': return this.get(a[0])?.size ?? 0;
      case 'ZRANGEBYLEX': {
        const above = (m, [kind, ...rest]) => kind === '-' || (kind === '[' ? m >= rest.join('') : m > rest.join(''));
        const below = (m, [kind, ...rest]) => kind === '+' || (kind === '[' ? m <= rest.join('') : m < rest.join(''));
        const found = [...this.get(a[0]) ?? []].sort((x, y) => (x < y ? -1 : 1)).filter((m) => above(m, a[1]) && below(m, a[2]));
        return a[3] ? found.slice(Number(a[4]), Number(a[4]) + Number(a[5])) : found;
      }
      case 'XADD': {
        const fields = a.slice(a.indexOf('*') + 1), wall = EPOCH + this.now;
        this.last = this.last[0] >= wall ? [this.last[0], this.last[1] + 1] : [wall, 0];
        this.of(a[0], Array).push({ id: this.last, fields });
        for (const read of [...this.waiting]) read();
        return this.last.join('-');
      }
      case 'XREVRANGE': return (this.get(a[0]) ?? []).slice(-1).map((e) => [e.id.join('-'), e.fields]);
      case 'CLIENT': return OK;
      case 'EVAL': return this.script(a[0].split('\n')[0], a.slice(2, 2 + Number(a[1])), a.slice(2 + Number(a[1])));
      case 'SEARCH.CREATE': case 'SEARCH.QUERY': case 'FT.CREATE': case 'FT.SEARCH': return fail(`ERR unknown command '${name}', with args beginning with: `);
      default:
        this.world.problems.push(`Redis does not know ${name}`);
        return fail(`ERR unknown command '${name}'`);
    }
  }

  xread(args, done) {
    const upper = args.map((x) => x.toUpperCase()), at = upper.indexOf('STREAMS');
    const key = args[at + 1], [ms, n] = args[at + 2].split('-').map(Number), count = Number(args[upper.indexOf('COUNT') + 1]);
    const found = () => (this.get(key) ?? []).filter(({ id }) => id[0] > ms || (id[0] === ms && id[1] > n)).slice(0, count);
    const read = () => {
      const entries = found();
      if (!entries.length) return;
      finish([[key, entries.map((e) => [e.id.join('-'), e.fields])]]);
    };
    const finish = (value) => { if (this.waiting.delete(read)) { forget(); done(value); } };
    this.waiting.add(read);
    const forget = this.world.network.after(Number(args[upper.indexOf('BLOCK') + 1]), () => finish(null));
    read();
    return read;
  }

  /** What Kozo's scripts do, in one step each. */
  script(name, keys, args) {
    switch (name) {
      case '-- kozo:sync-index v1': {
        if (this.get(keys[0]) !== args[0]) return 0;
        this.expiry.set(keys[0], this.now + Number(args[1]) * 1000);
        const commands = JSON.parse(Buffer.from(args[2], 'latin1').toString('utf8'));
        for (const decoded of commands) {
          const command = decoded.map((field) => Buffer.from(field, 'utf8').toString('latin1'));
          const result = this.run(command);
          if (result?.error) return result;
        }
        return 1;
      }
      case '-- kozo:unlock v1': return this.get(keys[0]) === args[0] ? this.del(keys[0]) : 0;
      case '-- kozo:renew v1':
        if (this.get(keys[0]) !== args[0]) return 0;
        this.expiry.set(keys[0], this.now + Number(args[1]) * 1000);
        return 1;
      default:
        this.world.problems.push(`Redis does not know the script ${name}`);
        return fail('ERR unknown script');
    }
  }
}
