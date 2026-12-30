// A network in memory for reactors in one JavaScript process: the socket imports of
// docs/wasm-host-contract.md over TCP connections and datagrams that a seeded generator delays
// and splits. Time is virtual and nothing else is random, so a seed repeats its run.
import { strict as assert } from 'node:assert';

// What a run keeps, the objects of the store among it, is small, and a slice of a shared pool keeps all of the pool.
Buffer.poolSize = 0;

const EADDRINUSE = -3, EADDRNOTAVAIL = -4, EAGAIN = -6, EBADF = -8,
  ECONNREFUSED = -14, ECONNRESET = -15, EINPROGRESS = -26, EINVAL = -28, EISCONN = -30,
  ENOTCONN = -53, EPIPE = -64;
const STREAM = 1;
const READABLE = 1, WRITABLE = 2;
const WINDOW = 65_536; // bytes in flight or unread, for each direction of a connection
const MORE_WORK = 0, WAIT_TIMER = 1, IDLE = 2, EXITED = 3;

/** SplitMix64. */
function generator(seed) {
  const mask = (1n << 64n) - 1n;
  let state = BigInt(seed) & mask;
  return () => {
    state = (state + 0x9e3779b97f4a7c15n) & mask;
    let z = state;
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & mask;
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & mask;
    return z ^ (z >> 31n);
  };
}

const unspecified = (ip) => Buffer.from(ip, 'hex').every((byte) => byte === 0);
const loopback = (ip) => (ip.length === 8 ? ip.startsWith('7f') : ip === `${'0'.repeat(31)}1`);

export class Network {
  /** `maxDelay`: a segment takes 0 to that many ms. `split`: segments of random length. */
  constructor({ seed = 1, maxDelay = 0, split = false } = {}) {
    this.random = generator(seed);
    this.maxDelay = maxDelay;
    this.split = split;
    this.now = 1000;
    this.events = [];
    this.sequence = 0;
    this.nodes = [];
    this.services = [];
    this.cuts = new Set();
    this.held = [];
    /** Bytes per ms of a connection between two machines. */
    this.rate = () => Infinity;
  }

  isCut(a, b) {
    return this.cuts.has(a.ips[0] + b.ips[0]);
  }

  /** What two machines send each other waits, as TCP repeats it, until the cut ends. */
  cut(a, b, on) {
    for (const pair of [a.ips[0] + b.ips[0], b.ips[0] + a.ips[0]]) this.cuts[on ? 'add' : 'delete'](pair);
    if (on) return;
    const { held } = this;
    this.held = [];
    // A machine that is dead repeats nothing.
    for (const { a: from, b: to, run } of held) if (from.exitCode === undefined) this.pass(from, to, run);
  }

  pass(a, b, run) {
    if (b && this.isCut(a, b)) this.held.push({ a, b, run });
    else run();
  }

  below(n) {
    return Number(this.random() % BigInt(n));
  }

  /** Returns a function that forgets `run`, for what need not stay in memory until then. */
  after(delay, run) {
    const event = { at: this.now + delay, order: ++this.sequence, run };
    const at = this.events.findIndex((e) => e.at > event.at);
    this.events.splice(at < 0 ? this.events.length : at, 0, event);
    return () => { event.run = () => {}; };
  }

  /** Runs after what was sent before on the same direction, as TCP delivers in order. */
  inOrder(from, run, bytes = 0, to = from.peer?.node) {
    const at = Math.max(this.now + this.below(this.maxDelay + 1), from.lastArrival) +
      (bytes && to ? bytes / this.rate(from.node, to) : 0);
    from.lastArrival = at;
    this.after(Math.ceil(at) - this.now, () => this.pass(from.node, to, run));
  }

  /** The node or service that has `ip`, seen from `node`. */
  route(node, ip, port) {
    const service = this.services.find((s) => s.port === port && (loopback(ip) || s.ips.includes(ip)));
    if (service) return service;
    if (loopback(ip) || unspecified(ip)) return node;
    return this.nodes.find((other) => other.ips.includes(ip));
  }

