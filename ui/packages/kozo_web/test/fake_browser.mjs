// As much of a browser as kozo.js and sw.js use, for their tests in node: IndexedDB (transactions that commit by
// themselves once nothing is asked of them, all or none), BroadcastChannel, caches.
export class FakeIndexedDB {
  constructor() {
    this.data = null; // name -> Map(key -> record)
    this.room = Infinity; // bytes of records
    this.queue = Promise.resolve(); // read-write transactions one after another, as a browser runs them
  }
  open() {
    const r = {};
    setImmediate(() => {
      if (this.broken) { r.error = new Error(this.broken); r.onerror && r.onerror(); return; }
      r.result = this.db();
      if (!this.data) {
        this.data = new Map();
        r.transaction = { objectStore: () => ({
          indexNames: { contains: () => false }, createIndex() {},
          openCursor: () => {
            const request = {};
            queueMicrotask(() => request.onsuccess());
            return request;
          },
        }), abort() {} };
        r.onupgradeneeded();
      }
      r.onsuccess();
    });
    return r;
  }
  size(data) {
    let n = 0;
    for (const s of data.values()) for (const v of s.values()) n += JSON.stringify(v).length;
    return n;
  }
  db() {
    const idb = this;
    return {
      close() {},
      objectStoreNames: { contains: (name) => idb.data.has(name) },
      createObjectStore(name) { idb.data.set(name, new Map()); },
      transaction(names) {
        const tx = { error: null };
        let work = null; // a copy of the stores, put in place as it commits
        let over = false;
        let waiting = 0;
        const asks = [];
        const step = () => setImmediate(() => {
          if (over) return;
          if (asks.length) {
            const { r, f } = asks.shift();
            r.result = f();
            waiting--;
            if (r.onsuccess) r.onsuccess();
            return step();
          }
          if (waiting === 0) {
            over = true;
            if (idb.size(work) > idb.room) {
              tx.error = Object.assign(new Error('full'), { name: 'QuotaExceededError' });
              end();
              return tx.onabort && tx.onabort();
            }
            for (const n of names) idb.data.set(n, work.get(n));
            end();
            return tx.oncomplete && tx.oncomplete();
          }
          step();
        });
        let end = () => {};
        const before = idb.queue;
        idb.queue = new Promise((done) => { end = done; });
        before.then(() => {
          work = new Map([...idb.data].map(([k, v]) => [k, new Map(v)]));
          step();
        });
        const ask = (f) => {
          if (over) throw Object.assign(new Error('the transaction is over'), { name: 'TransactionInactiveError' });
          const r = {};
          waiting++;
          asks.push({ r, f });
          return r;
        };
        tx.abort = () => { over = true; end(); tx.onabort && tx.onabort(); };
        const within = (range) => (k) => !range || (k >= range.low && k < range.high);
        tx.objectStore = (n) => ({
          get: (key) => ask(() => structuredClone(work.get(n).get(key))),
          getAllKeys: (range) => ask(() => [...work.get(n).keys()].filter((key) => within(range)(key))),
          getAll: (range) => ask(() => [...work.get(n).values()].filter((v) => within(range)(v.key)).sort((a, b) => (a.key < b.key ? -1 : 1)).map((v) => structuredClone(v))),
          put: (v) => { const c = structuredClone(v); return ask(() => { work.get(n).set(c.key, c); }); },
          add: (v) => {
            const c = structuredClone(v);
            return ask(() => { work.get(n).set(c.key, c); });
          },
          delete: (key) => ask(() => {
            if (typeof key === 'string') work.get(n).delete(key);
            else for (const k of [...work.get(n).keys()]) if (within(key)(k)) work.get(n).delete(k);
          }),
        });
        return tx;
      },
    };
  }
}
export const IDBKeyRange = { bound: (low, high) => ({ low, high }) };

export const channels = () => {
  const all = [];
  return class {
    constructor() { all.push(this); }
    postMessage(data) {
      for (const c of all) if (c !== this) setImmediate(() => c.onmessage && c.onmessage({ data: structuredClone(data) }));
    }
  };
};

export class FakeCaches {
  constructor() { this.all = new Map(); }
  async open(name) {
    if (!this.all.has(name)) this.all.set(name, new Map());
    const m = this.all.get(name);
    return {
      match: async (k) => { const r = m.get(String(k)); return r && r.clone(); },
      put: async (k, r) => { m.set(String(k), r); },
      keys: async () => [...m.keys()].map((url) => ({ url })),
      delete: async (k) => m.delete(String(k)),
    };
  }
  async keys() { return [...this.all.keys()]; }
  async delete(name) { return this.all.delete(name); }
}
