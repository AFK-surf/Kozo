package surf.afk.kozo;

import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;
import android.database.sqlite.SQLiteFullException;
import android.database.sqlite.SQLiteStatement;

import java.io.File;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

import surf.afk.kozo.net.Json;
import surf.afk.kozo.net.LocalStore;
import surf.afk.kozo.net.LegacyStore;
import surf.afk.kozo.net.Paths;
import surf.afk.kozo.net.ReplicaArchive;

/** The app's durable store. The bridge calls this on its serial worker. */
final class SqliteLocalStore implements LocalStore, AutoCloseable {
    private final File root;
    private final LegacyStore legacy;
    private SQLiteDatabase db;

    SqliteLocalStore(File root) {
        this.root = root;
        this.legacy = new LegacyStore(root);
    }

    private void openDatabase() throws IOException {
        if (db != null && db.isOpen()) return;
        db = null;
        if (!root.isDirectory() && !root.mkdirs() && !root.isDirectory()) throw new IOException("store directory");
        File dbFile = new File(root, "copy.sqlite3");
        // Quarantine corrupt database files (including journal/WAL sidecars) instead of SQLite's default silent deletion.
        android.database.DatabaseErrorHandler handler = corruptObj -> {
            String path = corruptObj.getPath();
            try { if (corruptObj.isOpen()) corruptObj.close(); } catch (RuntimeException ignored) {}
            long stamp = System.currentTimeMillis();
            for (String suffix : new String[]{"", "-journal", "-wal", "-shm"}) {
                try {
                    File f = new File(path + suffix);
                    if (f.exists()) f.renameTo(new File(path + ".corrupt-" + stamp + suffix));
                } catch (RuntimeException ignored) {}
            }
        };
        SQLiteDatabase connection = SQLiteDatabase.openDatabase(
                dbFile.getPath(), null, SQLiteDatabase.OPEN_READWRITE | SQLiteDatabase.CREATE_IF_NECESSARY, handler);
        try {
            connection.execSQL("PRAGMA synchronous=FULL");
            connection.execSQL("CREATE TABLE IF NOT EXISTS owners(owner TEXT PRIMARY KEY, seq INTEGER NOT NULL)");
            connection.execSQL("CREATE TABLE IF NOT EXISTS docs(owner TEXT NOT NULL, key TEXT NOT NULL, seq INTEGER NOT NULL, deleted INTEGER NOT NULL, dirty INTEGER NOT NULL, updated INTEGER NOT NULL, head TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY(owner,key))");
            connection.execSQL("CREATE TABLE IF NOT EXISTS folders(owner TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY(owner,key))");
            connection.execSQL("CREATE TABLE IF NOT EXISTS sessions(key TEXT PRIMARY KEY, value TEXT NOT NULL)");
            connection.execSQL("CREATE TABLE IF NOT EXISTS claims(source TEXT NOT NULL, ws TEXT NOT NULL, owner TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY(source,ws))");
            connection.execSQL("CREATE TABLE IF NOT EXISTS archive_receipts(owner TEXT NOT NULL, ws TEXT NOT NULL, manifest TEXT NOT NULL, version INTEGER NOT NULL, parts INTEGER NOT NULL, committed INTEGER NOT NULL, seqs TEXT NOT NULL, commit_digest TEXT NOT NULL DEFAULT '', PRIMARY KEY(owner,ws,manifest))");
            migrateArchiveReceipts(connection);
            db = connection;
        } catch (RuntimeException e) {
            connection.close();
            throw e;
        }
    }

    private static void migrateArchiveReceipts(SQLiteDatabase connection) {
        connection.beginTransaction();
        try {
            boolean digest = false;
            try (Cursor columns = connection.rawQuery("PRAGMA table_info(archive_receipts)", null)) {
                while (columns.moveToNext()) {
                    if ("commit_digest".equals(columns.getString(1))) digest = true;
                }
            }
            if (!digest) connection.execSQL("ALTER TABLE archive_receipts ADD COLUMN commit_digest TEXT NOT NULL DEFAULT ''");
            connection.setTransactionSuccessful();
        } finally {
            connection.endTransaction();
        }
    }