  /** As `run`, with a service outside this process: `settle` lets it finish what it was asked. */
  async runWith({ settle, budget = 4000n, maxSteps = 100_000_000, until } = {}) {
    for (let steps = 0, moved = Date.now(); ; ) {
      assert(Date.now() - moved < 600_000, `the time stands still at ${this.now} ms`);
      while (this.events[0]?.at <= this.now) this.events.shift().run();
      for (const service of this.services) service.poll();
      if (await settle()) continue;
      let next = this.events[0]?.at ?? Infinity;
      let busy = false;
      for (const node of this.nodes) {
        if (node.exitCode !== undefined) continue;
        const reported = node.report();
        if (!reported && node.wake > this.now) {
          next = Math.min(next, node.wake);
          continue;
        }
        assert(++steps <= maxSteps, 'the simulation does not end');
        busy = true;
        node.step(budget);
      }
      if (until?.()) return;
      if (busy) continue;
      assert(next < Infinity, `deadlock at ${this.now} ms`);
      this.now = next;
      moved = Date.now();
    }
  }

  /** Runs every node until all exited, or none can go on without outside input. */
  run({ budget = 4000n, maxSteps = 1_000_000, until } = {}) {
    for (let steps = 0; ; ) {
      while (this.events[0]?.at <= this.now) this.events.shift().run();
      for (const service of this.services) service.poll();
      let next = this.events[0]?.at ?? Infinity;
      let busy = false;
      for (const node of this.nodes) {
        if (node.exitCode !== undefined) continue;
        const reported = node.report();
        if (!reported && node.wake > this.now) {
          next = Math.min(next, node.wake);
          continue;
        }
        assert(++steps <= maxSteps, 'the simulation does not end');
        busy = true;
        node.step(budget);
      }
      if (until?.()) return;
      if (busy) continue;
      if (!until && this.nodes.every((node) => node.exitCode !== undefined)) return;
      assert(next < Infinity, `deadlock at ${this.now} ms: ${this.nodes.map((n) => n.output)}`);
      this.now = next;
    }
  }
}

export class Node {
  constructor(network, module, { ip, name, env = {}, seed = 0n, clock = 0 }) {
    this.network = network;
    this.clock = clock; // ms that its wall clock is ahead
    this.name = name;
    if (name) env = { HOSTNAME: name, ...env };
    this.ips = [Buffer.from(ip.split('.').map(Number)).toString('hex')];
    this.sockets = new Map();
    this.nextFd = 3;
    this.nextPort = 40_000;
    this.output = '';
    this.wake = 0;
    network.nodes.push(this);
    const { exports } = new WebAssembly.Instance(module, { beamrt_host: this.imports() });
    this.wasm = exports;
    for (const [key, value] of Object.entries(env)) {
      const bytes = Buffer.from(key + value);
      const ptr = exports.beamrt_wasm_alloc(bytes.length);
      this.view(ptr, bytes.length).set(bytes);
      assert.equal(exports.beamrt_wasm_setenv(ptr, key.length, bytes.length - key.length), 0);
      assert.equal(exports.beamrt_wasm_free(ptr, bytes.length), 0);
    }
    assert.equal(exports.beamrt_wasm_set_schedule_seed(BigInt(seed)), 0);
    assert.equal(exports.beamrt_wasm_init(exports.beamc_program_desc.value), 0);
  }

  /** The machine stops at once. With `power`, its peers are not told. */
  crash(power = false) {
    this.exitCode ??= 137;
    for (const socket of [...this.sockets.values()]) {
      if (power) socket.closed = true;
      else socket.close(true);
    }
    this.network.nodes.splice(this.network.nodes.indexOf(this), 1);
    this.wasm = undefined; // its memory, as the peers that were not told keep their sockets to this node
  }

  view(ptr, len) {
    return new Uint8Array(this.wasm.memory.buffer, ptr, len);
  }

  step(budget) {
    const result = BigInt.asUintN(64, this.wasm.beamrt_wasm_step(BigInt(this.network.now), budget));
    const tag = Number(result & 255n);
    if (tag === MORE_WORK) this.wake = 0;
    else if (tag === WAIT_TIMER) this.wake = this.network.now + Number(result >> 8n);
    else if (tag === IDLE) this.wake = Infinity;
    else {
      assert.equal(tag, EXITED);
      this.exitCode = this.wasm.beamrt_wasm_exit_code();
      for (const socket of [...this.sockets.values()]) socket.close(false);
    }
  }

