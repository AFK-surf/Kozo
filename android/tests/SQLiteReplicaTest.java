package surf.afk.kozo;

import android.database.sqlite.SQLiteDatabase;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import surf.afk.kozo.net.Json;
import surf.afk.kozo.net.LocalStore;
import surf.afk.kozo.net.LegacyStore;
import surf.afk.kozo.net.ReplicaArchive;

/** Run with Android's app_process, so the test exercises the same system SQLite as the app. */
public final class SQLiteReplicaTest {
    private static final String OWNER = "https%3A%2F%2Fexample.test/usr_1";
    private static final String KEY = OWNER + "/ws_1/draft.md";
    private static final String LARGE = "# 原稿😀\r\n".repeat(400_000);

    private static void check(boolean ok, String name) {
        if (!ok) throw new AssertionError(name);
    }

    private static Object ask(LocalStore store, String op, String member, String value) {
        return Json.parse(store.answer(Json.object("id", 1, "op", op, member, value)));
    }

    private static String doc(String key, long seq, boolean dirty, String body) {
        return Json.object("key", key, "seq", seq, "dirty", dirty, "head", "{}", "body", body);
    }

    private static Object commit(LocalStore store, String puts, String deletes) {
        return Json.parse(store.answer(Json.object("id", 2, "op", "commit", "put", new Json.Raw("[" + puts + "]"),
                "del", new Json.Raw("[" + deletes + "]"))));
    }

    private static Object get(LocalStore store, String key) {
        return ((Map<?, ?>) ask(store, "get", "key", key)).get("doc");
    }

    private static void write(File directory, String name, String content) throws Exception {
        Files.write(new File(directory, name).toPath(), content.getBytes(StandardCharsets.UTF_8));
    }