    @Override public synchronized String answer(String arg) {
        long id = 0;
        try {
            Object question = Json.parse(arg);
            id = Json.num(question, "id", 0);
            openDatabase();
            String reply;
            Exception primary = null;
            db.beginTransaction();
            try {
                reply = run(id, question);
                db.setTransactionSuccessful();
            } catch (IOException | RuntimeException failure) {
                primary = failure;
                throw failure;
            } finally {
                try {
                    db.endTransaction();
                } catch (RuntimeException failure) {
                    // SQLite can already have rolled back on SQLITE_FULL.
                    if (primary == null) throw failure;
                    primary.addSuppressed(failure);
                }
            }
            if (question instanceof Map && ((Map<?, ?>) question).containsKey("import") && Json.bool(Json.parse(reply), "ok")) {
                try {
                    Object archive = ((Map<?, ?>) question).get("import");
                    ReplicaArchive.discardRecords(ReplicaArchive.importDirectory(root, Json.str(question, "owner"),
                            Json.str(question, "ws"), Json.str(archive, "manifest")));
                } catch (IOException | RuntimeException ignored) {
                    // A committed receipt remains valid if staging cleanup must wait for the next unlock.
                }
            }
            return reply;
        } catch (SQLiteFullException e) {
            return Json.object("store", id, "ok", false, "error", "quota");
        } catch (android.database.sqlite.SQLiteException e) {
            close();
            return Json.object("store", id, "ok", false, "error", "storage", "detail", e.getMessage());
        } catch (IOException | RuntimeException e) {
            return Json.object("store", id, "ok", false, "error", "storage", "detail", e.getMessage());
        }
    }

    @Override public synchronized void close() {
        if (db != null) db.close();
        db = null;
    }

    private String run(long id, Object c) throws IOException {
        String key = Json.str(c, "key");
        String owner = Json.str(c, "owner");
        switch (Json.str(c, "op")) {
            case "guest_list":
                return guests(id, owner);
            case "guest_prepare":
            case "guest_publish":
                return claim(id, c, owner);
            case "session": {
                try (Cursor row = db.rawQuery("SELECT value FROM sessions WHERE key=?", new String[]{key})) {
                    String value = row.moveToFirst() ? row.getString(0) : legacy.session(key);
                    return Json.object("store", id, "ok", true, "value", value);
                }
            }
            case "keep_session":
                db.execSQL("INSERT OR REPLACE INTO sessions VALUES(?,?)", new Object[]{key, Json.str(c, "value")});
                break;
            case "open":
                migrate(owner);
                Object omit = c instanceof Map ? ((Map<?, ?>) c).get("omit") : null;
                return book(id, owner, Json.str(c, "ws"), omit instanceof List ? (List<?>) omit : java.util.Collections.emptyList());
            case "get": {
                owner = recordOwner(key);
                migrate(owner);
                Row r = claimed(owner, key) ? null : load(owner, key);
                long expected = Json.num(c, "seq", -1);
                if (expected >= 0 && expected != (r == null ? 0 : r.seq)) {
                    return Json.object("store", id, "ok", false, "error", "view_changed");
                }
                return Json.object("store", id, "ok", true, "doc", r == null || r.deleted ? null : new Json.Raw(r.json()));
            }
            case "workspace_version": {
                String ws = Json.str(c, "ws");
                String manifest = Json.str(c, "manifest");
                if (!manifest.isEmpty()) {
                    try (Cursor receipt = db.rawQuery("SELECT 1 FROM archive_receipts WHERE owner=? AND ws=? AND manifest=?",
                            new String[]{owner, ws, manifest})) {
                        return Json.object("store", id, "ok", true, "archive_committed", receipt.moveToFirst());
                    }
                }
                return Json.object("store", id, "ok", true, "workspace_version", workspaceVersion(owner, ws));
            }
            case "commit": {
                Object archive = c instanceof Map ? ((Map<?, ?>) c).get("import") : null;
                List<?> puts = list(c, "put"), deletes = list(c, "del");
                return archive == null ? commit(id, puts, deletes) : importArchive(id, owner, Json.str(c, "ws"), Json.str(c, "generation"), archive, puts, deletes);
            }
            default:
                throw new IOException("unknown store operation");
        }
        return Json.object("store", id, "ok", true);
    }

    private void migrate(String owner) throws IOException {
        if (owner.isEmpty()) throw new IOException("missing owner");
        try (Cursor row = db.rawQuery("SELECT seq FROM owners WHERE owner=?", new String[]{owner})) {
            if (row.moveToFirst()) return;
        }
        long[] seq = {0};
        legacy.readOwner(owner, (key, originalSeq, dirty, updated, head, body) -> {
            put(owner, key, new Row(originalSeq, false, dirty, updated, head, body));
            seq[0] = Math.max(seq[0], originalSeq);
        }, (key, value) -> putFolder(owner, key, value));
        db.execSQL("INSERT INTO owners VALUES(?,?)", new Object[]{owner, seq[0]});
    }

