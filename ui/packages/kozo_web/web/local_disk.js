// Shared by the page and service worker. Media blocks and visible records use
// the same database so a permission check and a lookup can share a transaction.
globalThis.KozoDisk = (() => {
  const blockSize = 1024 * 1024;
  const asked = (request) => new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
  const below = (prefix) => IDBKeyRange.bound(prefix, prefix.slice(0, -1) + String.fromCharCode(prefix.charCodeAt(prefix.length - 1) + 1), false, true);
  const encode = (s) => encodeURIComponent(s).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  const syncKey = (key) => /\/[^/]+\/%00sync%2F/.test(key);
  const spaceKey = (key) => syncKey(key) && key.endsWith('%00sync%2Fspace');
  const partKey = (owner, ws) => JSON.stringify([owner, ws]);
  const workspaceVersion = (owner, ws) => 'space-version:' + partKey(owner, ws);
  const importKey = ({ owner, ws, manifest }) => partKey(owner, ws) + '/' + manifest;
  const recordStage = (key) => "record-stage:" + key;
  const importPart = (key, part) => key + ':put:' + part;
  const dropRecordStage = (archives, stage) => {
    archives.delete(below(importPart(stage.archive, '')));
    archives.delete(stage.archive);
    archives.delete(stage.key);
  };
  const cleanRecordStages = async (archives, owner, ws, remove) => {
    const prefix = recordStage(ws ? partKey(owner, ws) + '/' : '[' + JSON.stringify(owner) + ',');
    for (const stage of await asked(archives.getAll(below(prefix)))) {
      if (!remove(stage)) continue;
      dropRecordStage(archives, stage);
    }
  };
  const guestLock = (owner, ws) => 'kozo:guest-writes:' + partKey(owner, ws);
  const head = (r) => ({
    key: r.key, seq: r.seq, dirty: r.dirty, updated: r.updated, head: r.head,
    by: r.by, ...(r.tombstone ? { tombstone: true } : {}),
    ...(spaceKey(r.key) && !r.tombstone ? { body: r.body, spaceOwner: r.key.split('/').slice(0, 2).join('/') } : {}),
  });
  const applyCursor = (request, visit) => new Promise((resolve, reject) => {
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const cursor = request.result;
      if (!cursor) return resolve();
      try { visit(cursor.value); cursor.continue(); } catch (error) { reject(error); }
    };
  });
  let opening;
  const database = () => {
    if (!opening) {
      const pending = new Promise((resolve, reject) => {
        const request = indexedDB.open('kozo_offline_v1', 3);
        let expired = false;
        let timeout = setTimeout(() => { expired = true; reject(new Error('storage_open_timeout')); }, 3000);
        request.onupgradeneeded = (event) => {
          clearTimeout(timeout);
          const db = request.result;
          const tx = request.transaction;
          // Reject the caller if a large schema migration exceeds 30s without aborting the
          // upgrade transaction itself, so migration can finish cleanly for the next open().
          timeout = setTimeout(() => {
            expired = true;
            reject(new Error('storage_open_timeout'));
          }, 30000);
          for (const name of ['docs', 'folders', 'session', 'meta', 'heads', 'access', 'objects', 'chunks', 'archives', 'shell']) {
            if (!db.objectStoreNames.contains(name)) db.createObjectStore(name, { keyPath: 'key' });
          }
          const heads = tx.objectStore('heads');
          if (!heads.indexNames.contains('owner_spaces')) heads.createIndex('owner_spaces', 'spaceOwner');
          if ((event?.oldVersion || 0) < 2) {
            applyCursor(tx.objectStore('docs').openCursor(), (r) => heads.put(head(r))).catch(() => tx.abort());
          }
        };
        request.onblocked = () => { expired = true; clearTimeout(timeout); reject(new Error('storage_blocked')); };
        request.onerror = () => { expired = true; clearTimeout(timeout); reject(request.error); };
        request.onsuccess = () => {
          clearTimeout(timeout);
          const db = request.result;
          if (expired) { db.close(); return; }
          const forget = () => { if (opening === pending) opening = undefined; };
          db.onclose = forget;
          db.onversionchange = () => { db.close(); forget(); };
          resolve(db);
        };
      });
      opening = pending;
      pending.catch(() => { if (opening === pending) opening = undefined; });
    }
    return opening;
  };
  const transact = async (names, mode, work, durability = 'strict') => {
    const start = await database();
    const run = (db) => new Promise((resolve, reject) => {
      const tx = db.transaction(names, mode, mode === 'readwrite' ? { durability } : undefined);
      let out, cause;
      tx.oncomplete = () => resolve(out);
      tx.onabort = () => reject(cause || tx.error || new Error('storage_aborted'));
      const abort = (error) => {
        cause = error;
        try { tx.abort(); } catch (_) { reject(error); }
      };
      try {
        Promise.resolve(work(...names.map((name) => tx.objectStore(name)))).then((v) => { out = v; }, abort);
      } catch (error) {
        abort(error);
      }
    });
    try { return await run(start); } catch (error) {
      if (error.name !== 'InvalidStateError') throw error;
      if (await database() === start) opening = undefined;
      return run(await database());
    }
  };

  const windowKey = (id) => 'window:' + id;
  const accountKey = 'account';
  const workspaceKey = (owner, ws) => 'blocked:' + partKey(owner, ws);
  const isLocal = (owner) => owner.endsWith('/local');
  const authorize = async (access, { owner, ws, page, generation }) => {
    const [window, account, blocked] = await Promise.all([
      asked(access.get(windowKey(page))),
      asked(access.get(accountKey)),
      ws ? asked(access.get(workspaceKey(owner, ws))) : null,
    ]);
    if (!window || window.owner !== owner || window.generation !== generation || blocked ||
        (!isLocal(owner) && (account?.owner !== owner || account.epoch !== window.epoch))) throw new Error('locked');
    return window;
  };
  const mediaKey = (lease) => 'media:' + JSON.stringify([lease.client, lease.page, lease.generation, lease.asset]);
  const revokeMedia = async (access, matches) => {
    for (const lease of await asked(access.getAll(below('lease:')))) {
      if (!matches(lease)) continue;
      access.delete(lease.key);
      access.delete(mediaKey(lease));
    }
  };
  const objectKey = (owner, ws, hash, ext) => JSON.stringify([owner, ws, hash, ext]);
  const objectRange = (owner, ws) => below(partKey(owner, ws).slice(0, -1) + ',');
  const blockKey = (blob, index) => blob + ':' + String(index).padStart(12, '0');
  const block = async (blob, index) => {
    const row = await transact(['chunks'], 'readonly', (chunks) => asked(chunks.get(blockKey(blob, index))));
    if (!row) throw new Error('missing_chunk');
    return row.bytes;
  };

  return { accountKey, applyCursor, asked, authorize, below, block, blockKey, blockSize, cleanRecordStages, dropRecordStage, encode, guestLock, head, importKey, importPart, isLocal,
    mediaKey, objectKey, objectRange, partKey, recordStage, revokeMedia, spaceKey, syncKey, transact, windowKey, workspaceKey, workspaceVersion };
})();