    private static void archiveTransaction(File root) throws Exception {
        String ws = "ws_archive";
        String a = OWNER + "/" + ws + "/%00sync%2Fdoc%2Fa";
        String b = OWNER + "/" + ws + "/%00sync%2Fdoc%2Fb";
        String other = OWNER + "/" + ws + "/%00sync%2Fdoc%2Fother";
        String manifest = "zip:cbc41bf8-34a0-45cc-98d2-04e70b9bc5c7";
        File archive = ReplicaArchive.importDirectory(root, OWNER, ws, manifest);
        check(archive.mkdirs(), "fresh archive");
        try (SQLiteDatabase old = SQLiteDatabase.openOrCreateDatabase(new File(root, "copy.sqlite3"), null)) {
            old.execSQL("CREATE TABLE archive_receipts(owner TEXT NOT NULL, ws TEXT NOT NULL, manifest TEXT NOT NULL, version INTEGER NOT NULL, parts INTEGER NOT NULL, committed INTEGER NOT NULL, seqs TEXT NOT NULL, PRIMARY KEY(owner,ws,manifest))");
        }
        write(archive, "import", Json.object("workspace_version", 0, "restore", false));
        write(archive, "ready", "2");
        write(archive, "part-0", "[" + doc(a, 0, true, "原件 A\r\n") + "]");
        write(archive, "part-1", "[" + doc(b, 0, true, "原件 B\r\n") + "]");
        String request = Json.object("op", "commit", "owner", OWNER, "ws", ws, "put", new Json.Raw("[]"), "del", new Json.Raw("[]"),
                "import", new Json.Raw(Json.object("manifest", manifest, "parts", 2, "workspace_version", 0)));
        try (SqliteLocalStore store = new SqliteLocalStore(root)) {
            check(get(store, a) == null && get(store, b) == null, "archive parts are not visible");
            try (SQLiteDatabase db = SQLiteDatabase.openDatabase(new File(root, "copy.sqlite3").getPath(), null, SQLiteDatabase.OPEN_READWRITE)) {
                db.execSQL("CREATE TRIGGER stop_archive BEFORE INSERT ON docs WHEN NEW.key LIKE '%2Fb' BEGIN SELECT RAISE(ABORT,'stop archive'); END");
                Object failure = Json.parse(store.answer(request));
                check(!Json.bool(failure, "ok") && Json.str(failure, "detail").contains("stop archive"), "SQLite rejects second archive page");
                check(get(store, a) == null && get(store, b) == null, "rollback spans archive pages");
                db.execSQL("DROP TRIGGER stop_archive");
            }
            Object finished = Json.parse(store.answer(request));
            check(Json.bool(finished, "ok"), "archive successfully published");
            Object receipt = ((Map<?, ?>) finished).get("import");
            check(Json.num(receipt, "workspace_version", 0) > 0, "publish version");
            try (SqliteLocalStore reopened = new SqliteLocalStore(root)) {
                check(receipt.equals(((Map<?, ?>) Json.parse(reopened.answer(request))).get("import")), "receipt survives close and reopen");
                check("原件 B\r\n".equals(Json.str(get(reopened, b), "body")), "original survives close and reopen");
                String stagedPut = "zip:cbc41bf8-34a0-45cc-98d2-04e70b9bc5c9";
                File update = ReplicaArchive.importDirectory(root, OWNER, ws, stagedPut);
                check(update.mkdirs(), "update stage");
                long oldVersion = Json.num(receipt, "workspace_version", -1);
                long oldSeq = Json.num(get(reopened, a), "seq", -1);
                write(update, "import", Json.object("workspace_version", oldVersion, "records", true, "generation", "test-generation"));
                write(update, "ready", "0");
                write(update, "part-0", "[" + doc(a, oldSeq, true, "新正文\r\n") + "]");
                Json.Raw commitParts = new Json.Raw(Json.object("manifest", stagedPut, "parts", 1, "workspace_version", oldVersion));
                String wrong = Json.object("op", "commit", "owner", OWNER, "ws", ws, "generation", "wrong-generation",
                        "put", new Json.Raw("[]"), "del", new Json.Raw("[]"), "import", commitParts);
                check(Json.str(Json.parse(reopened.answer(wrong)), "error").equals("locked"), "another generation cannot publish");
                String duplicate = Json.object("op", "commit", "owner", OWNER, "ws", ws, "generation", "test-generation",
                        "put", new Json.Raw("[]"), "del", new Json.Raw("[" + doc(a, oldSeq, false, "") + "]"), "import", commitParts);
                check(!Json.bool(Json.parse(reopened.answer(duplicate)), "ok") &&
                      "原件 A\r\n".equals(Json.str(get(reopened, a), "body")), "duplicate direct and staged key rolls back");
                String direct = OWNER + "/" + ws + "/%00sync%2Fdoc%2Fdirect";
                String publish = Json.object("op", "commit", "owner", OWNER, "ws", ws, "generation", "test-generation",
                        "put", new Json.Raw("[" + doc(direct, 0, false, "direct") + "]"), "del", new Json.Raw("[]"), "import", commitParts);
                Map<?, ?> published = (Map<?, ?>) Json.parse(reopened.answer(publish));
                check(Json.bool(published, "ok") && ((List<?>) published.get("seqs")).size() == 1, "only direct sequence returned");
                check("新正文\r\n".equals(Json.str(get(reopened, a), "body")) && !update.exists(), "update published and stage cleaned");
                check(published.get("seqs").equals(((Map<?, ?>) Json.parse(reopened.answer(publish))).get("seqs")), "direct sequence survives receipt replay");
                String corrected = publish.replace("\"body\":\"direct\"", "\"body\":\"direcT\"");
                check(!corrected.equals(publish) && Json.str(Json.parse(reopened.answer(corrected)), "error").equals("archive_commit_conflict"),
                        "same-length, same-seq correction cannot replay the committed receipt");
                try (SQLiteDatabase old = SQLiteDatabase.openDatabase(new File(root, "copy.sqlite3").getPath(), null, SQLiteDatabase.OPEN_READWRITE)) {
                    old.execSQL("UPDATE archive_receipts SET commit_digest='' WHERE manifest=?", new String[]{stagedPut});
                }
                check(Json.bool(Json.parse(reopened.answer(publish)), "ok") &&
                        Json.str(Json.parse(reopened.answer(corrected)), "error").equals("archive_commit_conflict"),
                        "legacy receipt can replay while its original direct row is verifiable");
                receipt = published.get("import");
                String second = "zip:cbc41bf8-34a0-45cc-98d2-04e70b9bc5c8";
                File staged = ReplicaArchive.importDirectory(root, OWNER, ws, second);
                check(staged.mkdirs(), "competing archive");
                long version = Json.num(receipt, "workspace_version", -1);
                write(staged, "import", Json.object("workspace_version", version));
                check(Json.bool(commit(store, doc(other, 0, true, "other window"), ""), "ok"), "competing window changed the workspace");
                String staleRequest = Json.object("op", "commit", "owner", OWNER, "ws", ws, "put", new Json.Raw("[]"), "del", new Json.Raw("[]"),
                        "import", new Json.Raw(Json.object("manifest", second, "parts", 0, "workspace_version", version)));
                check(Json.str(Json.parse(reopened.answer(staleRequest)), "error").equals("view_changed"), "workspace version rejects stale import");
            }
        }
    }

    public static void main(String[] args) {
        try {
            run(args);
        } catch (Throwable failure) {
            failure.printStackTrace(System.err);
            System.exit(1);
        }
    }

    private static void run(String[] args) throws Exception {
        File root = new File(args[0]);
        String step = args[1];
        System.out.println("Android SQLite starting " + step);
        switch (step) {
            case "write": writeCorpus(root); break;
            case "verify": verifyCorpus(root); break;
            case "quota": quota(root); break;
            case "archive": archiveTransaction(root); break;
            default: throw new AssertionError("unknown phase " + step);
        }
        System.out.println("Android SQLite passed " + step);
    }

    private static File legacyFile(File root) {
        return new File(new File(new File(root, LegacyStore.name(OWNER)), "docs"), LegacyStore.name(KEY));
    }

    private static byte[] legacyBytes() {
        return (Json.object("key", KEY, "seq", 1, "dirty", true, "updated", 4, "head", "{}")
                + "\n" + Json.quote(LARGE) + "\n").getBytes(StandardCharsets.UTF_8);
    }