    private void putFolder(String owner, String key, String value) {
        db.execSQL("INSERT OR REPLACE INTO folders VALUES(?,?,?)", new Object[]{owner, key, value});
    }

    private String book(long id, String owner, String ws, List<?> omit) {
        List<String> docs = new ArrayList<>();
        Set<?> excluded = new HashSet<>(omit);
        String base = owner + (ws.isEmpty() ? "" : "/" + Paths.encode(ws));
        String prefix = base + "/";
        String upper = base + "0";
        String sql = "SELECT key,seq,deleted,dirty,updated FROM docs WHERE owner=? AND deleted=0 AND key>=? AND key<? ORDER BY key";
        try (Cursor rows = db.rawQuery(sql, new String[]{owner, prefix, upper});
             SQLiteStatement head = field("head");
             SQLiteStatement body = field("body")) {
            while (rows.moveToNext()) {
                String key = rows.getString(0);
                if (!key.startsWith(prefix)) throw new IllegalStateException("invalid stored owner");
                if (excluded.contains(workspace(owner, key))) continue;
                boolean withBody = syncKey(key) ? key.endsWith("/%00sync%2Fspace") : rows.getInt(3) != 0;
                if (!claimed(owner, key)) docs.add(row(rows, key, query(head, owner, key), withBody ? query(body, owner, key) : "").json());
            }
        }
        List<String> folders = new ArrayList<>();
        try (Cursor rows = db.rawQuery("SELECT key,value FROM folders WHERE owner=? AND key>=? AND key<? ORDER BY key", new String[]{owner, prefix, upper})) {
            while (rows.moveToNext()) {
                String key = rows.getString(0);
                if (!excluded.contains(workspace(owner, key))) folders.add(Json.object("key", key, "value", rows.getString(1)));
            }
        }
        return Json.object("store", id, "ok", true, "docs", array(docs), "folders", array(folders));
    }

    private long workspaceVersion(String owner, String ws) throws IOException {
        if (ws.isEmpty()) throw new IOException("invalid workspace");
        migrate(owner);
        String space = owner + "/" + Paths.encode(ws);
        try (SQLiteStatement select = db.compileStatement("SELECT COALESCE(MAX(seq),0) FROM docs WHERE owner=? AND key>=? AND key<?")) {
            select.bindString(1, owner);
            select.bindString(2, space + "/");
            select.bindString(3, space + "0");
            return select.simpleQueryForLong();
        }
    }

    private String importArchive(long id, String owner, String ws, String generation, Object archive, List<?> puts, List<?> deletes) throws IOException {
        String manifest = Json.str(archive, "manifest");
        long version = Json.num(archive, "workspace_version", -1);
        long parts = Json.num(archive, "parts", -1);
        File directory = ReplicaArchive.importDirectory(root, owner, ws, manifest);
        if (ws.isEmpty() || parts < 0 || parts >= Integer.MAX_VALUE || version < 0) throw new IOException("invalid_archive");
        String digest = ReplicaArchive.directDigest(puts, deletes);
        try (Cursor receipt = db.rawQuery("SELECT version,parts,committed,seqs,commit_digest FROM archive_receipts WHERE owner=? AND ws=? AND manifest=?",
                new String[]{owner, ws, manifest})) {
            if (receipt.moveToFirst()) {
                if (receipt.getLong(0) != version || receipt.getLong(1) != parts) throw new IOException("archive_part_conflict");
                String original = receipt.getString(4);
                boolean same = original.isEmpty()
                        ? matchesLegacyReceipt(owner, ws, version, puts, deletes, receipt.getString(3))
                        : original.equals(digest);
                if (!same) return Json.object("store", id, "ok", false, "error", "archive_commit_conflict");
                return Json.object("store", id, "ok", true, "seqs", new Json.Raw(receipt.getString(3)),
                        "import", new Json.Raw(Json.object("manifest", manifest, "workspace_version", receipt.getLong(2))));
            }
        }
        Object frozen = ReplicaArchive.frozenImport(directory);
        if (!ReplicaArchive.withinGeneration(frozen, generation)) return Json.object("store", id, "ok", false, "error", "locked");
        if (Json.num(frozen, "workspace_version", -1) != version || workspaceVersion(owner, ws) != version ||
                (Json.bool(frozen, "restore") && version != 0)) {
            return Json.object("store", id, "ok", false, "error", "view_changed");
        }
        if (!new File(directory, "ready").isFile() || new File(directory, "part-" + parts).exists()) throw new IOException("invalid_archive_parts");

        Set<String> keys = new HashSet<>(), owners = new HashSet<>();
        List<String> clashes = new ArrayList<>();
        String prefix = owner + "/" + Paths.encode(ws) + "/";
        for (List<?> direct : Arrays.asList(puts, deletes)) {
            validateChanges(direct, keys, owners, clashes, prefix);
        }
        for (long part = 0; part < parts; part++) {
            validateChanges(ReplicaArchive.importRecords(directory, part), keys, owners, clashes, prefix);
        }
        if (!clashes.isEmpty()) return Json.object("store", id, "ok", false, "clash", array(clashes));

        Map<String, String> changed = new LinkedHashMap<>();
        List<Long> seqs = new ArrayList<>();
        writeChanges(puts, deletes, changed, seqs);
        for (long part = 0; part < parts; part++) {
            writeChanges(ReplicaArchive.importRecords(directory, part), java.util.Collections.emptyList(), changed, null);
        }
        long committed = workspaceVersion(owner, ws);
        if (committed <= 0) throw new IOException("empty_archive");
        db.execSQL("INSERT INTO archive_receipts(owner,ws,manifest,version,parts,committed,seqs,commit_digest) VALUES(?,?,?,?,?,?,?,?)",
                new Object[]{owner, ws, manifest, version, parts, committed, seqs.toString(), digest});
        return Json.object("store", id, "ok", true, "seqs", new Json.Raw(seqs.toString()),
                "import", new Json.Raw(Json.object("manifest", manifest, "workspace_version", committed)),
                "changes", array(new ArrayList<>(changed.values())));
    }