  /** Tells the runtime which of the sockets it watches are ready. */
  report() {
    let any = false;
    for (const socket of this.sockets.values()) {
      const events = socket.watched & socket.readiness();
      if (!events) continue;
      socket.watched &= ~events;
      assert.equal(this.wasm.beamrt_wasm_socket_ready(socket.fd, events), 0);
      any = true;
    }
    return any;
  }

  bound(kind, ip, port) {
    for (const socket of this.sockets.values()) {
      if (socket.kind === kind && socket.port === port && !socket.accepted &&
          (unspecified(socket.ip) || unspecified(ip) || socket.ip === ip)) return socket;
    }
  }

  imports() {
    const now = () => BigInt(this.network.now);
    const address = (ptr, len) => {
      const bytes = Buffer.from(this.view(ptr, len));
      return { port: bytes.readUInt16BE(1), ip: bytes.toString('hex', 3) };
    };
    const put = (ptr, cap, { ip, port }) => {
      const bytes = Buffer.alloc(19);
      bytes[0] = ip.length === 8 ? 4 : 6;
      bytes.writeUInt16BE(port, 1);
      bytes.write(ip, 3, 'hex');
      assert.equal(cap, bytes.length);
      this.view(ptr, cap).set(bytes);
    };
    const on = (body) => (fd, ...args) => {
      const socket = this.sockets.get(fd);
      return socket ? body(socket, ...args) : EBADF;
    };
    return {
      monotonic_ms: now,
      system_time_ms: () => 1796804400000n + now() + BigInt(this.clock),
      write: (fd, ptr, len) => {
        this.output += Buffer.from(this.view(ptr, len)).toString();
        return len;
      },
      port_open: () => 4,
      port_command: () => -1,
      port_closed() {},
      random_bytes: (ptr, len) => {
        const bytes = this.view(ptr, len);
        for (let i = 0; i < len; ++i) bytes[i] = Number(this.network.random() & 255n);
        return 0;
      },
      socket_lookup: (family, ptr, len, ips, cap) => {
        const name = Buffer.from(this.view(ptr, len)).toString();
        const literal = /^\d+(\.\d+){3}$/.test(name);
        const found = this.network.nodes.find((node) => node.name === name);
        const all = Buffer.from((literal ? [Buffer.from(name.split('.').map(Number)).toString('hex')] : found?.ips ?? [])
          .filter((ip) => ip.length === (family === 4 ? 8 : 32)).join(''), 'hex');
        assert(all.length <= cap);
        this.view(ips, all.length).set(all);
        return all.length;
      },
      socket_open: (family, kind) => new Socket(this, family, kind).fd,
      socket_bind: on((socket, ptr, len) => socket.bind(address(ptr, len))),
      socket_listen: on((socket, backlog) => socket.listen(backlog)),
      socket_accept: on((socket) => socket.accept()),
      socket_connect: on((socket, ptr, len) => socket.connect(len ? address(ptr, len) : undefined)),
      socket_connect_result: on((socket) => socket.connectResult()),
      socket_name: on((socket, peer, ptr, cap) => {
        if (peer && !socket.remote) return ENOTCONN;
        put(ptr, cap, peer ? socket.remote : socket);
        return 0;
      }),
      socket_send: on((socket, ptr, len, addr, addrLen) =>
        socket.send(Buffer.from(this.view(ptr, len)), addrLen ? address(addr, addrLen) : undefined)),
      socket_recv: on((socket, ptr, cap, addr, addrCap) => {
        const got = socket.recv(cap);
        if (typeof got === 'number') return got;
        this.view(ptr, got.bytes.length).set(got.bytes);
        if (addrCap) put(addr, addrCap, got.from);
        return got.bytes.length;
      }),
      socket_shutdown: on((socket, how) => socket.shutdown(how)),
      socket_watch: (fd, events) => {
        const socket = this.sockets.get(fd);
        if (socket) socket.watched = events;
      },
      socket_close: (fd, reset) => this.sockets.get(fd)?.close(reset !== 0),
    };
  }
}

/** A server written in JavaScript. `accept(write, close, ip)`, `ip` the other side's, returns `{ data, closed }`. */
export class Service {
  constructor(network, { ip, port, accept }) {
    Object.assign(this, { network, port, accept, ips: [Buffer.from(ip.split('.').map(Number)).toString('hex')],
      sockets: new Map(), nextFd: 1, nextPort: 40_000, links: new Map() });
    network.services.push(this);
    if (!port) return;
    this.listener = new Socket(this, 4, STREAM);
    this.listener.port = port;
    this.listener.listen(1024);
  }

