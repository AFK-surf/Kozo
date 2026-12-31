// What the object store held at every moment, and which lines of the documents it lost. A document is a title, lines
// that each have a number of their own, and `end`. Whoever changes one keeps its lines, so a line that is in no file of
// its workspace any more is a line that Kozo lost, unless its trash was emptied.
import { sha } from './world.mjs';

const PREFIX = 'kozo/workspaces/';
export const linesOf = (text) => text.match(/^line \d+$/gm) ?? [];

export class Truth {
  constructor(world) {
    Object.assign(this, { world, workspaces: new Map(), ever: new Map(), gone: new Set() });
    world.stored = (key, body, by) => this.stored(key, body, by);
  }

  /**
   * `paths`: for each file its versions, `{ at, text, by }` with no text while it is not there. `places`: in how many files a
   * line is. `changed`: when each replica last put a line into a file or took it out of one.
   */
  of(id) {
    if (!this.workspaces.has(id)) this.workspaces.set(id, { id, paths: new Map(), places: new Map(), changed: new Map(), ops: [] });
    return this.workspaces.get(id);
  }

  stored(key, body, by) {
    const [, id, path] = /^kozo\/workspaces\/([^/]+)\/(.+\.md)$/.exec(key) ?? [];
    if (!id) return;
    const { now } = this.world.network;
    const ws = this.of(id), text = body?.toString() ?? null;
    if (!ws.paths.has(path)) ws.paths.set(path, [{ at: 0, text: null }]);
    const versions = ws.paths.get(path), old = versions.at(-1).text;
    if (old === text) return;
    versions.push({ at: now, text, by });
    const before = linesOf(old ?? ''), after = linesOf(text ?? '');
    for (const line of [...before.filter((l) => !after.includes(l)), ...after.filter((l) => !before.includes(l))]) {
      if (!ws.changed.has(line)) ws.changed.set(line, new Map());
      ws.changed.get(line).set(by, now);
    }
    for (const line of after) {
      ws.places.set(line, (ws.places.get(line) ?? 0) + 1);
      if (!this.ever.has(line)) this.ever.set(line, { path, at: now });
    }
    let lost = [];
    for (const line of before) {
      const left = ws.places.get(line) - 1;
      ws.places.set(line, left);
      if (!left) lost.push(line);
    }
    if (!lost.length) return;
    for (const line of lost) this.gone.add(line);
    const active = ws.ops.filter((op) => op.from <= now && op.to >= now);
    if (path.startsWith('.trash/') && active.some((op) => op.purge === true || path === `.trash/${op.purge}.md`)) return;
    // Kozo has no lock between replicas: of two that change one file at the same time the last one wins, which may show
    // only when the first has long answered. So a line may go when another replica wrote or moved that very line since the
    // first of what is at work at this one began.
    const since = Math.min(...active.filter((op) => op.ip === by).map((op) => op.from));
    if (!this.world.sticky) lost = lost.filter((line) => ![...ws.changed.get(line)].some(([ip, at]) => ip !== by && at >= since));
    if (!lost.length) return;
    this.world.problems.push(`${path} of ${id} lost ${lost.join(', ')} at ${now} when it was ${text === null ? 'deleted' : `replaced by ${JSON.stringify(text.slice(0, 200))}`}; by ${by}, at work: ${active.map((op) => `${op.what} at ${op.ip}`).join('; ')}`);
  }

  /** What was at `path` at some time from `from` to `to`; null for no file. */
  versions(id, path, from, to) {
    const all = this.of(id).paths.get(path) ?? [{ at: 0, text: null }];
    return all.filter((v, i) => v.at <= to && (all[i + 1]?.at ?? Infinity) >= from).map((v) => v.text);
  }

  text(id, path) { return this.of(id).paths.get(path)?.at(-1).text ?? null; }

  /** A folder move copies each file before removing the original. */
  copied(id, source, dest, op) {
    return this.of(id).paths.get(dest)?.some(({ at, text }) =>
      at >= op.from && at <= op.to && text !== null && this.versions(id, source, at, at).includes(text));
  }

  /** The files that are there: documents, or what is in the trash. */
  files(id, trash = false) {
    return [...this.of(id).paths].filter(([path, versions]) => versions.at(-1).text !== null && path.startsWith('.trash/') === trash).map(([path]) => path).sort();
  }

  /** Whether a request changed the workspace during `op`, or one that `which` picks. */
  busy(id, op, which = () => true) { return this.of(id).ops.some((o) => o !== op && o.from <= op.to && o.to >= op.from && which(o)); }

  /** Whether another replica changed the workspace during `op`. */
  contended(id, op) { return !this.world.sticky && this.busy(id, op, (o) => o.ip !== op.ip); }

  /** Whether another replica changed the file at `path` during `op`. */
  rivalled(id, op, path) {
    return Boolean(this.of(id).paths.get(path)?.some((v) => v.by !== op.ip && v.at >= op.from && v.at <= op.to));
  }

  had(id, path, rev) { return Boolean(this.of(id).paths.get(path)?.some((v) => v.text !== null && sha(v.text) === rev)); }

  folders(objects, id) {
    const start = `${PREFIX}${id}/`, found = new Set();
    for (const key of objects.keys()) {
      if (!key.startsWith(start)) continue;
      const parts = key.slice(start.length).split('/').slice(0, -1);
      if (parts[0] === 'assets' || parts.some((p) => p.startsWith('.'))) continue;
      for (; parts.length; parts.pop()) found.add(parts.join('/'));
    }
    return [...found].sort();
  }
}