    private boolean matchesLegacyReceipt(String owner, String ws, long version, List<?> puts, List<?> deletes,
                                         String committedSeqs) {
        Object parsed = Json.parse(committedSeqs);
        if (!deletes.isEmpty() || !(parsed instanceof List<?> seqs) || seqs.size() != puts.size()) return false;
        String prefix = owner + "/" + Paths.encode(ws) + "/";
        for (int index = 0; index < puts.size(); index++) {
            Object put = puts.get(index);
            String key = Json.str(put, "key");
            long expected = Json.num(put, "seq", -1);
            if (!key.startsWith(prefix) || !syncKey(key) || expected < 0 || expected > version) return false;
            Row row = load(owner, key);
            if (!(seqs.get(index) instanceof Number received) || row == null || row.deleted || row.seq != received.longValue()
                    || row.dirty != Json.bool(put, "dirty") || row.updated != Json.num(put, "updated", 0)
                    || !row.head.equals(Json.str(put, "head")) || !row.body.equals(Json.str(put, "body"))) return false;
        }
        return true;
    }

    private String commit(long id, List<?> puts, List<?> deletes) throws IOException {
        Set<String> keys = new HashSet<>(), owners = new HashSet<>();
        List<String> clashes = new ArrayList<>();
        for (List<?> changes : Arrays.asList(puts, deletes)) {
            validateChanges(changes, keys, owners, clashes, "");
        }
        if (!clashes.isEmpty()) return Json.object("store", id, "ok", false, "clash", array(clashes));
        List<Long> seqs = new ArrayList<>();
        Map<String, String> changed = new LinkedHashMap<>();
        writeChanges(puts, deletes, changed, seqs);
        return Json.object("store", id, "ok", true, "seqs", new Json.Raw(seqs.toString()), "changes", array(new ArrayList<>(changed.values())));
    }

    private void validateChanges(List<?> changes, Set<String> keys, Set<String> owners, List<String> clashes, String prefix) throws IOException {
        for (Object change : changes) {
            String key = Json.str(change, "key");
            String owner = recordOwner(key);
            if (!prefix.isEmpty() && (!key.startsWith(prefix) || !syncKey(key))) throw new IOException("invalid archive record");
            if (!keys.add(key)) throw new IOException("duplicate key");
            if (owners.add(owner)) migrate(owner);
            if (claimed(owner, key)) throw new IOException("workspace_claimed");
            if (Json.num(change, "seq", -1) != rowVersion(owner, key)) {
                Row actual = load(owner, key);
                clashes.add(actual == null ? new Row(0, true, false, 0, "", "").json(key) : actual.json(key));
            }
        }
    }

