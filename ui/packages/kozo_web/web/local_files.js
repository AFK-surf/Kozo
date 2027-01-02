// Bytes pass between the file picker, IndexedDB, and fetch. The application
// bridge only receives metadata and document text.
globalThis.kozoFiles = ({ grant, verify, withScope, guardedFetch, worker }) => {
  const D = KozoDisk;
  const { asked, transact, blockSize } = D;
  const picked = new Map();
  const downloads = new Map();
  const exports = new Map();
  const digestOK = (hash) => /^[a-f0-9]{64}$/.test(hash || '');
  const extensionOK = (ext) => /^[a-z0-9]{1,12}$/.test(ext || '');
  const sizeOK = (size) => Number.isSafeInteger(size) && size >= 0;
  const assetMeta = ({ hash, ext, size, mime }) => ({ hash, ext, size, mime, width: 0, height: 0 });
  const assetKey = (c) => D.objectKey(c.owner, c.ws, c.sha256 || c.hash, c.ext);
  const archiveKey = D.importKey;
  const options = { useWebWorkers: false, useCompressionStream: true };
  const lock = (access, c) => D.authorize(access, c);
  // A network that is there and moves nothing is none: stop, so the workspace can try again. `alive` starts the wait anew.
  const moving = async (signal, wait, work) => {
    const stop = new AbortController();
    const cancel = () => stop.abort(signal.reason);
    let late;
    const alive = () => {
      clearTimeout(late);
      late = setTimeout(() => stop.abort(fail('offline')), wait);
    };
    signal.addEventListener('abort', cancel, { once: true });
    if (signal.aborted) cancel();
    alive();
    try {
      return await work(stop.signal, alive);
    } finally {
      clearTimeout(late);
      signal.removeEventListener('abort', cancel);
    }
  };
  const readWait = 60_000;
  // One whole part: fetch does not say how much of it has gone.
  const partWait = 300_000;
  const watched = (stream, alive) => stream.pipeThrough(new TransformStream({
    transform(bytes, out) { alive(); out.enqueue(bytes); },
  }));
  const scoped = (op) => (c) => {
    if (!c.ws) throw fail('locked');
    return withScope(c, op);
  };
  const stagingLock = 'kozo:unpublished-files';
  const staging = (op) => scoped((c, signal) => {
    const locks = globalThis.navigator?.locks;
    if (!locks) return op(c, signal);
    const options = { mode: 'shared', signal };
    return locks.request(stagingLock, options, () => D.isLocal(c.owner)
      ? locks.request(D.guestLock(c.owner, c.ws), options, () => op(c, signal))
      : op(c, signal));
  });
  const mimeOf = (ext) => ({
    png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp',
    avif: 'image/avif', svg: 'image/svg+xml', mp4: 'video/mp4', m4v: 'video/mp4', mov: 'video/quicktime',
    webm: 'video/webm', mp3: 'audio/mpeg', m4a: 'audio/mp4',
    md: 'text/markdown', zip: 'application/zip',
  })[ext] || 'application/octet-stream';
  const extOf = (name) => {
    const extension = name.split('.').at(-1).toLowerCase();
    return { jpeg: 'jpg', m4v: 'mp4' }[extension] || extension;
  };
  const fail = (message, status, missing) => Object.assign(new Error(message), { status, missing });
  const safePath = (path) => {
    if (typeof path !== 'string' || !path || /[\\:\x00-\x1f\x7f]/u.test(path) ||
        path.split('/').some((part) => part === '.' || part === '..' || !part || /[. ]$/.test(part))) throw fail('invalid_archive_path');
    return path;
  };
  const pathIndexKey = (path) => path.normalize('NFKC').toLocaleLowerCase('und');
  const maxImportEntries = 10_000;
  const maxRestoreEntries = 100_000;
  const maxImportBytes = 2 * 1024 ** 3;
  const maxRestoreBytes = 64 * 1024 ** 3;
  const maxArchiveTextBytes = 64 * 1024 ** 2;
  const backupRoot = 'kozo-backup';
  const backupManifest = backupRoot + '/manifest.json';
  const backupFormat = '{"format":"kozo-local-backup","version":1}';
  const markerHash = () => window.sha256(backupFormat);
  const under = (root, path) => pathIndexKey(path.split('/')[0]) === root;
  const reservedPath = (path) => under(backupRoot, path);
  const trashPath = (path) => under('.trash', path);
  const backupMetadata = (path) => path === backupManifest || /^kozo-backup\/records\/[0-9]+\.json$/.test(path);
  const originalHash = (path) => /^kozo-backup\/originals\/([a-f0-9]{64})\.zip$/.exec(path)?.[1];
  const objectId = (opId, kind, path) => 'obj_' + window.sha256(opId + '\0' + kind + '\0' + path);
  const importOwnership = (c, r) => typeof r?.key === 'string' &&
    r.key.startsWith(c.owner + '/' + D.encode(c.ws) + '/') && D.syncKey(r.key);
  const selected = (c, consume = false) => {
    const choice = picked.get(c.source);
    if (!choice || choice.context.owner !== c.owner || choice.context.ws !== c.ws ||
        choice.context.generation !== c.generation) throw fail('missing_source');
    if (consume) picked.delete(c.source);
    return choice;
  };
  const pick = async (file, choice, kind) => {
    const c = grant(choice);
    await verify(c);
    const source = 'picker:' + crypto.randomUUID();
    picked.set(source, { file, kind, context: c });
    const { owner, ws, generation, uid = 0, object_id = '', object_generation, target_path = '', restore = false } = c;
    return { owner, ws, generation, uid, object_id, object_generation, target_path, source, kind, name: file.name, size: file.size, mime: file.type, restore };
  };
  const revoke = (owner, ws) => {
    for (const [source, { context }] of picked) {
      if (context.owner === owner && (!ws || context.ws === ws)) picked.delete(source);
    }
    for (const [url, context] of downloads) {
      if (context.owner === owner && (!ws || context.ws === ws)) release(url);
    }
    for (const job of exports.values()) {
      if (job.owner === owner && (!ws || job.ws === ws)) finishExport(job);
    }
  };

  const scratchKey = (blob) => 'scratch:' + blob;
  const exportMarker = (key) => 'export-stage:' + key;
  const startExport = async ({ owner, ws, page, generation }, key) => {
    const job = { key, owner, ws, page, generation };
    const locks = globalThis.navigator?.locks;
    if (locks) {
      const held = new Promise((release) => { job.release = release; });
      await new Promise((resolve, reject) => {
        locks.request(exportMarker(key), () => { resolve(); return held; }).catch(reject);
      });
    }
    exports.set(key, job);
    return job;
  };
  const dropExport = ({ key, page, generation }) => transact(['archives'], 'readwrite', async (archives) => {
    const [marker, header] = await Promise.all([
      asked(archives.get(exportMarker(key))), asked(archives.get(key)),
    ]);
    if (!marker || marker.archive !== key || marker.page !== page || marker.generation !== generation ||
        header?.type !== 'export' || header.page !== page || header.generation !== generation) return;
    archives.delete(D.below(key + ':'));
    archives.delete(key);
    archives.delete(marker.key);
  });
  const finishExport = (job) => {
    if (exports.get(job.key) !== job) return;
    exports.delete(job.key);
    // A cleanup error must never replay a download. The orphan remains eligible
    // for the same exact cleanup on the next launch.
    return dropExport(job).catch(() => {}).finally(() => job.release?.());
  };
  const dropBlob = (blob) => transact(['chunks', 'archives'], 'readwrite', async (chunks, archives) => {
    chunks.delete(D.below(blob + ':'));
    archives.delete(scratchKey(blob));
  });
  const cleanInterruptedStages = () => navigator.locks?.request(stagingLock, { ifAvailable: true }, async (held) => {
    if (!held) return;
    // This lock excludes all local file writers across tabs. Scratch rows
    // describe unpublished bytes only. Resumable downloads have their own
    // progress records and are never removed here.
    await transact(['chunks', 'archives'], 'readwrite', async (chunks, archives) => {
      for (const key of await asked(archives.getAllKeys(D.below('scratch:')))) {
        chunks.delete(D.below(key.slice('scratch:'.length) + ':'));
        archives.delete(key);
      }
    });
    const abandoned = await transact(['archives'], 'readonly', (archives) =>
      asked(archives.getAll(D.below('export-stage:'))));
    for (const marker of abandoned) {
      await navigator.locks.request(marker.key, { ifAvailable: true }, (held) => {
        if (held) return dropExport({ ...marker, key: marker.archive });
      });
    }
  });
  // A resumed download only trusts blocks already referenced by the saved
  // progress record. Rebuild the digest one block at a time before appending.
  const sinkFor = (c, signal, expectedSize, resume, countBytes) => {
    const blob = resume?.blob || crypto.randomUUID();
    const hash = resume?.hasher || window.sha256.create();
    let bytes = new Uint8Array(blockSize);
    let used = 0, size = resume?.offset || 0, index = Math.ceil(size / blockSize);
    let durable = size;
    const flush = async () => {
      signal.throwIfAborted();
      if (used === 0) return;
      await transact(['chunks', 'access', 'archives'], 'readwrite', async (chunks, access, archives) => {
        await lock(access, c);
        if (resume) {
          const saved = await asked(archives.get(resume.key));
          if (saved?.blob !== blob || saved.offset !== durable) throw fail('download_changed');
          await asked(archives.put({ ...saved, offset: durable + used }));
        } else if (index === 0) {
          archives.put({ key: scratchKey(blob) });
        }
        await asked(chunks.put({ key: D.blockKey(blob, index), bytes: new Blob([bytes.subarray(0, used)]) }));
      });
      durable += used;
      index++;
      used = 0;
    };
    const sink = new WritableStream({
      async write(data) {
        signal.throwIfAborted();
        countBytes?.(data.length);
        size += data.length;
        if (!sizeOK(size) || (expectedSize !== undefined && size > expectedSize)) throw fail('length_mismatch');
        hash.update(data);
        for (let at = 0; at < data.length;) {
          const next = Math.min(at + blockSize - used, data.length);
          bytes.set(data.subarray(at, next), used);
          used += next - at;
          at = next;
          // Keep the last block private until the whole response is validated.
          if (used === blockSize && (!resume || durable + used < expectedSize)) await flush();
        }
      },
      close() {
        if (resume && size !== expectedSize) throw fail('length_mismatch');
        return flush();
      },
    });
    return {
      sink,
      get offset() { return durable; },
      discard: () => dropBlob(blob),
      finish(expectedHash) {
        bytes = null;
        const sum = hash.hex();
        if (expectedSize !== undefined && size !== expectedSize) throw fail('length_mismatch');
        if (expectedHash && sum !== expectedHash) throw fail('checksum_mismatch');
        return { blob, hash: sum, size };
      },
    };
  };
  const stageStream = async (c, signal, stream, size, hash) => {
    const out = sinkFor(c, signal, size);
    try {
      await stream.pipeTo(out.sink, { signal });
      return out.finish(hash);
    } catch (error) {
      await out.discard();
      throw error;
    }
  };
  const find = (c, required = true) => transact(['objects', 'access'], 'readonly', async (objects, access) => {
    await lock(access, c);
    const row = await asked(objects.get(assetKey(c)));
    if (!row && required) throw fail('missing_asset');
    return row;
  });
  const publish = async (c, staged) => {
    try {
      const row = await transact(['objects', 'access', 'archives'], 'readwrite', async (objects, access, archives) => {
        await lock(access, c);
        const key = assetKey({ ...c, ...staged, sha256: staged.hash });
        const present = await asked(objects.get(key));
        if (present) return present;
        const next = { key, ...staged };
        objects.put(next);
        archives.delete(scratchKey(staged.blob));
        return next;
      });
      if (row.blob !== staged.blob) await dropBlob(staged.blob);
      return row;
    } catch (error) {
      await dropBlob(staged.blob);
      throw error;
    }
  };
  const resourcePath = (c, source) => {
    if (!c.server_ws || !sizeOK(source.size) || !digestOK(source.sha256)) throw fail('invalid_source');
    const base = '/api/v1/workspaces/' + D.encode(c.server_ws) + '/';
    const path = source.url;
    if (typeof path !== 'string' || !path.startsWith(base) || path.includes('#') ||
        !new URL(path, location.origin).pathname.startsWith(base)) throw fail('invalid_source');
    return path;
  };
  const remoteResponse = async (c, path, signal, offset = 0) => {
    const response = await guardedFetch(c, path, { method: 'GET', redirect: 'error', signal,
      ...(offset ? { headers: { Range: 'bytes=' + offset + '-' } } : {}),
    });
    if (!response.ok || !response.body) throw fail('source_unavailable', response.status);
    return response;
  };
  const progressFor = (c, source) => transact(['archives', 'access', 'objects'], 'readwrite', async (archives, access, objects) => {
    await lock(access, c);
    const asset = assetKey({ ...c, ...source });
    const complete = await asked(objects.get(asset));
    if (complete) return { complete };
    const key = 'partial:' + asset;
    const found = await asked(archives.get(key));
    if (found) {
      if (found.size !== source.size) throw fail('length_mismatch');
      return found;
    }
    const state = { key, blob: crypto.randomUUID(), size: source.size, offset: 0 };
    await asked(archives.put(state));
    return state;
  });
  const resetProgress = (c, state) => transact(['archives', 'access', 'chunks'], 'readwrite', async (archives, access, chunks) => {
    await lock(access, c);
    const saved = await asked(archives.get(state.key));
    if (state.blob !== saved?.blob || state.offset !== saved.offset) throw fail('download_changed');
    await asked(chunks.delete(D.below(state.blob + ':')));
    await asked(archives.delete(state.key));
  });
  const finishDownload = (c, source, progress, staged) =>
    transact(['objects', 'archives', 'access', 'chunks'], 'readwrite', async (objects, archives, access, chunks) => {
      await lock(access, c);
      const key = assetKey({ ...c, ...source });
      const row = await asked(objects.get(key));
      const saved = await asked(archives.get(progress.key));
      if (row) {
        if (saved?.blob === progress.blob && saved.offset === source.size) {
          chunks.delete(D.below(progress.blob + ':'));
          archives.delete(progress.key);
        }
        return row;
      }
      if (saved?.blob !== progress.blob || saved.offset !== source.size) throw fail('download_changed');
      const next = { key, ...staged, ext: source.ext, mime: mimeOf(source.ext), kind: 'asset' };
      objects.put(next);
      archives.delete(progress.key);
      return next;
    });
  const download = (c, source, signal) => moving(signal, readWait, (signal, alive) => receive(c, source, signal, alive));
  const receive = async (c, source, signal, alive) => {
    const { size, sha256, ext } = source;
    if (!extensionOK(ext)) throw fail('invalid_source');
    const path = resourcePath(c, source);
    const assetPath = '/api/v1/workspaces/' + D.encode(c.server_ws) + '/assets/' + sha256 + '.' + ext;
    const cursor = /^\?epoch=[A-Za-z0-9_-]+&seq=[1-9][0-9]*&commit_id=[A-Za-z0-9_-]+$/;
    if (!path.startsWith(assetPath) || !cursor.test(path.slice(assetPath.length))) throw fail('invalid_source');
    let progress = await progressFor(c, source);
    if (progress.complete) {
      if (progress.complete.size !== size) throw fail('length_mismatch');
      return progress.complete;
    }
    if (progress.offset > size || (progress.offset < size && progress.offset % blockSize !== 0)) throw fail('invalid_download_offset');
    const hasher = window.sha256.create();
    for (let i = 0; i * blockSize < progress.offset; i++) {
      alive();
      signal.throwIfAborted();
      const stored = await D.block(progress.blob, i);
      hasher.update(new Uint8Array(await stored.arrayBuffer()));
    }
    let offset = progress.offset;
    let out = sinkFor(c, signal, size, { ...progress, hasher });
    let writer = out.sink.getWriter();
    try {
      while (offset < size) {
        const response = await remoteResponse(c, path, signal, offset);
        let end = size - 1;
        if (response.status === 200) {
          if (offset) {
            // A server may ignore Range and send the full original.
            try {
              await resetProgress(c, { ...progress, offset: out.offset });
              progress = await progressFor(c, source);
              if (progress.complete) {
                if (progress.complete.size !== size) throw fail('length_mismatch');
                await response.body.cancel();
                return progress.complete;
              }
              if (progress.offset) throw fail('download_changed');
            } catch (error) {
              await response.body.cancel();
              throw error;
            }
            writer.releaseLock();
            out = sinkFor(c, signal, size, progress);
            writer = out.sink.getWriter();
            offset = 0;
          }
        } else {
          const range = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(response.headers.get('Content-Range'));
          end = range ? Number(range[2]) : -1;
          if (response.status !== 206 || !offset || !range || Number(range[1]) !== offset ||
              Number(range[3]) !== size || end < offset || end >= size) {
            await response.body.cancel();
            throw fail('invalid_download_range');
          }
        }
        await response.body.pipeTo(new WritableStream({
          async write(bytes) {
            alive();
            if (bytes.length > end + 1 - offset) throw fail('length_mismatch');
            await writer.write(bytes);
            offset += bytes.length;
          },
        }), { signal });
        if (offset !== end + 1) throw fail('length_mismatch');
      }
      await writer.close();
      return await finishDownload(c, source, progress, out.finish(sha256));
    } catch (error) {
      if (error.message === 'checksum_mismatch') {
        const latest = await progressFor(c, source);
        if (latest.blob === progress.blob) await resetProgress(c, latest);
      }
      throw error;
    } finally {
      writer.releaseLock();
    }
  };
  const assetStage = staging(async (c, signal) => {
    if (c.remote) return { asset: assetMeta(await download(c, c.remote, signal)) };
    const { file, kind } = selected(c);
    if (kind === 'zip') throw fail('invalid_source');
    const ext = kind === 'markdown' ? 'md' : extOf(file.name);
    if (!extensionOK(ext) || (kind === 'asset' && mimeOf(ext) === 'application/octet-stream')) throw fail('invalid_extension');
    const staged = await stageStream(c, signal, file.stream(), file.size);
    const row = await publish(c, { ...staged, ext, mime: mimeOf(ext), kind });
    selected(c, true);
    return { asset: assetMeta(row) };
  });
  const assetOpen = scoped(async (c) => {
    if (!digestOK(c.hash) || !extensionOK(c.ext)) throw fail('invalid_source');
    const row = await find(c);
    return worker({ open: { asset: row.key, owner: c.owner, ws: c.ws, page: c.page, generation: c.generation } });
  });
  const assetSend = scoped(async (c, signal) => {
    const { server_ws, upload_id, sha256, ext, offset, length } = c;
    if (!server_ws || !/^[a-f0-9]{32}$/.test(upload_id || '') || !digestOK(sha256) || !extensionOK(ext) ||
        !sizeOK(offset) || offset % blockSize !== 0 || !sizeOK(length) || length === 0 || length > blockSize) throw fail('invalid_stage');
    const original = await find(c);
    if (original.private) throw fail('backup_upload_forbidden');
    if (length !== Math.min(blockSize, original.size - offset)) throw fail('invalid_stage');
    const bytes = await D.block(original.blob, offset / blockSize);
    if (bytes.size !== length) throw fail('invalid_stage');
    const path = '/api/v1/workspaces/' + D.encode(server_ws) + '/stages/' + upload_id + '/parts/' + offset;
    return moving(signal, partWait, async (signal) => {
      const response = await guardedFetch(c, path, {
        method: 'PUT', signal, body: bytes, headers: { 'content-type': 'application/octet-stream' },
      });
      return { status: response.status, body: await response.text() };
    });
  });
  const utf8 = () => new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
  const readBody = async (c, signal, stream, size, sha256) => {
    const hash = window.sha256.create();
    const decoder = utf8();
    const chunks = [];
    let total = 0;
    const sink = new WritableStream({
      write(bytes) {
        total += bytes.length;
        if (total > size) throw fail('length_mismatch');
        hash.update(bytes);
        chunks.push(decoder.decode(bytes, { stream: true }));
      },
    });
    await stream.pipeTo(sink, { signal });
    if (total !== size || sha256 && hash.hex() !== sha256) throw fail('checksum_mismatch');
    chunks.push(decoder.decode());
    return chunks.join('');
  };
  const bodyFetch = scoped((c, signal) => moving(signal, readWait, async (signal, alive) => {
    const response = await remoteResponse(c, resourcePath(c, c), signal);
    return { text: await readBody(c, signal, watched(response.body, alive), c.size, c.sha256) };
  }));
  const textRead = scoped(async (c, signal) => {
    const { file, kind } = selected(c);
    if (kind !== 'markdown') throw fail('invalid_source');
    const text = await readBody(c, signal, file.stream(), file.size);
    selected(c, true);
    return { text };
  });

  // Installed below with the archive operations.
  const getArchive = (c, type) => transact(['archives', 'access'], 'readonly', async (archives, access) => {
    await lock(access, c);
    const row = await asked(archives.get(archiveKey(c)));
    if (!row || row.type !== type) throw fail('missing_archive');
    return row;
  });

  const readBlocks = (c, signal) => {
    let last;
    const load = async (blob, index) => {
      await verify(c);
      signal.throwIfAborted();
      const block = await D.block(blob, index);
      signal.throwIfAborted();
      if (block.size > blockSize) throw fail('length_mismatch');
      return new Uint8Array(await block.arrayBuffer());
    };
    return async (blob, at, end) => {
      signal.throwIfAborted();
      const index = Math.floor(at / blockSize);
      if (!last || last.blob !== blob || last.index !== index) {
        last = { blob, index, bytes: load(blob, index) };
      }
      const block = await last.bytes;
      signal.throwIfAborted();
      const within = at % blockSize;
      const count = Math.min(end - at, block.length - within);
      if (count <= 0) throw fail('missing_chunk');
      return block.subarray(within, within + count);
    };
  };
  const openBlob = (c, row, signal, read = readBlocks(c, signal)) => {
    let at = row.offset || 0;
    const end = at + row.size;
    return new ReadableStream({
      async pull(controller) {
        signal.throwIfAborted();
        if (at === end) { controller.close(); return; }
        const bytes = await read(row.blob, at, end);
        signal.throwIfAborted();
        controller.enqueue(bytes.slice());
        at += bytes.length;
        if (at === end) controller.close();
      },
    });
  };
  const pathSet = () => {
    const entries = new Map();
    const folders = new Map();
    return (path, directory = false, original = path) => {
      const parts = safePath(path).split('/');
      for (let i = 1; i < parts.length; i++) {
        const parent = parts.slice(0, i).join('/');
        const key = pathIndexKey(parent);
        const old = folders.get(key);
        const explicit = entries.get(key);
        if ((old && old !== parent) || explicit && !explicit.directory) {
          throw fail('duplicate_archive_path', undefined, [explicit?.original || old, original]);
        }
        folders.set(key, parent);
      }
      const key = pathIndexKey(path);
      if (entries.has(key) || (folders.has(key) && (!directory || folders.get(key) !== path))) {
        throw fail('duplicate_archive_path', undefined, [entries.get(key)?.original || folders.get(key), original]);
      }
      entries.set(key, { directory, original });
      if (directory) folders.set(key, path);
    };
  };
  const readArchive = (original, read) => new class extends zip.Reader {
    constructor() {
      super();
      this.size = original.size;
    }
    async readUint8Array(offset, length) {
      const end = Math.min(offset + length, original.size);
      const output = new Uint8Array(Math.max(0, end - offset));
      for (let at = offset; at < end;) {
        const bytes = await read(original.blob, at, end);
        output.set(bytes, at - offset);
        at += bytes.length;
      }
      return output;
    }
  }();
  const zipStage = staging(async (c, signal) => {
    const { file, kind, context } = selected(c);
    const restore = c.restore === true;
    if (kind !== 'zip' || restore !== (context.restore === true)) throw fail('invalid_source');
    const workspace_version = await transact(['meta', 'access'], 'readonly', async (meta, access) => {
      await lock(access, c);
      return (await asked(meta.get(D.workspaceVersion(c.owner, c.ws))))?.value || 0;
    });
    if (restore && workspace_version !== 0) throw fail('restore_requires_empty_workspace');
    const manifest = 'zip:' + crypto.randomUUID();
    c = { ...c, manifest };
    const key = archiveKey(c);
    let reader;
    const paths = pathSet();
    const rows = [];
    const staged = [];
    const textPayload = sinkFor(c, signal);
    const textWriter = textPayload.sink.getWriter();
    let textOffset = 0;
    let published = false;
    try {
      const original = { ...await stageStream(c, signal, file.stream(), file.size), ext: 'zip', mime: 'application/zip' };
      staged.push(original);
      reader = new zip.ZipReader(readArchive(original, readBlocks(c, signal)), options);
      // Check declared sizes before any entry body is inflated.
      const maxEntries = restore ? maxRestoreEntries : maxImportEntries;
      const maxBytes = restore ? maxRestoreBytes : maxImportBytes;
      const entries = [];
      let declared = 0;
      for await (const entry of reader.getEntriesGenerator()) {
        signal.throwIfAborted();
        if (entries.length === maxEntries) throw fail('too_many_archive_entries');
        const size = entry.uncompressedSize;
        if (!sizeOK(size) || (entry.directory && size !== 0)) throw fail('invalid_archive_size', undefined, [entry.filename]);
        if (size > maxBytes - declared) throw fail('archive_too_large');
        declared += size;
        entries.push(entry);
      }
      let expanded = 0;
      const countBytes = (length) => {
        if (length > maxBytes - expanded) throw fail('archive_too_large');
        expanded += length;
      };
      const backup = entries.some((entry) => entry.filename === backupManifest && !entry.directory);
      if (!restore && entries.some((entry) => reservedPath(entry.filename) || trashPath(entry.filename))) {
        throw fail('backup_restore_required');
      }
      if (restore && !backup && !entries.some((entry) => trashPath(entry.filename) && !entry.directory)) {
        throw fail('invalid_backup_manifest');
      }
      for (const entry of entries) {
        signal.throwIfAborted();
        const path = entry.directory ? entry.filename.replace(/\/$/, '') : entry.filename;
        const privatePath = reservedPath(path) || trashPath(path);
        const hashOfOriginal = restore && backup && originalHash(path);
        const assetPath = under('assets', path);
        const markdown = !assetPath && /\.(md|markdown)$/i.test(path);
        const target = !privatePath && !entry.directory && markdown ? path.replace(/\.markdown$/i, '.md') : path;
        paths(target, entry.directory, path);
        const type = entry.unixMode !== undefined ? entry.unixMode & 0xf000 : 0;
        if (entry.encrypted) throw fail('encrypted_archive_entry', undefined, [path]);
        if (type && type !== (entry.directory ? 0x4000 : 0x8000)) throw fail('invalid_archive_entry_type', undefined, [path]);
        if (entry.directory) {
          if (!privatePath && !assetPath) rows.push({ path, kind: 'folder' });
          else if (reservedPath(path) && path !== backupRoot && path !== backupRoot + '/records' &&
                   !(restore && backup && path === backupRoot + '/originals')) throw fail('reserved_archive_path', undefined, [path]);
          continue;
        }
        if (reservedPath(path) && !backupMetadata(path) && !hashOfOriginal) throw fail('reserved_archive_path', undefined, [path]);
        if (path === backupManifest && entry.uncompressedSize !== backupFormat.length) throw fail('invalid_backup_manifest');
        if (!hashOfOriginal && (privatePath || markdown)) {
          if (entry.uncompressedSize > maxArchiveTextBytes) throw fail('archive_text_too_large', undefined, [path]);
          const decoder = utf8();
          const hasher = window.sha256.create();
          const offset = textOffset;
          const sink = new WritableStream({
            async write(bytes) {
              countBytes(bytes.length);
              if (textOffset + bytes.length - offset > entry.uncompressedSize) throw fail('length_mismatch');
              decoder.decode(bytes, { stream: true });
              hasher.update(bytes);
              await textWriter.write(bytes);
              textOffset += bytes.length;
            },
            close() { decoder.decode(); },
          });
          await entry.getData(sink, { checkSignature: true, checkOverlappingEntry: true, signal });
          if (textOffset - offset !== entry.uncompressedSize) throw fail('length_mismatch');
          const hash = hasher.hex();
          if (path === backupManifest && hash !== markerHash()) throw fail('invalid_backup_manifest');
          rows.push({ path, target, kind: privatePath ? 'backup' : 'doc', raw: { offset, size: textOffset - offset, hash } });
        } else {
          const ext = extOf(path);
          const mime = mimeOf(ext);
          if (!hashOfOriginal && !/^(image|video|audio)\//.test(mime)) throw fail('invalid_archive_extension', undefined, [path]);
          const out = sinkFor(c, signal, entry.uncompressedSize, undefined, countBytes);
          let item;
          try {
            await entry.getData(out.sink, { checkSignature: true, checkOverlappingEntry: true, signal });
            item = out.finish(hashOfOriginal);
          } catch (error) {
            await out.discard().catch(() => {});
            throw error;
          }
          staged.push(item);
          const kind = hashOfOriginal ? 'original' : 'asset';
          rows.push({ path, kind, raw: { ...item, ext, mime, kind: hashOfOriginal ? 'zip' : 'asset',
            ...(hashOfOriginal ? { private: true } : {}) } });
        }
      }
      await textWriter.close();
      const textBlob = textPayload.finish();
      staged.push(textBlob);
      const redundant = await transact(['archives', 'access', 'objects'], 'readwrite', async (archives, access, objects) => {
        await lock(access, c);
        const duplicates = [];
        for (let index = 0; index < rows.length; index++) {
          const entry = rows[index];
          if (entry.kind === 'asset' || entry.kind === 'original') {
            const asset = entry.raw;
            const key = assetKey({ ...c, ...asset });
            const prior = await asked(objects.get(key));
            if (prior) {
              if (entry.kind === 'original') {
                if (prior.hash !== asset.hash || prior.ext !== 'zip' || prior.size !== asset.size || prior.kind !== 'zip') {
                  throw fail('invalid_archive_original', undefined, [entry.path]);
                }
                if (!prior.private) await asked(objects.put({ ...prior, private: true }));
              }
              duplicates.push(asset.blob);
            } else await asked(objects.put({ key, ...asset }));
            entry.asset = entry.kind === 'original' ? { hash: asset.hash, ext: 'zip', size: asset.size } : assetMeta(asset);
            delete entry.raw;
          }
          if (entry.raw) entry.raw.blob = textBlob.blob;
          archives.put({ key: key + ':' + index, ...entry });
        }
        const originalKey = assetKey({ ...c, ...original });
        const prior = await asked(objects.get(originalKey));
        if (prior) {
          duplicates.push(original.blob);
          if (restore && !prior.private) objects.put({ ...prior, private: true });
        } else objects.put({ key: originalKey, kind: 'zip', ...original, private: restore });
        archives.put({ key, type: 'import', count: rows.length, original: prior || original, restore, workspace_version, parts: 0, textBlob: textBlob.blob });
        const keepScratch = new Set(duplicates);
        for (const item of staged) if (!keepScratch.has(item.blob)) archives.delete(scratchKey(item.blob));
        return duplicates;
      });
      published = true;
      for (const blob of redundant) await dropBlob(blob).catch(() => {});
      picked.delete(c.source);
      return { manifest, remaining: rows.length, restore, workspace_version,
        ...(restore ? {} : { source: { sha256: original.hash, size: original.size, ext: 'zip' } }) };
    } finally {
      try { await reader?.close(); } finally {
        if (!published) {
          await textWriter.abort().catch(() => {});
          await textPayload.discard().catch(() => {});
          for (const { blob } of staged) await dropBlob(blob).catch(() => {});
        }
      }
    }
  });
  const zipPage = scoped(async (c, signal) => {
    for (const value of [c.limit, c.max_bytes]) {
      if (value !== undefined && (!sizeOK(value) || value === 0)) throw fail('invalid_archive_page');
    }
    const archive = await getArchive(c, 'import');
    const index = c.after === '' || c.after === undefined ? 0 : Number(c.after);
    if (!sizeOK(index) || index > archive.count) throw fail('invalid_archive_page');
    if (index === archive.count) return { items: [], next: '' };
    const paged = c.limit !== undefined && c.max_bytes !== undefined;
    const count = Math.min(archive.count - index, paged ? Math.min(c.limit, 64) : 1);
    const budget = paged ? Math.min(c.max_bytes, blockSize) : Infinity;
    const key = archiveKey(c);
    const rows = await transact(['archives', 'access'], 'readonly', async (archives, access) => {
      await lock(access, c);
      return Promise.all(Array.from({ length: count }, (_, offset) => asked(archives.get(key + ':' + (index + offset)))));
    });
    const items = [];
    const read = readBlocks(c, signal);
    let bytes = 0;
    for (const row of rows) {
      if (!row) throw fail('missing_archive');
      const { path, target = path, kind, asset, raw } = row;
      const carry = raw && (!c.metadata || path === backupManifest);
      const size = carry ? raw.size : 0;
      if (items.length && bytes + size > budget) break;
      signal.throwIfAborted();
      const content = carry ? await readBody(c, signal, openBlob(c, raw, signal, read), size, raw.hash) : undefined;
      const item = { path, kind, content, asset, ...(kind === 'doc' ? { target_path: target } : {}) };
      if (c.op_id && (kind === 'doc' || kind === 'folder')) {
        item.object_id = objectId(c.op_id, kind === 'doc' ? 'document' : 'folder', target);
        item.parents = [];
        const segments = target.split('/');
        for (let n = 1; n < segments.length; n++) {
          const parent = segments.slice(0, n).join('/');
          item.parents.push({ path: parent, object_id: objectId(c.op_id, 'folder', parent) });
        }
      }
      items.push(item);
      bytes += size;
    }
    const next = index + items.length;
    return { items, next: next < archive.count ? String(next) : '' };
  });
  const zipBegin = scoped(async (c, signal) => {
    const records = c.records === true;
    const manifest = (records ? 'zip:' : 'export:') + crypto.randomUUID();
    const key = archiveKey({ ...c, manifest });
    if (!records) {
      const job = await startExport(c, key);
      try {
        await transact(['archives', 'access'], 'readwrite', async (archives, access) => {
          await lock(access, c);
          signal.throwIfAborted();
          archives.put({ key, type: 'export', count: 0, page: c.page, generation: c.generation,
            backup: c.backup === true, name: c.name || 'Kozo.zip' });
          archives.put({ key: exportMarker(key), archive: key, page: c.page, generation: c.generation });
        });
        signal.throwIfAborted();
        return { manifest };
      } catch (error) {
        await finishExport(job);
        throw error;
      }
    }
    return transact(['archives', 'access', 'meta'], 'readwrite', async (archives, access, meta) => {
      await lock(access, c);
      const workspace_version = (await asked(meta.get(D.workspaceVersion(c.owner, c.ws))))?.value || 0;
      // Stages superseded in this window or invalidated by a visible change
      // cannot publish. This removes only their unpublished records.
      await D.cleanRecordStages(archives, c.owner, c.ws, (stage) => stage.page === c.page || stage.workspace_version !== workspace_version);
      archives.put({ key, type: 'import', count: 0, parts: 0, workspace_version, page: c.page, generation: c.generation });
      archives.put({ key: D.recordStage(key), archive: key, page: c.page, generation: c.generation, workspace_version });
      return { manifest, workspace_version };
    });
  });
  const zipAdd = scoped(async (c) => {
    if (!sizeOK(c.part)) throw fail('invalid_archive_part');
    const key = archiveKey(c);
    const digest = Array.isArray(c.records) ? window.sha256(JSON.stringify(c.records)) : '';
    return transact(['archives', 'access'], 'readwrite', async (archives, access) => {
      await lock(access, c);
      const archive = await asked(archives.get(key));
      if (archive?.type === 'import') {
        if (archive.page && (archive.page !== c.page || archive.generation !== c.generation)) throw fail('locked');
        if (!digest || c.part > archive.parts || (archive.completed && c.part === archive.parts) ||
            !c.records.every((r) => importOwnership(c, r))) throw fail('invalid_archive_part');
        const part = D.importPart(key, c.part);
        if (c.part < archive.parts) {
          const old = await asked(archives.get(part));
          if (!old || old.digest !== digest) throw fail('archive_part_conflict');
        } else {
          archives.put({ key: part, digest, records: c.records });
          archives.put({ ...archive, parts: archive.parts + 1 });
        }
        return { next_part: c.part + 1 };
      }
      if (archive?.type !== 'export' || c.part > archive.count || !Array.isArray(c.entries)) throw fail('invalid_archive_part');
      const job = exports.get(key);
      if (!job || archive.page !== c.page || archive.generation !== c.generation) throw fail('locked');
      for (const entry of c.entries) {
        const hash = originalHash(entry.path);
        if (reservedPath(entry.path) && (!archive.backup || !backupMetadata(entry.path) && !hash)) {
          throw fail('reserved_archive_path', undefined, [entry.path]);
        }
        if (hash) {
          if (entry.asset?.ext !== 'zip' || entry.asset.hash !== hash || !sizeOK(entry.asset.size) ||
              entry.kind === 'folder' || entry.text !== undefined) throw fail('invalid_archive_original', undefined, [entry.path]);
        } else if (entry.asset?.ext === 'zip') {
          throw fail('reserved_archive_path', undefined, [entry.path]);
        }
        if (entry.path === backupManifest && entry.text !== backupFormat) throw fail('invalid_backup_manifest');
      }
      const part = key + ':' + c.part;
      if (c.part < archive.count) {
        const old = await asked(archives.get(part));
        if (!old || JSON.stringify(old.entries) !== JSON.stringify(c.entries)) throw fail('archive_part_conflict');
      } else {
        if (job.saving) throw fail('archive_complete');
        archives.put({ key: part, entries: c.entries });
        archives.put({ ...archive, count: archive.count + 1 });
      }
      return { next_part: c.part + 1 };
    }).catch(async (error) => {
      const job = exports.get(key);
      if (job?.page === c.page && job.generation === c.generation && !job.saving) {
        await finishExport(job).catch(() => {});
      }
      throw error;
    });
  });
  const zipDiscard = scoped(async (c) => {
    if (typeof c.manifest !== 'string' || !c.manifest.startsWith('zip:')) throw fail('invalid_archive');
    const key = D.recordStage(archiveKey(c));
    await transact(['archives', 'access'], 'readwrite', async (archives, access) => {
      await lock(access, c);
      const stage = await asked(archives.get(key));
      if (!stage) return;
      if (stage.page !== c.page || stage.generation !== c.generation) throw fail('locked');
      D.dropRecordStage(archives, stage);
    });
    return {};
  });
  const zipParts = async function* (c, count) {
    for (let part = 0; part < count; part++) {
      const row = await transact(['archives', 'access'], 'readonly', async (archives, access) => {
        await lock(access, c);
        return asked(archives.get(archiveKey(c) + ':' + part));
      });
      if (!row) throw fail('missing_archive_part');
      yield* row.entries;
    }
  };
  const zipAsset = async (c, entry, required) => {
    const { hash: assetHash, ext } = entry.asset;
    const row = await find({ ...c, sha256: assetHash, ext }, required);
    if (!row) return row;
    const hash = originalHash(entry.path);
    if (hash) {
      if (row.kind !== 'zip' || row.ext !== 'zip' || row.hash !== hash || row.size !== entry.asset.size) {
        throw fail('invalid_archive_original', undefined, [entry.path]);
      }
    } else if (row.private || row.ext === 'zip') {
      throw fail('reserved_archive_path', undefined, [entry.path]);
    }
    return row;
  };
  const zipOriginalBytes = (c, row, signal) => {
    const digest = window.sha256.create();
    return openBlob(c, row, signal).pipeThrough(new TransformStream({
      transform(bytes, output) {
        digest.update(bytes);
        output.enqueue(bytes);
      },
      flush() {
        if (digest.hex() !== row.hash) throw fail('checksum_mismatch');
      },
    }), { signal });
  };
  const zipSave = staging(async (c, signal) => {
    const key = archiveKey(c);
    const job = exports.get(key);
    if (!job || job.page !== c.page || job.generation !== c.generation) throw fail('locked');
    if (job.saving) throw fail('archive_complete');
    job.saving = true;
    try {
      const archive = await getArchive(c, 'export');
      if (c.parts !== archive.count) throw fail('missing_archive_part');
      const paths = pathSet();
      const missing = [];
      let hasManifest = false;
      let hasOriginal = false;
      for await (const entry of zipParts(c, archive.count)) {
        const directory = entry.kind === 'folder';
        paths(entry.path, directory);
        if (entry.path === backupManifest) hasManifest = true;
        if (originalHash(entry.path)) hasOriginal = true;
        if (entry.asset) {
          const row = await zipAsset(c, entry, false);
          if (!row) missing.push(entry.path);
        } else if (!directory && typeof entry.text !== 'string') {
          missing.push(entry.path);
        }
      }
      if (hasOriginal && (!archive.backup || !hasManifest)) throw fail('invalid_backup_manifest');
      if (missing.length) throw fail('missing_entries', undefined, missing);
      const stage = sinkFor(c, signal);
      const writer = new zip.ZipWriter(stage.sink, { ...options, level: 0, zip64: true });
      try {
        for await (const entry of zipParts(c, archive.count)) {
          signal.throwIfAborted();
          if (entry.kind === 'folder') {
            await writer.add(entry.path + '/', undefined, { directory: true });
          } else {
            const row = entry.asset ? await zipAsset(c, entry, true) : null;
            const input = row ? {
              readable: originalHash(entry.path) ? zipOriginalBytes(c, row, signal) : openBlob(c, row, signal),
              size: row.size,
            } : new zip.TextReader(entry.text);
            await writer.add(entry.path, input, { signal });
          }
        }
        await writer.close();
        const output = stage.finish();
        // The download retains the immutable Blob handles independently of IDB.
        // No completed copy is kept alongside the user's saved file.
        const blocks = [];
        for (let index = 0; index * blockSize < output.size; index++) {
          signal.throwIfAborted();
          await verify(c);
          blocks.push(await D.block(output.blob, index));
        }
        await verify(c);
        signal.throwIfAborted();
        const file = new Blob(blocks, { type: 'application/zip' });
        if (file.size !== output.size) throw fail('length_mismatch');
        deliver(c, file, archive.name);
      } finally {
        await stage.discard().catch(() => {});
      }
      return {};
    } finally {
      await finishExport(job);
    }
  });
  const release = (url) => {
    URL.revokeObjectURL(url);
    clearTimeout(downloads.get(url)?.timeout);
    downloads.delete(url);
  };
  const deliver = (c, file, name) => {
    const url = URL.createObjectURL(file);
    const timeout = setTimeout(() => release(url), 60000);
    downloads.set(url, { owner: c.owner, ws: c.ws, timeout });
    const a = document.createElement('a');
    a.href = url;
    a.download = name;
    a.referrerPolicy = 'no-referrer';
    document.body.appendChild(a);
    a.click();
    a.remove();
  };
  const safeAssetName = (name, hash, ext) => {
    const raw = typeof name === 'string' ? name.replace(/[\\/:*?"<>|\x00-\x1f\x7f]/gu, '-').trim() : '';
    const cleaned = raw.replace(/^[.-]+|[.-]+$/g, '');
    if (!cleaned) return 'image-' + hash.slice(0, 8) + '.' + ext;
    return cleaned.toLowerCase().endsWith('.' + ext) ? cleaned : cleaned + '.' + ext;
  };
  const readAssetBlob = async (c, signal) => {
    if (!digestOK(c.hash) || !extensionOK(c.ext)) throw fail('invalid_source');
    const row = await find(c);
    if (row.private || row.ext === 'zip') throw fail('reserved_archive_path');
    const blocks = [];
    for (let index = 0; index * blockSize < row.size; index++) {
      signal.throwIfAborted();
      await verify(c);
      blocks.push(await D.block(row.blob, index));
    }
    await verify(c);
    signal.throwIfAborted();
    const blob = new Blob(blocks, { type: row.mime || mimeOf(row.ext) });
    if (blob.size !== row.size) throw fail('length_mismatch');
    return { row, blob };
  };
  const canvasToPng = (source, width, height) => new Promise((resolve, reject) => {
    if (!width || !height) { reject(fail('image_copy_failed')); return; }
    const canvas = typeof document !== 'undefined' && document.createElement ? document.createElement('canvas') : null;
    if (canvas) {
      canvas.width = width;
      canvas.height = height;
      const ctx = canvas.getContext('2d');
      if (!ctx) { reject(fail('image_copy_failed')); return; }
      ctx.drawImage(source, 0, 0, width, height);
      canvas.toBlob((out) => (out ? resolve(out) : reject(fail('image_copy_failed'))), 'image/png');
      return;
    }
    if (typeof OffscreenCanvas === 'function') {
      const off = new OffscreenCanvas(width, height);
      const ctx = off.getContext('2d');
      if (!ctx) { reject(fail('image_copy_failed')); return; }
      ctx.drawImage(source, 0, 0, width, height);
      off.convertToBlob({ type: 'image/png' }).then(resolve, () => reject(fail('image_copy_failed')));
      return;
    }
    reject(fail('image_copy_failed'));
  });
  const blobToPng = async (blob) => {
    if (blob.type === 'image/png') return blob;
    if (blob.type !== 'image/svg+xml' && typeof createImageBitmap === 'function') {
      const bitmap = await createImageBitmap(blob);
      try {
        return await canvasToPng(bitmap, bitmap.width, bitmap.height);
      } finally {
        bitmap.close?.();
      }
    }
    if (typeof Image === 'function' && typeof URL?.createObjectURL === 'function') {
      const url = URL.createObjectURL(blob);
      try {
        const img = await new Promise((resolve, reject) => {
          const el = new Image();
          el.onload = () => resolve(el);
          el.onerror = () => reject(fail('image_copy_failed'));
          el.src = url;
        });
        return await canvasToPng(img, img.naturalWidth || img.width, img.naturalHeight || img.height);
      } finally {
        URL.revokeObjectURL(url);
      }
    }
    throw fail('image_copy_failed');
  };
  const assetSave = scoped(async (c, signal) => {
    const { row, blob } = await readAssetBlob(c, signal);
    const name = safeAssetName(c.name, row.hash, row.ext);
    deliver(c, blob, name);
    return { name };
  });
  const assetCopy = (c) => {
    if (!c.ws) throw fail('locked');
    if (!digestOK(c.hash) || !extensionOK(c.ext)) throw fail('invalid_source');
    const clipboard = globalThis.navigator?.clipboard;
    const Item = globalThis.ClipboardItem;
    if (!clipboard?.write || typeof Item !== 'function') throw fail('clipboard_unavailable');
    // Call clipboard.write synchronously inside the user gesture before any await so Safari & Chrome
    // keep transient activation while IndexedDB reads and PNG conversion complete.
    const pngPromise = withScope(c, async (scopedC, signal) => {
      const { blob } = await readAssetBlob(scopedC, signal);
      return blobToPng(blob);
    });
    const writePromise = clipboard.write([new Item({ 'image/png': pngPromise })]);
    pngPromise.catch(() => {});
    return Promise.all([pngPromise, writePromise]).then(() => ({}));
  };
  const textSave = scoped(async (c) => {
    if (typeof c.text !== 'string') throw fail('invalid_text');
    deliver(c, new Blob([c.text], { type: 'text/markdown;charset=utf-8' }), c.name || 'Kozo.md');
    return {};
  });

  return {
    pick, revoke, cleanInterruptedStages,
    ops: { asset_stage: assetStage, asset_open: assetOpen, asset_send: assetSend, asset_save: assetSave,
      asset_copy: assetCopy, body_fetch: bodyFetch,
      text_read: textRead, text_save: textSave, zip_stage: zipStage, zip_page: zipPage, zip_begin: zipBegin,
      zip_add: zipAdd, zip_discard: zipDiscard, zip_save: zipSave },
  };
};