    private static void writeCorpus(File root) throws Exception {
        check(root.mkdirs(), "fresh root");
        File old = legacyFile(root);
        check(old.getParentFile().mkdirs(), "v1 directory");
        Files.write(old.toPath(), legacyBytes());
        try (SqliteLocalStore store = new SqliteLocalStore(root)) {
            check(LARGE.equals(Json.str(get(store, KEY), "body")), "v1 body bypassed CursorWindow");
            for (int offset = 0; offset < 10_000; offset += 250) {
                List<String> docs = new ArrayList<>();
                for (int n = offset; n < offset + 250; n++) docs.add(doc(OWNER + "/ws_1/" + n + ".md", 0, false, "原件\r\n"));
                check(Json.bool(commit(store, String.join(",", docs), ""), "ok"), "page " + offset);
            }
            String recovery = OWNER + "/ws_1/%00sync%2Fobject%2Frecovery";
            String staleSource = Json.object("key", KEY, "to", recovery, "seq", 0);
            Object refused = commit(store, doc(recovery, 0, true, LARGE), staleSource);
            check(!Json.bool(refused, "ok") && ((Map<?, ?>) refused).containsKey("clash")
                    && get(store, recovery) == null && LARGE.equals(Json.str(get(store, KEY), "body")),
                    "stale source rejects full adoption transaction");
            String renamed = OWNER + "/ws_1/rename.md";
            String del = Json.object("key", KEY, "to", renamed, "seq", 1);
            File database = new File(root, "copy.sqlite3");
            SQLiteDatabase db = SQLiteDatabase.openDatabase(database.getPath(), null, SQLiteDatabase.OPEN_READWRITE);
            try {
                db.execSQL("CREATE TRIGGER stop_rename BEFORE INSERT ON docs WHEN NEW.deleted=1 BEGIN SELECT RAISE(ABORT,'stop rename'); END");
                Object failure = commit(store, doc(renamed, 0, true, "first"), del);
                check(!Json.bool(failure, "ok") && Json.str(failure, "detail").contains("stop rename"), "SQLite rejects second write");
                check(get(store, renamed) == null && LARGE.equals(Json.str(get(store, KEY), "body")), "SQLite rollback retained v1 draft");
                db.execSQL("DROP TRIGGER stop_rename");
                check(Json.bool(commit(store, doc(renamed, 0, true, LARGE), del), "ok"), "rename succeeds");
                Object stale = commit(store, doc(KEY, 0, true, "stale"), "");
                check(!Json.bool(stale, "ok") && ((Map<?, ?>) stale).containsKey("clash"), "tombstone prevents resurrection");
            } finally {
                db.close();
            }
        }
    }

    private static void quota(File root) throws Exception {
        try (SqliteLocalStore quota = new SqliteLocalStore(root)) {
            String original = OWNER + "/ws_1/original.md";
            check(Json.bool(commit(quota, doc(original, 0, true, "原件\r\n"), ""), "ok"), "open SQLite before constraining it");
            java.lang.reflect.Field connection = SqliteLocalStore.class.getDeclaredField("db");
            connection.setAccessible(true);
            SQLiteDatabase actual = (SQLiteDatabase) connection.get(quota);
            long bytes = new File(root, "copy.sqlite3").length();
            System.out.println("Android SQLite temporary quota database has " + bytes + " bytes");
            // Cap the private database itself. No shared volume is filled.
            try (android.database.Cursor cursor = actual.rawQuery("PRAGMA max_page_count=" + (bytes / actual.getPageSize() + 2), null)) {
                check(cursor.moveToFirst(), "quota cap applies");
                System.out.println("Android SQLite maximum pages " + cursor.getLong(0));
            }
            String small = OWNER + "/ws_1/quota-small.md";
            Object failure = commit(quota, doc(small, 0, true, "first") + "," +
                    doc(OWNER + "/ws_1/quota-large.md", 0, true, "压".repeat(64_000)), "");
            check(!Json.bool(failure, "ok") && Json.str(failure, "error").equals("quota"), "real SQLite SQLITE_FULL: " + failure);
            check(get(quota, small) == null, "quota rollback did not leave first write");
            check("原件\r\n".equals(Json.str(get(quota, original), "body")), "quota retained old original");
        }
    }

    private static void verifyCorpus(File root) throws Exception {
        try (SqliteLocalStore reopened = new SqliteLocalStore(root)) {
            Map<?, ?> book = (Map<?, ?>) ask(reopened, "open", "owner", OWNER);
            check(((List<?>) book.get("docs")).size() == 10_001, "all headers survived close and reopen");
            check(LARGE.equals(Json.str(get(reopened, OWNER + "/ws_1/rename.md"), "body")), "large body survived close and reopen");
            check(java.util.Arrays.equals(legacyBytes(), Files.readAllBytes(legacyFile(root).toPath())), "v1 original bytes untouched");
            for (int n = 0; n < 10_000; n++) {
                check("原件\r\n".equals(Json.str(get(reopened, OWNER + "/ws_1/" + n + ".md"), "body")), "original body " + n);
            }
        }
    }
}