    private long rowVersion(String owner, String key) {
        try (SQLiteStatement select = db.compileStatement("SELECT COALESCE((SELECT seq FROM docs WHERE owner=? AND key=?),0)")) {
            select.bindString(1, owner);
            select.bindString(2, key);
            return select.simpleQueryForLong();
        }
    }

    private void writeChanges(List<?> puts, List<?> deletes, Map<String, String> changed, List<Long> seqs) throws IOException {
        for (Object change : puts) {
            String key = Json.str(change, "key");
            String owner = recordOwner(key);
            long seq = next(owner);
            put(owner, key, new Row(seq, false, Json.bool(change, "dirty"), Json.num(change, "updated", 0),
                    Json.str(change, "head"), Json.str(change, "body")));
            if (seqs != null) seqs.add(seq);
            changed(changed, owner, key, seq);
        }
        for (Object change : deletes) {
            String key = Json.str(change, "key");
            String owner = recordOwner(key);
            long seq = next(owner);
            put(owner, key, new Row(seq, true, false, 0, "", ""));
            changed(changed, owner, key, seq);
        }
    }

    private static void changed(Map<String, String> changes, String owner, String key, long seq) {
        if (!syncKey(key)) return;
        String ws = workspace(owner, key);
        changes.put(owner + "/" + ws, Json.object("owner", owner, "ws", ws, "seq", seq));
    }

    private static String guestOwner(String owner) throws IOException {
        int slash = owner.indexOf('/');
        if (slash <= 0 || owner.endsWith("/local")) throw new IOException("invalid claimant");
        return owner.substring(0, slash) + "/local";
    }

    private String guests(long id, String owner) throws IOException {
        String source = guestOwner(owner);
        migrate(source);
        List<String> out = new ArrayList<>();
        try (Cursor rows = db.rawQuery("SELECT key,seq FROM docs WHERE owner=? AND deleted=0 AND substr(key,-16)='/%00sync%2Fspace'",
                new String[]{source}); SQLiteStatement body = field("body")) {
            while (rows.moveToNext()) {
                String key = rows.getString(0);
                if (claimed(source, key)) continue;
                Object space = Json.parse(query(body, source, key));
                if (unbound(space)) out.add(Json.object("ws", workspace(source, key), "name", Json.str(space, "name"), "seq", rows.getLong(1)));
            }
        }
        return Json.object("store", id, "ok", true, "guests", array(out));
    }

    private String claim(long id, Object q, String owner) throws IOException {
        String source = guestOwner(owner);
        String ws = Json.str(q, "ws");
        long selected = Json.num(q, "seq", -1);
        if (!ws.matches("local_[0-9a-f-]{36}") || selected <= 0) throw new IOException("invalid guest workspace");
        try (Cursor row = db.rawQuery("SELECT owner,seq FROM claims WHERE source=? AND ws=?", new String[]{source, ws})) {
            if (row.moveToFirst()) {
                if (!row.getString(0).equals(owner) || row.getLong(1) != selected) throw new IOException("workspace_claimed");
                return Json.object("store", id, "ok", true, "ws", ws, "claimed", true);
            }
        }
        migrate(source);
        migrate(owner);
        String localPrefix = source + "/" + ws + "/";
        String targetPrefix = owner + "/" + ws + "/";
        Row space = load(source, localPrefix + "%00sync%2Fspace");
        if (space == null || space.deleted || space.seq != selected || !unbound(Json.parse(space.body))) {
            throw new IOException("guest_changed");
        }
        if (exists("SELECT 1 FROM docs WHERE owner=? AND substr(key,1,length(?))=? LIMIT 1",
                new String[]{owner, targetPrefix, targetPrefix})) throw new IOException("guest_destination_exists");
        if (exists("SELECT 1 FROM docs WHERE owner=? AND substr(key,1,length(?))=? AND instr(key,'/%00sync%2Fbatch')>0 AND deleted=0 LIMIT 1",
                new String[]{source, localPrefix, localPrefix})) throw new IOException("guest_in_flight");
        long proof = sequence(source);
        if (Json.str(q, "op").equals("guest_prepare")) {
            return Json.object("store", id, "ok", true, "proof", proof);
        }
        if (Json.num(q, "proof", -1) != proof) throw new IOException("guest_changed");
        long base = sequence(owner);
        db.execSQL("INSERT INTO docs SELECT ?, ? || substr(key,length(?)+1),seq+?,deleted,dirty,updated,head,body FROM docs WHERE owner=? AND substr(key,1,length(?))=?",
                new Object[]{owner, targetPrefix, localPrefix, base, source, localPrefix, localPrefix});
        db.execSQL("UPDATE owners SET seq=? WHERE owner=?", new Object[]{base + proof, owner});
        db.execSQL("INSERT INTO claims VALUES(?,?,?,?)", new Object[]{source, ws, owner, selected});
        return Json.object("store", id, "ok", true, "ws", ws);
    }