  bound() {
    return this.listener;
  }

  link(socket, accept) {
    const out = [];
    const link = { out };
    this.links.set(socket, link);
    link.peer = accept((bytes) => out.push(bytes), () => { link.end = true; }, Buffer.from(socket.remote.ip, 'hex').join('.'));
  }

  /** Connects as a client; `accept` is called as for a connection that came in. */
  connect(ip, port, accept) {
    const socket = new Socket(this, 4, STREAM);
    socket.connect({ ip: Buffer.from(ip.split('.').map(Number)).toString('hex'), port });
    this.link(socket, accept);
  }

  /** Every connection breaks, as when the process is killed. */
  reset() {
    for (const [socket, link] of this.links) {
      socket.close(true);
      this.links.delete(socket);
      link.peer.closed();
    }
  }

  poll() {
    for (let socket; this.listener && typeof (socket = this.listener.pending.shift()) === 'object';) {
      this.link(socket, this.accept);
    }
    for (const [socket, link] of this.links) {
      for (let got; typeof (got = socket.recv(65_536)) === 'object';) link.peer.data(got.bytes);
    }
    for (const [socket, link] of this.links) {
      if (socket.connecting) continue;
      let open = !link.end && !socket.error;
      while (link.out.length) {
        const sent = socket.send(link.out[0]);
        if (sent === EAGAIN) break;
        if (sent < 0) {
          open = false;
          link.out.length = 0;
        } else if (sent === link.out[0].length) link.out.shift();
        else link.out[0] = link.out[0].subarray(sent);
      }
      if (open && !socket.readClosed) continue;
      link.peer.closed();
      this.links.delete(socket);
      socket.close(false);
    }
  }
}

class Socket {
  constructor(node, family, kind) {
    this.node = node;
    this.network = node.network;
    this.fd = node.nextFd++;
    this.kind = kind;
    this.ip = '0'.repeat(family === 4 ? 8 : 32);
    this.port = 0;
    this.watched = 0;
    this.chunks = []; // stream: received bytes; datagram: { bytes, from }
    this.unacked = 0; // bytes sent that the peer has not read
    this.lastArrival = 0;
    node.sockets.set(this.fd, this);
  }

  bind({ ip, port }) {
    if (this.port) return EINVAL;
    if (this.network.route(this.node, ip) !== this.node) return EADDRNOTAVAIL;
    if (!port) {
      do port = this.node.nextPort++; while (this.node.bound(this.kind, ip, port));
    } else if (this.node.bound(this.kind, ip, port)) {
      return EADDRINUSE;
    }
    this.ip = ip;
    this.port = port;
    return 0;
  }

  listen(backlog) {
    if (!this.port) this.bind({ ip: this.ip, port: 0 });
    this.backlog = Math.max(1, backlog);
    this.pending = [];
    return 0;
  }

  accept() {
    if (!this.pending) return EINVAL;
    const peer = this.pending.shift();
    if (!peer) return EAGAIN;
    return peer.fd;
  }

  connect(to) {
    if (this.kind !== STREAM) {
      this.remote = to;
      if (!this.port) this.bind({ ip: this.ip, port: 0 });
      return 0;
    }
    if (this.remote) return this.connecting ? EINVAL : EISCONN;
    if (!to) return EINVAL;
    const node = this.network.route(this.node, to.ip, to.port);
    if (!this.port) this.bind({ ip: this.ip, port: 0 });
    if (unspecified(this.ip)) {
      this.ip = node === this.node && loopback(to.ip) ? to.ip : this.node.ips[0];
    }
    this.connecting = true;
    this.remote = to;
    const answer = (error) => this.network.inOrder(this, () => {
      this.connecting = false;
      this.error = error;
      if (error) this.remote = undefined;
    }, 0, node);
    this.network.inOrder(this, () => {
      const listener = node?.exitCode === undefined && node?.bound(STREAM, to.ip, to.port);
      if (this.closed) return;
      if (!listener?.pending || listener.pending.length >= listener.backlog) {
        answer(ECONNREFUSED);
        return;
      }
      const peer = new Socket(node, this.ip.length === 8 ? 4 : 6, STREAM);
      Object.assign(peer, { ip: to.ip, port: to.port, accepted: true, peer: this,
        remote: { ip: this.ip, port: this.port } });
      this.peer = peer;
      listener.pending.push(peer);
      answer(0);
    }, 0, node);
    return EINPROGRESS;
  }