    private boolean claimed(String owner, String key) {
        return owner.endsWith("/local") && exists("SELECT 1 FROM claims WHERE source=? AND ws=?",
                new String[]{owner, workspace(owner, key)});
    }

    private static String workspace(String owner, String key) {
        int from = owner.length() + 1;
        int end = key.indexOf('/', from);
        return end < 0 ? "" : key.substring(from, end);
    }

    private boolean exists(String sql, String[] values) {
        try (Cursor row = db.rawQuery(sql, values)) {
            return row.moveToFirst();
        }
    }

    private static boolean unbound(Object body) {
        return body instanceof Map && Json.str(body, "server_id").isEmpty() && Json.num(body, "batch_id", 0) == 0;
    }

    private long sequence(String owner) {
        try (Cursor row = db.rawQuery("SELECT seq FROM owners WHERE owner=?", new String[]{owner})) {
            if (!row.moveToFirst()) throw new IllegalStateException("owner missing");
            return row.getLong(0);
        }
    }

    private long next(String owner) {
        db.execSQL("UPDATE owners SET seq=seq+1 WHERE owner=?", new Object[]{owner});
        return sequence(owner);
    }

    private void put(String owner, String key, Row r) {
        db.execSQL("INSERT OR REPLACE INTO docs VALUES(?,?,?,?,?,?,?,?)",
                new Object[]{owner, key, r.seq, r.deleted ? 1 : 0, r.dirty ? 1 : 0, r.updated, r.head, r.body});
    }

    private Row load(String owner, String key) {
        try (Cursor rows = db.rawQuery("SELECT key,seq,deleted,dirty,updated FROM docs WHERE owner=? AND key=?",
                new String[]{owner, key})) {
            if (!rows.moveToFirst()) return null;
            try (SQLiteStatement head = field("head"); SQLiteStatement body = field("body")) {
                return row(rows, key, query(head, owner, key), query(body, owner, key));
            }
        }
    }

    // A single-column statement reads TEXT directly, without Android's CursorWindow row-size limit.
    private SQLiteStatement field(String column) {
        return db.compileStatement("SELECT " + column + " FROM docs WHERE owner=? AND key=?");
    }

    private static String query(SQLiteStatement statement, String owner, String key) {
        statement.bindString(1, owner);
        statement.bindString(2, key);
        return statement.simpleQueryForString();
    }

    private static Row row(Cursor r, String key, String head, String body) {
        return new Row(r.getLong(1), r.getInt(2) != 0, r.getInt(3) != 0, r.getLong(4), head, body, key);
    }

    private static boolean syncKey(String key) {
        int workspaceEnd = key.indexOf('/', LegacyStore.ownerOf(key).length() + 1);
        return workspaceEnd >= 0 && key.startsWith("%00sync%2F", workspaceEnd + 1);
    }

    private static final class Row {
        final long seq, updated;
        final boolean deleted, dirty;
        final String head, body, key;

        Row(long seq, boolean deleted, boolean dirty, long updated, String head, String body) {
            this(seq, deleted, dirty, updated, head, body, "");
        }

        Row(long seq, boolean deleted, boolean dirty, long updated, String head, String body, String key) {
            this.seq = seq;
            this.deleted = deleted;
            this.dirty = dirty;
            this.updated = updated;
            this.head = head;
            this.body = body;
            this.key = key;
        }

        String json() {
            return json(key);
        }

        String json(String recordKey) {
            return Json.object("key", recordKey, "seq", seq, "dirty", dirty, "updated", updated, "head", head, "body", body);
        }
    }

    private static String recordOwner(String key) throws IOException {
        String owner = LegacyStore.ownerOf(key);
        if (owner.isEmpty() || owner.equals(key)) throw new IOException("invalid record key");
        return owner;
    }

    private static List<?> list(Object object, String key) throws IOException {
        Object value = object instanceof Map ? ((Map<?, ?>) object).get(key) : null;
        if (!(value instanceof List)) throw new IOException("invalid changes");
        return (List<?>) value;
    }

    private static Json.Raw array(List<String> values) {
        return new Json.Raw("[" + String.join(",", values) + "]");
    }
}