  connectResult() {
    if (this.connecting) return EINPROGRESS;
    const { error } = this;
    this.error = 0;
    return error || (this.remote ? 0 : ENOTCONN);
  }

  send(bytes, to) {
    if (this.kind !== STREAM) {
      const dest = this.remote ?? to;
      if (!dest) return ENOTCONN;
      if (!this.port) this.bind({ ip: this.ip, port: 0 });
      const from = { ip: unspecified(this.ip)
        ? (loopback(dest.ip) ? dest.ip : this.node.ips[0]) : this.ip, port: this.port };
      this.network.after(this.network.below(this.network.maxDelay + 1), () => {
        this.network.route(this.node, dest.ip)?.bound(this.kind, dest.ip, dest.port)
          ?.chunks.push({ bytes, from });
      });
      return bytes.length;
    }
    if (this.reset) return this.takeReset();
    if (this.writeClosed) return EPIPE;
    if (!this.peer || this.connecting) return ENOTCONN;
    const length = Math.min(bytes.length, WINDOW - this.unacked);
    if (!length) return bytes.length ? EAGAIN : 0;
    const sent = this.network.split ? 1 + this.network.below(length) : length;
    this.unacked += sent;
    for (let at = 0; at < sent;) {
      const size = this.network.split ? 1 + this.network.below(sent - at) : sent - at;
      const segment = bytes.subarray(at, at + size);
      at += size;
      this.network.inOrder(this, () => this.peer.arrive(segment), size);
    }
    return sent;
  }

  arrive(segment) {
    if (this.closed) this.peer.arriveReset(ECONNRESET);
    else if (!this.reset) this.chunks.push(segment);
  }

  arriveReset(error) {
    if (this.closed) return;
    this.reset = error;
    this.chunks = [];
  }

  takeReset() {
    const error = this.reset;
    // The connection is gone: the error is reported once, then reads end and writes fail.
    this.reset = undefined;
    this.readClosed = this.writeClosed = true;
    return error;
  }

  recv(cap) {
    if (this.reset) return this.takeReset();
    const chunk = this.chunks[0];
    if (this.kind !== STREAM) {
      if (!chunk) return EAGAIN;
      this.chunks.shift();
      return { bytes: chunk.bytes.subarray(0, cap), from: chunk.from };
    }
    if (!chunk) {
      if (this.readClosed) return 0;
      return this.remote && !this.connecting ? EAGAIN : ENOTCONN;
    }
    const bytes = chunk.subarray(0, cap);
    if (bytes.length === chunk.length) this.chunks.shift();
    else this.chunks[0] = chunk.subarray(cap);
    this.network.after(this.network.below(this.network.maxDelay + 1), () =>
      this.network.pass(this.node, this.peer.node, () => { this.peer.unacked -= bytes.length; }));
    return { bytes, from: this.remote };
  }

  shutdown(how) {
    if (!this.peer) return ENOTCONN;
    if (how !== 1) this.readClosed = true;
    if (how !== 0) this.finish();
    return 0;
  }

  finish() {
    if (this.writeClosed) return;
    this.writeClosed = true;
    this.network.inOrder(this, () => { this.peer.readClosed = true; });
  }

  close(reset) {
    this.closed = true;
    this.node.sockets.delete(this.fd);
    for (const peer of this.pending ?? []) peer.close(true);
    if (!this.peer) return;
    // Unread data makes the close a reset, as on a system.
    if (reset || this.chunks.length) this.network.inOrder(this, () => this.peer.arriveReset(ECONNRESET));
    else this.finish();
  }

  readiness() {
    if (this.pending) return this.pending.length ? READABLE : 0;
    if (this.kind !== STREAM) return WRITABLE | (this.chunks.length ? READABLE : 0);
    if (this.connecting) return 0;
    if (this.reset || this.error) return READABLE | WRITABLE;
    return (this.chunks.length || this.readClosed ? READABLE : 0) |
      (this.writeClosed || this.unacked < WINDOW ? WRITABLE : 0);
  }
}
