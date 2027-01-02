package surf.afk.kozo.net;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.Consumer;

/**
 * The Android bridge's pure-Java half against a real HTTP server on the loopback (a stub of Kozo's auth, documents,
 * uploads, events and media): sign-in cookies, one shared refresh for a burst of 401s, the API token, conflicts passed
 * through, streamed uploads, imports, exports, the event stream and the media reader. No device, no Android: plain
 * {@code javac} + {@code java} (android/bridge-test.sh), a few seconds.
 */
public final class BridgeTest {
    static int passed, failed;

    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    interface Case {
        void run() throws Exception;
    }

    static void test(String name, Case c) {
        long t0 = System.nanoTime();
        try {
            c.run();
            passed++;
            System.out.printf("ok   %-72s %4d ms%n", name, (System.nanoTime() - t0) / 1_000_000);
        } catch (Throwable e) {
            failed++;
            System.out.println("FAIL " + name + ": " + e);
            e.printStackTrace(System.out);
        }
    }

    // --- a stub Kozo server ------------------------------------------------------------------------------------

    static final class Stub implements AutoCloseable {
        final HttpServer server;
        final String origin;
        /** Access tokens the stub takes; the current one is set by sign-in and refresh. */
        final Map<String, Boolean> access = new ConcurrentHashMap<>();
        final AtomicInteger refreshes = new AtomicInteger();
        final AtomicInteger counter = new AtomicInteger();
        volatile boolean refreshWorks = true;
        /** What /auth/refresh answers instead of doing it (0: it does it). */
        volatile int refreshStatus;
        volatile String refreshToken = "r1";
        final List<String> seen = new CopyOnWriteArrayList<>();
        final AtomicLong uploaded = new AtomicLong();
        volatile String uploadLength = "";
        volatile String imported = "";
        volatile String importedWs = "";
        volatile CountDownLatch events = new CountDownLatch(1);
        volatile String lastRange = "";

        Stub() throws IOException {
            server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 64);
            server.setExecutor(Executors.newCachedThreadPool());
            server.createContext("/", this::handle);
            server.start();
            origin = "http://127.0.0.1:" + server.getAddress().getPort();
        }

        String cookie(HttpExchange x, String name) {
            String h = x.getRequestHeaders().getFirst("Cookie");
            if (h == null) return null;
            for (String kv : h.split(";\\s*")) {
                int eq = kv.indexOf('=');
                if (eq > 0 && kv.substring(0, eq).equals(name)) return kv.substring(eq + 1);
            }
            return null;
        }

        boolean authed(HttpExchange x) {
            String auth = x.getRequestHeaders().getFirst("Authorization");
            if (auth != null) return auth.equals("Bearer kozo_pat_good");
            String a = cookie(x, "kozo_access");
            return a != null && access.containsKey(a);
        }

        void issue(HttpExchange x) {
            String a = "a" + counter.incrementAndGet();
            access.clear();
            access.put(a, true);
            refreshToken = "r" + counter.incrementAndGet();
            x.getResponseHeaders().add("Set-Cookie", "kozo_access=" + a + "; Path=/; HttpOnly; Max-Age=900; SameSite=Lax");
            x.getResponseHeaders().add("Set-Cookie", "kozo_refresh=" + refreshToken + "; Path=/auth; HttpOnly; Max-Age=2592000");
        }

        static void send(HttpExchange x, int status, String body) throws IOException {
            byte[] b = body.getBytes(StandardCharsets.UTF_8);
            x.getResponseHeaders().set("Content-Type", "application/json");
            x.sendResponseHeaders(status, b.length == 0 ? -1 : b.length);
            if (b.length > 0) try (OutputStream o = x.getResponseBody()) { o.write(b); }
            x.close();
        }

        static byte[] read(HttpExchange x) throws IOException {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            InputStream in = x.getRequestBody();
            byte[] buf = new byte[8192];
            for (int n; (n = in.read(buf)) > 0; ) out.write(buf, 0, n);
            return out.toByteArray();
        }

        void handle(HttpExchange x) throws IOException {
            String m = x.getRequestMethod();
            String p = x.getRequestURI().getRawPath();
            String q = x.getRequestURI().getRawQuery();
            seen.add(m + " " + p + " cookie=" + x.getRequestHeaders().getFirst("Cookie"));
            if (m.equals("POST") && p.equals("/auth/password")) {
                String body = new String(read(x), StandardCharsets.UTF_8);
                if (!body.contains("\"paper and ink\"")) { send(x, 401, "{\"code\":\"unauthenticated\"}"); return; }
                issue(x);
                send(x, 200, "{\"ok\":true}");
                return;
            }
            if (m.equals("POST") && p.equals("/auth/refresh")) {
                refreshes.incrementAndGet();
                if (refreshStatus != 0) { send(x, refreshStatus, "{}"); return; }
                try { Thread.sleep(150); } catch (InterruptedException ignored) { }
                if (!refreshWorks || !refreshToken.equals(cookie(x, "kozo_refresh"))) { send(x, 401, "{\"code\":\"unauthenticated\"}"); return; }
                issue(x);
                send(x, 200, "{\"ok\":true}");
                return;
            }
            if (m.equals("POST") && p.equals("/auth/logout")) {
                access.clear();
                x.getResponseHeaders().add("Set-Cookie", "kozo_access=; Path=/; Max-Age=0");
                x.getResponseHeaders().add("Set-Cookie", "kozo_refresh=; Path=/auth; Max-Age=0");
                send(x, 200, "{\"ok\":true}");
                return;
            }
            if (!authed(x)) { send(x, 401, "{\"code\":\"unauthenticated\",\"message\":\"sign in or send a bearer token\"}"); return; }
            if (p.equals("/api/v1/auth/me")) { send(x, 200, "{\"user\":{\"id\":\"usr_1\",\"name\":\"Lin\",\"email\":\"lin@example.com\"},\"scopes\":[\"read\"]}"); return; }
            if (m.equals("PUT") && p.equals("/api/v1/workspaces/ws_1/doc")) {
                send(x, 409, "{\"code\":\"conflict\",\"message\":\"changed\",\"details\":{\"current_rev\":\"r9\",\"current_content\":\"# B\"}}");
                return;
            }
            if (m.equals("PUT") && p.equals("/api/v1/workspaces/ws_1/assets")) {
                uploadLength = String.valueOf(x.getRequestHeaders().getFirst("Content-Length"));
                InputStream in = x.getRequestBody();
                byte[] buf = new byte[65536];
                long n = 0;
                for (int k; (k = in.read(buf)) > 0; ) n += k;
                uploaded.set(n);
                send(x, 201, "{\"asset\":{\"hash\":\"7a3f\",\"path\":\"assets/7a/7a3f.mp4\",\"q\":" + Json.quote(q) + "}}");
                return;
            }
            if (m.equals("POST") && p.startsWith("/api/v1/workspaces/") && p.contains("/import/")) {
                String rest = p.substring("/api/v1/workspaces/".length());
                importedWs = rest.substring(0, rest.indexOf('/'));
                imported = p.substring(p.lastIndexOf('/') + 1) + " " + new String(read(x), StandardCharsets.UTF_8);
                send(x, 200, "{\"imported\":[\"notes/a.md\"]}");
                return;
            }
            if (p.equals("/api/v1/workspaces/ws_1/export/doc")) {
                String data = java.util.Base64.getEncoder().encodeToString("# A\n".getBytes(StandardCharsets.UTF_8));
                send(x, 200, "{\"name\":\"a.md\",\"content_type\":\"text/markdown\",\"data_base64\":\"" + data + "\"}");
                return;
            }
            if (p.equals("/api/v1/workspaces/ws_1/events")) {
                x.getResponseHeaders().set("Content-Type", "text/event-stream");
                x.sendResponseHeaders(200, 0);
                OutputStream o = x.getResponseBody();
                o.write((": hello\n\nevent: doc.changed\ndata: {\"path\":\"notes/a.md\",\n"
                        + "data: \"rev\":\"r2\"}\n\nevent: something.else\ndata: {}\n\n"
                        + "event: folder.moved\ndata: {\"from\":\"a\"}\n\nevent: workspace.changed\ndata: {}\n\n").getBytes(StandardCharsets.UTF_8));
                o.flush();
                try { events.await(10, TimeUnit.SECONDS); } catch (InterruptedException ignored) { }
                x.close();
                return;
            }
            if (p.equals("/api/v1/workspaces/ws_1/assets/7a3f.png")) {
                byte[] all = new byte[1000];
                for (int i = 0; i < all.length; i++) all[i] = (byte) i;
                String range = x.getRequestHeaders().getFirst("Range");
                lastRange = String.valueOf(range);
                x.getResponseHeaders().set("Content-Type", "image/png");
                x.getResponseHeaders().set("Accept-Ranges", "bytes");
                if (range != null && range.equals("bytes=10-19")) {
                    x.getResponseHeaders().set("Content-Range", "bytes 10-19/1000");
                    x.sendResponseHeaders(206, 10);
                    try (OutputStream o = x.getResponseBody()) { o.write(all, 10, 10); }
                } else {
                    x.sendResponseHeaders(200, all.length);
                    try (OutputStream o = x.getResponseBody()) { o.write(all); }
                }
                x.close();
                return;
            }
            send(x, 404, "{\"code\":\"not_found\"}");
        }

        @Override public void close() {
            events.countDown();
            server.stop(0);
        }
    }

    static final class Creds implements KozoClient.Credentials {
        volatile String token = "";
        final AtomicInteger refused = new AtomicInteger(), ended = new AtomicInteger();

        @Override public String token() { return token; }
        @Override public void tokenRefused() { refused.incrementAndGet(); token = ""; }
        @Override public void sessionEnded() { ended.incrementAndGet(); }
    }

    static final class FakePlatform implements KozoCore.Platform {
        final AtomicInteger wakes = new AtomicInteger();
        final AtomicInteger picks = new AtomicInteger();
        final AtomicInteger pickImports = new AtomicInteger();
        volatile String lastPickWs = "", lastPickImportWs = "";
        volatile String origin = "", token = "", cookies = "", loginUrl = "", savedName = "", copiedType = "";
        volatile byte[] saved, copied;
        ClipboardImageCache clipboard;

        @Override public void clearClipboardImages() {
            copied = null;
            if (clipboard != null) clipboard.clear(Runnable::run);
        }

        @Override public void wake() { wakes.incrementAndGet(); }
        @Override public void keepOrigin(String o) { origin = o; }
        @Override public void keepToken(String t) { token = t; }
        @Override public void keepCookies(String c) { cookies = c; }
        @Override public void pick(String ws) { picks.incrementAndGet(); lastPickWs = ws; }
        @Override public void pickImport(String ws) { pickImports.incrementAndGet(); lastPickImportWs = ws; }
        @Override public void save(String name, String type, byte[] data, Consumer<Boolean> done) { savedName = name; saved = data; done.accept(true); }
        @Override public void saveFile(String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
            try (InputStream in = source.open()) {
                savedName = name;
                saved = in.readAllBytes();
                done.accept(true);
            } catch (IOException e) {
                done.accept(false);
            }
        }
        @Override public void copyImage(String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
            try (InputStream in = source.open()) {
                copiedType = type;
                copied = in.readAllBytes();
                done.accept(true);
            } catch (IOException e) {
                done.accept(false);
            }
        }
        @Override public void openLogin(String url) { loginUrl = url; }
    }

    /** Answers taken from the core until one holds {@code needle} (as the program's frames take them). */
    static String await(KozoCore core, String needle) throws InterruptedException {
        StringBuilder all = new StringBuilder();
        long until = System.currentTimeMillis() + 10_000;
        while (System.currentTimeMillis() < until) {
            String a = core.said("kozo.answers");
            all.append(a);
            if (all.indexOf(needle) >= 0) return all.toString();
            Thread.sleep(10);
        }
        throw new AssertionError("no answer with " + needle + " in " + all);
    }

    // --- the device's store ------------------------------------------------------------------------------------

    static final String LIN = "https%3A%2F%2Fkozo.example/usr_1", MIRA = "https%3A%2F%2Fkozo.example/usr_10";

    static void remove(java.io.File f) {
        java.io.File[] below = f.listFiles();
        if (below != null) for (java.io.File b : below) remove(b);
        f.delete();
    }

    static void stores() throws Exception {
        java.nio.file.Path root = java.nio.file.Files.createTempDirectory("kozo-store");
        try {
            test("store: v1 decoder imports newest complete source without rewriting either file", () -> {
                String key = LIN + "/ws_1/notes%2F%E7%BA%B8.md";
                String bytes = "{\"key\":\"" + key + "\",\"seq\":7,\"dirty\":true,\"updated\":3,\"head\":\"base\"}\n" +
                        "\"纸\\r\\n😀\"\n";
                java.nio.file.Path docs = java.nio.file.Files.createDirectories(root.resolve(LegacyStore.name(LIN)).resolve("docs"));
                java.nio.file.Path original = docs.resolve(LegacyStore.name(key));
                java.nio.file.Path temporary = docs.resolve(LegacyStore.name(key) + ".tmp");
                java.nio.file.Files.writeString(original, bytes);
                java.nio.file.Files.writeString(temporary, bytes.replace("\"seq\":7", "\"seq\":8"));
                LegacyStore legacy = new LegacyStore(root.toFile());
                List<Long> seqs = new ArrayList<>();
                legacy.readOwner(LIN, (k, seq, dirty, updated, head, body) -> {
                    check(key.equals(k) && dirty && updated == 3 && head.equals("base") && body.equals("纸\r\n😀"), "v1 values");
                    seqs.add(seq);
                }, (k, v) -> {});
                check(seqs.equals(List.of(8L)) && java.nio.file.Files.readString(original).equals(bytes)
                        && java.nio.file.Files.exists(temporary), "newest valid, originals unchanged");
                byte[] full = bytes.getBytes(java.nio.charset.StandardCharsets.UTF_8);
                java.nio.file.Files.write(temporary, java.util.Arrays.copyOf(full, full.length - 3));
                seqs.clear();
                legacy.readOwner(LIN, (k, seq, dirty, updated, head, body) -> seqs.add(seq), (k, v) -> {});
                check(seqs.equals(List.of(7L)) && java.nio.file.Files.exists(temporary), "truncated v1 draft is retained");
            });

            test("core: the store port runs off-thread and unavailable storage answers", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, "", "", "");
                try {
                    java.util.concurrent.atomic.AtomicInteger count = new java.util.concurrent.atomic.AtomicInteger();
                    Thread caller = Thread.currentThread();
                    core.setStore(arg -> {
                        check(caller != Thread.currentThread(), "store on worker");
                        return Json.object("store", Json.num(Json.parse(arg), "id", 0), "ok", true, "count", count.incrementAndGet());
                    });
                    for (int i = 1; i <= 20; i++) core.tell("kozo.store", Json.object("id", i, "op", "open", "owner", LIN));
                    check(await(core, "\"store\":20").contains("\"count\":20"), "serial store");
                    core.setStore(null);
                    core.tell("kozo.store", Json.object("id", 21, "op", "open", "owner", LIN));
                    check(await(core, "\"store\":21").contains("no store"), "unavailable");
                } finally {
                    core.close();
                }
            });
        } finally {
            remove(root.toFile());
        }
    }

    static void replicaFiles() throws Exception {
        test("replica: streamed original, ZIP round trip, and owner generations", () -> {
            java.io.File root = java.nio.file.Files.createTempDirectory("kozo-replica").toFile();
            try {
                ReplicaAccess access = new ReplicaAccess();
                String origin = "https://kozo.example";
                access.verified(origin, "usr_1");
                String generation = access.unlock(origin, LIN, "");
                check(!generation.isEmpty() && access.unlock(origin, MIRA, "").isEmpty(), "one verified account");
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, "", "", "");
                try {
                    ReplicaFiles files = new ReplicaFiles(root, core.client(), access);
                    files.setMediaRoot("http://127.0.0.1:1/key/media");
                    Map<String, Object> q = new java.util.LinkedHashMap<>();
                    q.put("owner", LIN);
                    q.put("ws", "ws_1");
                    q.put("generation", generation);
                    Object pickedReply = Json.parse(files.picked(Json.encode(q), "asset", "clip.mp4", "video/mp4", generated(48L << 20)));
                    String source = Json.str(Json.parse(Json.str(pickedReply, "value")), "source");
                    q.put("op", "asset_stage");
                    q.put("source", source);
                    LocalStore archiveVersions = question -> Json.object("ok", true, "workspace_version", 0);
                    Map<?, ?> staged = (Map<?, ?>) Json.parse(files.answer(q, archiveVersions));
                    check(Json.bool(staged, "ok"), staged.toString());
                    Object asset = staged.get("asset");
                    check(Json.num(asset, "size", 0) == (48L << 20), "original streamed past heap limit");
                    q.put("op", "asset_open");
                    q.put("hash", Json.str(asset, "hash"));
                    q.put("ext", "mp4");
                    String url = Json.str(Json.parse(files.answer(q, archiveVersions)), "url");
                    String token = url.substring(url.lastIndexOf('/') + 1);
                    check(files.media(token) != null, "local file authorized");

                    q.put("op", "zip_begin");
                    q.put("name", "Kozo.zip");
                    String manifest = Json.str(Json.parse(files.answer(q, archiveVersions)), "manifest");
                    q.put("manifest", manifest);
                    q.put("op", "zip_add");
                    q.put("part", 0);
                    String largeBody = "原😀".repeat(160_000);
                    q.put("entries", List.of(Map.of("path", "notes/A.markdown", "text", "\uFEFF# 原稿😀\r\n"),
                                             Map.of("path", "notes/B.md", "text", "中文"),
                                             Map.of("path", "assets/clip.mp4", "asset", asset),
                                             Map.of("path", "notes/Large.md", "text", largeBody),
                                             Map.of("path", "empty", "kind", "folder")));
                    check(Json.bool(Json.parse(files.answer(q, archiveVersions)), "ok"), "export part");
                    check(Json.bool(Json.parse(files.answer(q, archiveVersions)), "ok"), "export part retry");
                    q.put("op", "zip_save");
                    q.put("parts", 1);
                    ReplicaArchive.Export export = files.export(q);
                    KozoCore.Source archive = new KozoCore.Source() {
                        @Override public InputStream open() throws IOException { return new java.io.FileInputStream(export.file()); }
                        @Override public long length() { return export.file().length(); }
                    };
                    Object zipPick = Json.parse(files.picked(Json.encode(q), "zip", "Kozo.zip", "application/zip", archive));
                    q.put("op", "zip_stage");
                    q.put("source", Json.str(Json.parse(Json.str(zipPick, "value")), "source"));
                    Object imported = Json.parse(files.answer(q, archiveVersions));
                    check(Json.num(imported, "remaining", -1) == 6, imported.toString());
                    q.put("manifest", Json.str(imported, "manifest"));
                    q.put("op", "zip_page");
                    q.put("op_id", "op_archive_01");
                    q.put("metadata", true);
                    Object page = Json.parse(files.answer(q, archiveVersions));
                    Object document = ((List<?>) ((Map<?, ?>) page).get("items")).get(0);
                    check(Json.str(document, "content").isEmpty() && Json.str(document, "target_path").equals("notes/A.md") &&
                            Json.str(document, "object_id").equals("obj_27f7ccf942f6b4c49cb16c073030c41c9453f81e4292dac883daa6deb2c22b07"), "stable Markdown metadata");
                    q.put("metadata", false);
                    page = Json.parse(files.answer(q, archiveVersions));
                    document = ((List<?>) ((Map<?, ?>) page).get("items")).get(0);
                    String originalBody = Json.str(document, "content");
                    check(originalBody.equals("\uFEFF# 原稿😀\r\n") && Json.str(page, "next").equals("1"),
                            "legacy singleton preserves BOM and CRLF");

                    q.put("limit", 3);
                    q.put("max_bytes", 1);
                    q.put("metadata", true);
                    page = Json.parse(files.answer(q, archiveVersions));
                    List<?> rows = (List<?>) ((Map<?, ?>) page).get("items");
                    Object a = rows.get(0);
                    Object b = rows.get(1);
                    List<?> parents = (List<?>) ((Map<?, ?>) a).get("parents");
                    check(rows.size() == 3 && Json.str(page, "next").equals("3") &&
                            !((Map<?, ?>) a).containsKey("content") && !((Map<?, ?>) b).containsKey("content") &&
                            parents.size() == 1 && parents.equals(((Map<?, ?>) b).get("parents")) &&
                            Json.str(parents.get(0), "path").equals("notes") &&
                            Json.str(rows.get(2), "kind").equals("asset"),
                            "metadata batches stable siblings and streamed asset metadata by count");
                    q.put("metadata", false);
                    q.put("limit", 64);
                    q.put("max_bytes", originalBody.getBytes(StandardCharsets.UTF_8).length);
                    page = Json.parse(files.answer(q, archiveVersions));
                    rows = (List<?>) ((Map<?, ?>) page).get("items");
                    check(rows.size() == 1 && Json.str(page, "next").equals("1"), "UTF-8 byte budget stops before next text");

                    q.put("after", "1");
                    page = Json.parse(files.answer(q, archiveVersions));
                    rows = (List<?>) ((Map<?, ?>) page).get("items");
                    check(rows.size() == 2 && Json.str(page, "next").equals("3") &&
                            Json.str(rows.get(0), "content").equals("中文") &&
                            Json.str(rows.get(1), "kind").equals("asset"), "asset adds no text bytes");
                    q.put("after", "3");
                    q.put("max_bytes", 1 << 20);
                    page = Json.parse(files.answer(q, archiveVersions));
                    rows = (List<?>) ((Map<?, ?>) page).get("items");
                    check(rows.size() == 1 && Json.str(page, "next").equals("4") &&
                            Json.str(rows.get(0), "content").equals(largeBody), "over-budget text occupies a page alone");
                    q.put("after", "4");
                    page = Json.parse(files.answer(q, archiveVersions));
                    rows = (List<?>) ((Map<?, ?>) page).get("items");
                    check(rows.size() == 2 && Json.str(page, "next").isEmpty() &&
                            Json.str(rows.get(1), "object_id").equals(Json.str(parents.get(0), "object_id")),
                            "directory rows follow the large item with the same implicit parent ID");
                    q.put("after", "6");
                    page = Json.parse(files.answer(q, archiveVersions));
                    check(((List<?>) ((Map<?, ?>) page).get("items")).isEmpty() && Json.str(page, "next").isEmpty(),
                            "terminal cursor returns an empty page");
                    q.remove("after");
                    q.remove("limit");
                    page = Json.parse(files.answer(q, archiveVersions));
                    check(Json.str(page, "next").equals("1"), "one missing bound preserves legacy paging");
                    q.put("limit", 3.5);
                    check(Json.str(Json.parse(files.answer(q, archiveVersions)), "error").equals("invalid_archive_page"),
                            "fractional limit rejected");
                    q.put("limit", 64);
                    q.put("max_bytes", 0);
                    check(Json.str(Json.parse(files.answer(q, archiveVersions)), "error").equals("invalid_archive_page"),
                            "zero byte budget rejected");
                    q.put("max_bytes", 1);

                    Object originalInfo = ((Map<?, ?>) imported).get("source");
                    String originalHash = Json.str(originalInfo, "sha256");
                    String originalPath = "kozo-backup/originals/" + originalHash + ".zip";
                    List<?> backup = List.of(Map.of("path", "kozo-backup/manifest.json",
                            "text", "{\"format\":\"kozo-local-backup\",\"version\":1}"),
                            Map.of("path", originalPath, "asset", Map.of("hash", originalHash,
                                    "ext", "zip", "size", Json.num(originalInfo, "size", -1))));
                    q.put("op", "zip_add");
                    q.put("manifest", manifest);
                    q.put("entries", backup);
                    check(Json.str(Json.parse(files.answer(q, archiveVersions)), "error").equals("reserved_archive_path"),
                            "ordinary export cannot reference a private ZIP");
                    q.put("op", "zip_begin");
                    q.put("backup", true);
                    q.put("manifest", Json.str(Json.parse(files.answer(q, archiveVersions)), "manifest"));
                    q.put("op", "zip_add");
                    check(Json.bool(Json.parse(files.answer(q, archiveVersions)), "ok"), "backup contains the existing original");
                    q.put("op", "zip_save");
                    ReplicaArchive.Export savedBackup = files.export(q);
                    KozoCore.Source backupFile = new KozoCore.Source() {
                        @Override public InputStream open() throws IOException { return new java.io.FileInputStream(savedBackup.file()); }
                        @Override public long length() { return savedBackup.file().length(); }
                    };
                    q.put("ws", "restored");
                    q.put("op", "zip_stage");
                    Object denied = Json.parse(files.picked(Json.encode(q), "zip", "Backup.zip", "application/zip", backupFile));
                    q.put("source", Json.str(Json.parse(Json.str(denied, "value")), "source"));
                    check(Json.str(Json.parse(files.answer(q, archiveVersions)), "error").equals("backup_restore_required"),
                            "ordinary import rejects backup");
                    q.put("restore", true);
                    Object allowed = Json.parse(files.picked(Json.encode(q), "zip", "Backup.zip", "application/zip", backupFile));
                    q.put("source", Json.str(Json.parse(Json.str(allowed, "value")), "source"));
                    Object recovered = Json.parse(files.answer(q, archiveVersions));
                    check(Json.num(recovered, "remaining", -1) == 2, "private ZIP restored as one entry");
                    q.put("op", "zip_page");
                    q.put("manifest", Json.str(recovered, "manifest"));
                    q.put("metadata", true);
                    Object markerPage = Json.parse(files.answer(q, archiveVersions));
                    List<?> markerRows = (List<?>) ((Map<?, ?>) markerPage).get("items");
                    check(markerRows.size() == 1 && Json.str(markerPage, "next").equals("1") &&
                            Json.str(markerRows.get(0), "content").contains("kozo-local-backup"),
                            "backup marker counts toward the metadata page text budget");
                    q.put("after", "1");
                    Object privatePage = Json.parse(files.answer(q, archiveVersions));
                    Object row = ((List<?>) ((Map<?, ?>) privatePage).get("items")).get(0);
                    check(Json.str(row, "kind").equals("original") && Json.str(row, "path").equals(originalPath) &&
                            !((Map<?, ?>) row).containsKey("content"), "binary original page");
                    java.io.File restored = files.original(new ReplicaFiles.Scope(q), originalHash, "zip");
                    check(java.util.Arrays.equals(java.nio.file.Files.readAllBytes(export.file().toPath()),
                            java.nio.file.Files.readAllBytes(restored.toPath())), "restored nested ZIP bytes");
                    q.put("op", "asset_send");
                    q.put("sha256", originalHash);
                    q.put("ext", "zip");
                    check(Json.str(Json.parse(files.answer(q, archiveVersions)), "error").equals("private_archive"), "restored ZIP never sent");
                    q.put("ws", "ws_1");
                    q.put("op", "zip_page");

                    access.lock(LIN, "ws_1");
                    check(files.media(token) == null && !Json.bool(Json.parse(files.answer(q, archiveVersions)), "ok"), "locked media and archive");
                    access.changed();
                    access.verified(origin, "usr_10");
                    String other = access.unlock(origin, MIRA, "");
                    check(!other.isEmpty() && !access.allows(LIN, "ws_1", generation), "old owner cannot access");
                    check(!Json.bool(Json.parse(files.answer(q, archiveVersions)), "ok"), "old result revoked");
                } finally {
                    core.close();
                }
            } finally {
                remove(root);
            }
        });
    }

    private static void pickArchive(ReplicaFiles files, Map<String, Object> q, byte[] zip, boolean failOnFinish) {
        KozoCore.Source source = new KozoCore.Source() {
            @Override public InputStream open() { return new java.io.ByteArrayInputStream(zip); }
            @Override public long length() { return zip.length; }
            @Override public void finished() {
                if (failOnFinish) throw new IllegalStateException("fixture_finish_failed");
            }
        };
        Object pick = Json.parse(files.picked(Json.encode(q), "zip", "Fixture.zip", "application/zip", source));
        q.put("source", Json.str(Json.parse(Json.str(pick, "value")), "source"));
    }

    private static Object tryArchive(ReplicaFiles files, Map<String, Object> q, byte[] zip, boolean failOnFinish) {
        pickArchive(files, q, zip, failOnFinish);
        return Json.parse(files.answer(q, ignored -> Json.object("ok", true, "workspace_version", 0)));
    }

    private static byte[] archiveBytes(String[] names, int count, long bodyBytes) throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (var zip = new java.util.zip.ZipOutputStream(bytes)) {
            zip.setLevel(java.util.zip.Deflater.BEST_SPEED);
            byte[] block = new byte[64 * 1024];
            for (int i = 0; i < count; i++) {
                String name = names.length == 0 ? "notes/" + i + ".md" : names[i];
                zip.putNextEntry(new java.util.zip.ZipEntry(name));
                for (long left = bodyBytes; left > 0; ) {
                    int n = (int) Math.min(left, block.length);
                    zip.write(block, 0, n);
                    left -= n;
                }
                zip.closeEntry();
            }
        }
        return bytes.toByteArray();
    }

    private static void clipboardImages() {
        test("clipboard: failed open and interrupted copy leave no partial files", () -> {
            java.io.File root = java.nio.file.Files.createTempDirectory("kozo-copy").toFile();
            try {
                ClipboardImageCache cache = new ClipboardImageCache(root);
                java.io.File good = cache.write("png", generated(3));
                for (boolean failOpen : new boolean[]{true, false}) {
                    try {
                        cache.write("png", new KozoCore.Source() {
                            @Override public long length() { return 2; }
                            @Override public InputStream open() throws IOException {
                                if (failOpen) throw new IOException("open");
                                return new InputStream() {
                                    int reads;
                                    @Override public int read() throws IOException {
                                        if (reads++ == 0) return 1;
                                        throw new IOException("read");
                                    }
                                };
                            }
                        });
                        throw new AssertionError("failed copy reported success");
                    } catch (IOException expected) {
                        check(expected.getMessage().equals(failOpen ? "open" : "read"), expected.toString());
                    }
                    check(Arrays.equals(good.getParentFile().list(), new String[]{good.getName()}),
                            "partial image left after " + (failOpen ? "open" : "read"));
                }
            } finally {
                remove(root);
            }
        });
        test("clipboard: revoke URIs before background cleanup and allow a fresh copy afterwards", () -> {
            java.io.File root = java.nio.file.Files.createTempDirectory("kozo-revoke").toFile();
            try {
                ClipboardImageCache cache = new ClipboardImageCache(root);
                java.io.File old = cache.write("png", generated(3));
                check(cache.resolve(old.getName()).equals(old), "copy is available");
                List<Runnable> queued = new ArrayList<>();
                cache.clear(queued::add);
                check(old.exists() && !cache.available(old), "must revoke before deleting");
                try {
                    cache.resolve(old.getName());
                    throw new AssertionError("revoked URI resolved");
                } catch (java.io.FileNotFoundException expected) {
                    check(expected.getMessage().equals("missing"), "valid token revoked");
                }
                queued.get(0).run();
                check(!old.exists() && cache.write("png", generated(4)).length() == 4, "new session");
            } finally {
                remove(root);
            }
        });
        test("clipboard: lock, account change and clearing a session remove only clipboard files", () -> {
            java.io.File root = java.nio.file.Files.createTempDirectory("kozo-clipboard").toFile();
            FakePlatform p = new FakePlatform();
            String origin = "https://kozo.example";
            KozoCore core = new KozoCore(p, origin, "", "");
            try {
                core.setStore(arg -> Json.object("ok", true));
                core.setReplicaRoot(root);
                String key = Paths.encode(origin);
                String owner = key + "/local";
                ClipboardImageCache cache = p.clipboard = new ClipboardImageCache(root);
                java.io.File other = java.io.File.createTempFile("other", ".png", root);
                for (String ws : List.of("ws_1", "")) {
                    core.tell("kozo.store", Json.object("op", "unlock", "owner", owner));
                    core.drainStore();
                    java.io.File image = cache.write("png", generated(3));
                    core.tell("kozo.store", Json.object("op", "lock", "owner", owner, "ws", ws));
                    core.drainStore();
                    check(!image.exists(), "clipboard survived lock " + ws);
                }
                java.io.File image = cache.write("png", generated(3));
                core.tell("kozo.store", Json.object("op", "keep_session", "key", key,
                        "value", Json.object("ended", false)));
                core.drainStore();
                check(image.exists(), "ordinary session update preserves clipboard");
                core.signedIn(Collections.emptyList());
                core.drainStore();
                check(!image.exists(), "clipboard survived sign-in");
                for (String value : List.of("", Json.object("leaving", true), Json.object("ended", true))) {
                    image = cache.write("png", generated(3));
                    core.tell("kozo.store", Json.object("op", "keep_session", "key", key, "value", value));
                    core.drainStore();
                    check(!image.exists(), "clipboard survived session clear " + value);
                }
                check(other.exists(), "unrelated cache deleted");
            } finally {
                core.close();
                remove(root);
            }
        });
    }

    private static void archiveRestoreRequired() {
        for (String path : List.of(".trash/gone.md", "kozo-backup/records/1.json", ".TRASH/",
                "Ｋozo-backup/", "kozo-backup/other", "kozo-backup/manifest.json")) {
            test("replica: preflight before the first entry for " + path, () -> {
                java.io.File root = java.nio.file.Files.createTempDirectory("kozo-preflight").toFile();
                try {
                    ReplicaAccess access = new ReplicaAccess();
                    String origin = "https://kozo.example";
                    access.verified(origin, "usr_1");
                    ReplicaFiles files = new ReplicaFiles(root, null, access);
                    Map<String, Object> q = new java.util.LinkedHashMap<>(Map.of("owner", LIN, "ws", "ws_1",
                            "generation", access.unlock(origin, LIN, ""), "op", "zip_stage"));
                    byte[] zip = archiveBytes(new String[]{"first.bin", path}, 2, 0);
                    Object result = tryArchive(files, q, zip, false);
                    check(Json.str(result, "error").equals("backup_restore_required"), result.toString());
                    java.io.File originals = files.original(new ReplicaFiles.Scope(q), "", "").getParentFile();
                    check(Arrays.equals(originals.list(), new String[]{"archives"}) &&
                            new java.io.File(originals, "archives").list().length == 0, "no staged data remains");
                } finally {
                    remove(root);
                }
            });
        }
    }

    private static void archiveExpandedLimit() {
        test("replica: cumulative expanded ZIP limit rolls back the entire stage", () -> {
            java.io.File root = java.nio.file.Files.createTempDirectory("kozo-archive-bytes").toFile();
            try {
                ReplicaAccess access = new ReplicaAccess();
                String origin = "https://kozo.example";
                access.verified(origin, "usr_1");
                String generation = access.unlock(origin, LIN, "");
                ReplicaFiles files = new ReplicaFiles(root, null, access);
                Map<String, Object> q = new java.util.LinkedHashMap<>(Map.of(
                        "owner", LIN, "ws", "ws_1", "generation", generation, "op", "zip_stage"));
                ReplicaFiles.Scope scope = new ReplicaFiles.Scope(q);
                byte[] zip = archiveBytes(new String[]{"notes/first.md", "assets/second.png"}, 2, 2);
                pickArchive(files, q, zip, false);
                try {
                    new ReplicaArchive(files).stage(q, scope, 0, 3);
                    throw new AssertionError("four expanded bytes fit a three-byte archive budget");
                } catch (IOException e) {
                    check(e.getMessage().equals("archive_too_large"), e.toString());
                }
                java.io.File originals = files.original(scope, "", "").getParentFile();
                check(Arrays.equals(originals.list(), new String[]{"archives"}) &&
                        new java.io.File(originals, "archives").list().length == 0, "remove staged source and entries");
                Object result = Json.parse(new ReplicaArchive(files).stage(q, scope, 0, 4));
                check(Json.bool(result, "ok"), "exactly four bytes fit the same archive");
            } finally {
                remove(root);
            }
        });
    }

    private static void archiveLimits() {
        test("replica: ZIP bounds, media allowlist, and rollback preserve deduplicated originals", () -> {
            java.io.File root = java.nio.file.Files.createTempDirectory("kozo-archive-limits").toFile();
            try {
                ReplicaAccess access = new ReplicaAccess();
                String origin = "https://kozo.example";
                access.verified(origin, "usr_1");
                String generation = access.unlock(origin, LIN, "");
                ReplicaFiles files = new ReplicaFiles(root, null, access);
                Map<String, Object> q = new java.util.LinkedHashMap<>(Map.of(
                        "owner", LIN, "ws", "ws_1", "generation", generation, "op", "zip_stage"));
                ReplicaFiles.Scope scope = new ReplicaFiles.Scope(q);
                java.io.File existing = files.copy(scope, InputStream.nullInputStream(), 0, "", "png");
                java.io.File originals = existing.getParentFile();

                q.put("restore", true);
                Object result = tryArchive(files, q, archiveBytes(new String[]{"kozo-backup/manifest.json"}, 1, 4097), false);
                check(Json.str(result, "error").equals("invalid_backup"), result.toString());
                q.put("restore", false);

                result = tryArchive(files, q, archiveBytes(new String[0], 10_001, 0), false);
                check(Json.str(result, "error").equals("too_many_archive_entries"), result.toString());
                result = tryArchive(files, q, archiveBytes(new String[]{"oversize.md"}, 1, (64L << 20) + 1), false);
                check(Json.str(result, "error").equals("archive_text_too_large"), result.toString());

                result = tryArchive(files, q, archiveBytes(new String[]{"assets/reused.png", "assets/new.jpg", "assets/unsafe.html"}, 3, 0), false);
                check(Json.str(result, "error").equals("unsupported_archive_entry"), result.toString());
                result = tryArchive(files, q, archiveBytes(new String[]{"assets/unsafe.exe"}, 1, 0), false);
                check(Json.str(result, "error").equals("unsupported_archive_entry"), result.toString());

                result = tryArchive(files, q, archiveBytes(new String[]{"assets/reused.png", "assets/new.jpg"}, 2, 0), true);
                check(Json.str(result, "error").equals("fixture_finish_failed"), result.toString());
                check(Arrays.equals(originals.list((dir, name) -> new java.io.File(dir, name).isFile()), new String[]{existing.getName()}) &&
                        existing.length() == 0, "keep pre-existing original and remove all new originals and source ZIPs");
                check(new java.io.File(originals, "archives").list().length == 0, "remove failed stage directories");

                result = tryArchive(files, q, archiveBytes(new String[]{"assets/photo.heic"}, 1, 0), false);
                check(Json.str(result, "error").equals("unsupported_archive_entry"), "HEIC needs an identified backup");
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                try (var zip = new java.util.zip.ZipOutputStream(bytes)) {
                    zip.putNextEntry(new java.util.zip.ZipEntry("kozo-backup/manifest.json"));
                    zip.write("{\"format\":\"kozo-local-backup\", \"version\": 1}".getBytes(StandardCharsets.UTF_8));
                    zip.closeEntry();
                    zip.putNextEntry(new java.util.zip.ZipEntry("assets/photo.heic"));
                    zip.write(new byte[] {1, 2, 3});
                    zip.closeEntry();
                    for (int i = 0; i < 10_000; i++) {
                        zip.putNextEntry(new java.util.zip.ZipEntry("assets/" + i + "/"));
                        zip.closeEntry();
                    }
                }
                q.put("restore", true);
                result = tryArchive(files, q, bytes.toByteArray(), false);
                check(Json.bool(result, "ok") && Json.num(result, "remaining", 0) == 2, "backup restores HEIC and over 10,000 entries");
            } finally {
                remove(root);
            }
        });
    }

    static KozoCore.Source generated(long n) {
        return new KozoCore.Source() {
            @Override public InputStream open() {
                return new InputStream() {
                    long left = n;
                    @Override public int read() { return left-- > 0 ? 'k' : -1; }
                    @Override public int read(byte[] b, int off, int len) {
                        if (left <= 0) return -1;
                        int k = (int) Math.min(len, left);
                        java.util.Arrays.fill(b, off, off + k, (byte) 'k');
                        left -= k;
                        return k;
                    }
                };
            }

            @Override public long length() { return n; }
        };
    }

    public static void main(String[] args) throws Exception {
        test("Json: quote and parse round trip, nested values and escapes", () -> {
            String s = Json.object("id", 7L, "path", "/a?b=\"c\"\n", "ok", true, "x", new Json.Raw("[1,2.5,null]"));
            Object v = Json.parse(s);
            check(Json.num(v, "id", -1) == 7 && Json.str(v, "path").equals("/a?b=\"c\"\n") && Json.bool(v, "ok"), s);
            check(((List<?>) ((Map<?, ?>) v).get("x")).size() == 3, "array");
            check(Json.str(Json.parse("{\"a\":\"\\u4e2d\\/\"}"), "a").equals("中/"), "unicode escape");
        });

        test("Json: rejects over 128 nested containers before recursing further", () -> {
            Json.parse("[".repeat(128) + "0" + "]".repeat(128));
            for (String deep : List.of("[".repeat(500), "{\"a\":".repeat(500))) {
                try {
                    Json.parse(deep);
                    throw new AssertionError("deep JSON accepted");
                } catch (IllegalArgumentException expected) {
                    check(expected.getMessage().equals("JSON nesting too deep"), expected.toString());
                }
            }
        });

        test("KozoClient: bounds declared and streamed response bodies", () -> {
            HttpURLConnection oversized = new HttpURLConnection(null) {
                @Override public long getContentLengthLong() { return (64L << 20) + 1; }
                @Override public void connect() {}
                @Override public void disconnect() {}
                @Override public boolean usingProxy() { return false; }
            };
            try (var stream = new KozoClient.Stream(200, oversized, InputStream.nullInputStream())) {
                try {
                    stream.readAll();
                    throw new AssertionError("oversized Content-Length accepted");
                } catch (IOException expected) {
                    check(expected.getMessage().equals("response too large"), expected.toString());
                }
            }
            int bound = 32 * 1024;
            try (var stream = new KozoClient.Stream(200, null, generated(bound + 1).open())) {
                try {
                    stream.readAll(bound);
                    throw new AssertionError("oversized stream accepted");
                } catch (IOException expected) {
                    check(expected.getMessage().equals("response too large"), expected.toString());
                }
            }
            try (var stream = new KozoClient.Stream(200, null, generated(bound).open())) {
                check(stream.readAll(bound).length == bound, "accept exactly the byte limit");
            }
        });

        test("CookieJar: WebView sign-in imports only the two Kozo cookies at their paths", () -> {
            CookieJar jar = new CookieJar();
            jar.replaceAll(CookieJar.loginCookies(
                    "sso_session=parent; kozo_access=access; analytics=sample",
                    "sso_session=parent; kozo_access=shadow; kozo_refresh=refresh; analytics=sample"));
            long now = System.currentTimeMillis();
            check(jar.header("/api/v1/auth/me", now).equals("kozo_access=access"), "access cookie at root only");
            check(jar.header("/auth/refresh", now).equals("kozo_refresh=refresh; kozo_access=access"), "only Kozo cookies");
            check(CookieJar.loginCookies("kozo_refresh=wrong-scope", "kozo_access=wrong-scope").isEmpty(),
                    "ignore Kozo names at the wrong lookup path");
        });

        test("CookieJar: paths, Max-Age, Expires, deletion, saved and loaded", () -> {
            CookieJar j = new CookieJar();
            long now = 1_000_000;
            j.take("kozo_access=a1; Path=/; HttpOnly; Max-Age=900", "/auth/password", now);
            j.take("kozo_refresh=r1; Path=/auth; HttpOnly; Max-Age=2592000", "/auth/password", now);
            check(j.header("/api/v1/auth/me", now).equals("kozo_access=a1"), "access only off /auth");
            check(j.header("/auth/refresh", now).equals("kozo_refresh=r1; kozo_access=a1"), j.header("/auth/refresh", now));
            check(!j.header("/authority", now).contains("kozo_refresh"), "/auth is not a prefix of /authority");
            check(j.header("/api", now + 901_000).isEmpty(), "access expired after 15 minutes");
            j.take("kozo_access=; Path=/; Max-Age=0", "/auth/logout", now);
            check(!j.header("/", now).contains("kozo_access"), "deleted by Max-Age=0");
            j.take("old=x; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT", "/", now);
            check(!j.header("/", now).contains("old"), "expired by date");
            j.take("dir=1", "/api/v1/x", now);
            check(j.header("/api/v1/y", now).contains("dir=1") && !j.header("/api/w", now).contains("dir"), "default path");
            CookieJar k = new CookieJar();
            k.load(j.save(), now);
            check(k.header("/auth/refresh", now).equals(j.header("/auth/refresh", now)), "saved and loaded");
        });

        test("ServerUrl: only http(s) origins; invite links of a server and kozo://", () -> {
            check("https://kozo.example.com".equals(ServerUrl.origin("https://Kozo.Example.com/")), "origin");
            check("http://192.168.1.20:8080".equals(ServerUrl.origin("http://192.168.1.20:8080")), "LAN");
            check(ServerUrl.origin("file:///etc/passwd") == null && ServerUrl.origin("https://a/b") == null, "no path");
            check(ServerUrl.origin("https://lin@kozo.example.com") == null && ServerUrl.origin("https://:80") == null, "no userinfo");
            String[] i = ServerUrl.invite("https://kozo.example.com/?invite=s3cr3t");
            check(i != null && i[0].equals("https://kozo.example.com") && i[1].equals("s3cr3t"), "https invite");
            i = ServerUrl.invite("kozo://invite?server=https%3A%2F%2Fkozo.example.com&invite=s%2B3");
            check(i != null && i[0].equals("https://kozo.example.com") && i[1].equals("s+3"), "kozo:// invite");
            check(ServerUrl.invite("https://kozo.example.com/") == null, "no invite");
        });

        test("ServerUrl: HTTP only for local hosts, numeric private networks, and loopback media", () -> {
            for (String url : List.of("http://localhost", "http://127.0.0.1:8080", "http://127.255.1.1",
                    "http://192.168.1.20:8080", "http://10.255.1.1", "http://172.16.0.1", "http://172.31.255.255",
                    "http://169.254.0.1", "http://[::1]:8080", "http://[0:0:0:0:0:0:0:1]:8080",
                    "http://[fd00::1]", "http://[febf::1]", "http://nas.local:8080", "https://example.com")) {
                check(url.equals(ServerUrl.origin(url)), url);
                check(url.equals(ServerUrl.navigationOrigin(url + "/auth/github?return_to=%2F")), url);
            }
            for (String url : List.of("http://example.com", "http://8.8.8.8", "http://172.15.0.1",
                    "http://172.32.0.1", "http://[fec0::1]", "http://[2001:db8::1]", "http://127.00.0.1",
                    "http://127.0.0.1.example.com", "http://localhost.example.com", "http://example.com@localhost")) {
                check(ServerUrl.origin(url) == null && ServerUrl.navigationOrigin(url + "/") == null, url);
            }
            for (String url : List.of("file:///tmp/example", "javascript:void(0)", "content://example/path",
                    "intent://example/path", "//example.com/path")) {
                check(ServerUrl.navigationOrigin(url) == null, url);
            }
            check(ServerUrl.invite("kozo://invite?server=http%3A%2F%2Fexample.com&invite=abc") == null, "public HTTP invite");
            KozoClient client = new KozoClient(new CookieJar(), new Creds());
            client.setOrigin("http://example.com");
            check(client.origin().isEmpty(), "client rejects public cleartext");
            client.setOrigin("http://192.168.1.20:8080");
            check(client.origin().equals("http://192.168.1.20:8080"), "client accepts LAN");
            String media = "http://127.0.0.1:8000/local/media";
            check(ServerUrl.allowsVideo(media + "/clip.mp4", media), "local proxy");
            check(!ServerUrl.allowsVideo(media + "-other/clip.mp4", media), "root path boundary");
            check(!ServerUrl.allowsVideo("http://127.0.0.1:8001/local/media/clip.mp4", media), "root port boundary");
            check(!ServerUrl.allowsVideo("http://nas.local/clip.mp4", media), "external cleartext video blocked");
            check(ServerUrl.allowsVideo("https://example.com/clip.mp4", media), "HTTPS video");
        });

        test("core: taking an earlier invite cannot clear a newer invite", () -> {
            KozoCore core = new KozoCore(new FakePlatform(), "", "", "");
            try {
                core.invited("", "invite-a");
                core.invited("", "invite-b");
                core.tell("kozo.invite_taken", "invite-a");
                check(core.said("kozo.invite").equals("invite-b"), "new invite remains available");
                core.tell("kozo.invite_taken", "invite-b");
                check(core.said("kozo.invite").isEmpty(), "matching invite is consumed");
                core.invited("", "invite-c");
                core.tell("kozo.invite_taken", "");
                check(core.said("kozo.invite").isEmpty(), "legacy acknowledgement still consumes");
            } finally {
                core.close();
            }
        });

        test("core: invite origin follows the selected server", () -> {
            FakePlatform platform = new FakePlatform();
            KozoCore core = new KozoCore(platform, "", "", "");
            try {
                core.invited("https://first.example", "first-choice");
                check(core.said("kozo.origin").equals("https://first.example"), "first invite chooses the server");
                core.useServer("https://FIRST.example/");
                check(core.said("kozo.invite").equals("first-choice"), "same server keeps the current invite");

                check(ServerUrl.invite("kozo://invite?server=https%3A%2F%2Fsecond.example%2Fpath&invite=value") == null,
                        "an invalid explicit origin cannot be treated as the current server");
                core.invited("https://second.example", "foreign-value");
                String replies = core.said("kozo.answers");
                check(replies.contains("\"invite_elsewhere\"") && replies.contains("https://second.example") &&
                        !replies.contains("foreign-value"), "foreign reply carries only its server");
                check(core.said("kozo.invite").equals("first-choice"), "foreign invite keeps the current invite");

                core.invited("https://first.example", "pending-old");
                core.invited("https://third.example", "undelivered");
                core.host("resume");
                core.useServer("https://second.example");
                check(core.said("kozo.invite").isEmpty(), "switch clears the temporary slot");
                check(core.said("kozo.answers").equals("[{\"host\":\"resume\",\"value\":\"\"}]"),
                        "switch drops queued invites and preserves other replies");
                core.invited("", "current-server");
                check(core.said("kozo.invite").equals("current-server"), "originless invite stays on the chosen server");
            } finally {
                core.close();
            }
        });

        test("Sse: names, multi-line data, comments, a blank line ends a message", () -> {
            Sse s = new Sse();
            check(s.line(": keep-alive") == null && s.line("") == null, "comment");
            check(s.line("event: doc.changed") == null && s.line("data: {\"a\":") == null && s.line("data:1}") == null, "fields");
            Sse.Event e = s.line("");
            check(e != null && e.name.equals("doc.changed") && e.data.equals("{\"a\":\n1}"), "event");
            s.line("data: x");
            check(s.line("").name.equals("message"), "default name");
        });

        stores();
        replicaFiles();
        archiveLimits();
        clipboardImages();
        archiveRestoreRequired();
        archiveExpandedLimit();

        try (Stub stub = new Stub()) {
            test("password sign-in: its cookies kept, kozo_refresh sent only to /auth", () -> {
                Creds c = new Creds();
                KozoClient k = new KozoClient(new CookieJar(), c);
                k.setOrigin(stub.origin);
                check(k.request("POST", "/auth/password", "{\"password\":\"nope\"}").status == 401, "wrong password");
                check(k.request("POST", "/auth/password", "{\"password\":\"paper and ink\"}").status == 200, "signed in");
                stub.seen.clear();
                KozoClient.Response me = k.request("GET", "/api/v1/auth/me", null);
                check(me.status == 200 && me.text().contains("lin@example.com"), me.text());
                check(stub.seen.get(0).contains("kozo_access=") && !stub.seen.get(0).contains("kozo_refresh"), stub.seen.get(0));
            });

            test("a burst of 401s shares ONE refresh, then every request is sent again and answered", () -> {
                Creds c = new Creds();
                KozoClient k = new KozoClient(new CookieJar(), c);
                k.setOrigin(stub.origin);
                k.request("POST", "/auth/password", "{\"password\":\"paper and ink\"}");
                stub.access.clear(); // the 15 minutes are over
                stub.refreshes.set(0);
                ExecutorService pool = Executors.newFixedThreadPool(8);
                List<Future<KozoClient.Response>> all = new ArrayList<>();
                for (int i = 0; i < 8; i++) all.add(pool.submit(() -> k.request("GET", "/api/v1/auth/me", null)));
                for (Future<KozoClient.Response> f : all) check(f.get().status == 200, "answered after the refresh");
                pool.shutdown();
                check(stub.refreshes.get() == 1, "refreshes: " + stub.refreshes.get());
                check(c.ended.get() == 0, "the session goes on");
            });

            test("a refresh refused ends the session: 401 answered, said once", () -> {
                Creds c = new Creds();
                KozoClient k = new KozoClient(new CookieJar(), c);
                k.setOrigin(stub.origin);
                k.request("POST", "/auth/password", "{\"password\":\"paper and ink\"}");
                stub.access.clear();
                stub.refreshWorks = false;
                try {
                    check(k.request("GET", "/api/v1/auth/me", null).status == 401, "401");
                    check(c.ended.get() == 1, "ended: " + c.ended.get());
                } finally {
                    stub.refreshWorks = true;
                }
            });

            test("a refresh not answered says nothing of the session: offline, the cookies kept", () -> {
                Creds c = new Creds();
                CookieJar jar = new CookieJar();
                KozoClient k = new KozoClient(jar, c);
                k.setOrigin(stub.origin);
                k.request("POST", "/auth/password", "{\"password\":\"paper and ink\"}");
                stub.access.clear();
                stub.refreshStatus = 503;
                try {
                    KozoClient.Response r = k.request("GET", "/api/v1/auth/me", null);
                    check(r.status == 0 && r.text().contains("\"code\":\"offline\"") && c.ended.get() == 0, r.status + " " + r.text());
                } finally {
                    stub.refreshStatus = 0;
                }
                check(k.request("GET", "/api/v1/auth/me", null).status == 200, "renewed once the server is back");
            });

            test("409 conflict passed through with its body, nothing renewed", () -> {
                Creds c = new Creds();
                KozoClient k = new KozoClient(new CookieJar(), c);
                k.setOrigin(stub.origin);
                k.request("POST", "/auth/password", "{\"password\":\"paper and ink\"}");
                stub.refreshes.set(0);
                KozoClient.Response r = k.request("PUT", "/api/v1/workspaces/ws_1/doc", "{\"path\":\"a.md\",\"content\":\"x\",\"base_rev\":\"r1\"}");
                check(r.status == 409 && r.text().contains("current_content"), r.text());
                check(stub.refreshes.get() == 0, "no refresh");
            });

            test("API token: Bearer, no cookie; a refused token is said and never refreshed", () -> {
                Creds c = new Creds();
                KozoClient k = new KozoClient(new CookieJar(), c);
                k.setOrigin(stub.origin);
                c.token = "kozo_pat_good";
                check(k.request("GET", "/api/v1/auth/me", null).status == 200, "token works");
                stub.refreshes.set(0);
                c.token = "kozo_pat_revoked";
                check(k.request("GET", "/api/v1/auth/me", null).status == 401, "refused");
                check(c.refused.get() == 1 && c.token.isEmpty() && stub.refreshes.get() == 0, "refused, forgotten, no refresh");
            });

            test("offline: status 0 and kozo.js's offline answer; no server chosen sends nothing", () -> {
                KozoClient k = new KozoClient(new CookieJar(), new Creds());
                k.setOrigin("http://127.0.0.1:1");
                KozoClient.Response r = k.request("GET", "/api/v1/auth/me", null);
                check(r.status == 0 && r.text().contains("\"code\":\"offline\""), r.text());
                k.setOrigin("javascript:alert(1)");
                check(k.origin().isEmpty() && k.request("GET", "/x", null).status == 0, "not an origin");
            });

            test("core: requests answered in the program's protocol, token kept once auth.me takes it", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "", "");
                core.tell("kozo.token", "kozo_pat_good");
                core.tell("kozo.request", Json.object("id", 1L, "method", "GET", "path", "/api/v1/auth/me", "body", "", "save", false));
                String a = await(core, "\"id\":1");
                Object list = Json.parse(a);
                Object first = ((List<?>) list).get(0);
                check(Json.num(first, "status", 0) == 200 && Json.str(first, "body").contains("usr_1"), a);
                check(p.token.equals("kozo_pat_good") && p.wakes.get() > 0, "token kept, frame asked for");
                core.tell("kozo.token", "kozo_pat_revoked");
                core.tell("kozo.request", Json.object("id", 2L, "method", "GET", "path", "/api/v1/auth/me", "body", "", "save", false));
                check(await(core, "\"id\":2").contains("\"status\":401") && p.token.isEmpty(), "refused token forgotten");
                core.close();
            });

            test("core: sign-in page URL, server switch forgets cookies; logout forgets everything", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "", "");
                core.tell("kozo.sign_in", "/auth/github");
                check(p.loginUrl.equals(stub.origin + "/auth/github?return_to=%2F%3Fkozo_app%3Dsigned_in"), p.loginUrl);
                core.tell("kozo.sign_in", "//evil.example/x");
                check(p.loginUrl.startsWith(stub.origin), "same-site paths only");
                core.signedIn(Collections.singletonList(new String[] {"kozo_access", "a0", "/"}));
                check(await(core, "signed_in").contains("\"host\":\"signed_in\"") && p.cookies.contains("kozo_access"), "cookies kept");
                p.copied = new byte[]{1};
                core.tell("kozo.server", "https://other.example");
                check(p.copied == null, "server switch clears clipboard images");
                check(p.origin.equals("https://other.example") && p.cookies.isEmpty(), "another server, nothing of the first");
                core.tell("kozo.server", stub.origin);
                core.tell("kozo.request", Json.object("id", 3L, "method", "POST", "path", "/auth/password", "body", "{\"password\":\"paper and ink\"}", "save", false));
                await(core, "\"id\":3");
                check(p.cookies.contains("kozo_refresh"), "cookies of the password sign-in kept");
                p.copied = new byte[]{1};
                core.tell("kozo.request", Json.object("id", 4L, "method", "POST", "path", "/auth/logout", "body", "", "save", false));
                await(core, "\"id\":4");
                check(p.copied == null, "logout clears clipboard images");
                check(p.cookies.isEmpty() && p.token.isEmpty(), "nothing left after signing out: " + p.cookies);
                core.close();
            });

            test("core: pickers keep their local targets; import-only never takes media", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "", "");
                java.io.File root = java.nio.file.Files.createTempDirectory("kozo-pickers").toFile();
                try {
                    core.setReplicaRoot(root);
                    core.setStore(arg -> Json.object("ok", true));
                    String owner = Paths.encode(stub.origin) + "/local";
                    core.tell("kozo.store", Json.object("id", 111, "op", "unlock", "owner", owner));
                    String generation = Json.str(((List<?>) Json.parse(await(core, "\"store\":111"))).get(0), "generation");
                    check(!generation.isEmpty(), "local workspace authorized");
                    String first = Json.object("owner", owner, "generation", generation, "ws", "ws_1", "uid", 11);
                    String second = Json.object("owner", owner, "generation", generation, "ws", "ws_2", "uid", 12);
                    core.tell("kozo.pick_import", first);
                    core.tell("kozo.pick", second);
                    check(p.pickImports.get() == 1 && p.picks.get() == 1, "both native pickers");
                    check(p.lastPickImportWs.equals(first) && p.lastPickWs.equals(second), "frozen targets");
                    check(!core.handlePicked(first, "photo.png", "image/png", generated(8), true), "image not imported");
                    check(!core.handlePicked(first, "clip.mp4", "video/mp4", generated(8), true), "video not imported");
                    check(core.handlePicked(second, "note.md", "text/markdown", generated(8), false), "markdown accepted");
                    Object markdown = Json.parse(Json.str(((List<?>) Json.parse(await(core, "note.md"))).get(0), "value"));
                    check(Json.str(markdown, "ws").equals("ws_2") && Json.num(markdown, "uid", 0) == 12 &&
                            Json.str(markdown, "kind").equals("markdown"), "markdown keeps the second pick");
                    check(core.handlePicked(first, "notes.zip", "application/zip", generated(10), true), "zip accepted");
                    Object zip = Json.parse(Json.str(((List<?>) Json.parse(await(core, "notes.zip"))).get(0), "value"));
                    check(Json.str(zip, "ws").equals("ws_1") && Json.num(zip, "uid", 0) == 11 &&
                            Json.str(zip, "kind").equals("zip"), "zip keeps the first pick");
                    check(KozoCore.kindOf("IMG_1.HEIC", "image/heic", false).equals("asset") &&
                            KozoCore.kindOf("a.txt", "text/plain", false).isEmpty(), "kinds");
                } finally {
                    core.close();
                    remove(root);
                }
            });

            test("core: an export saved where the person says, only its name answered", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                core.tell("kozo.request", Json.object("id", 5L, "method", "GET", "path", "/api/v1/workspaces/ws_1/export/doc?path=a.md&format=md", "body", "", "save", true));
                String a = await(core, "\"id\":5");
                check(a.contains("{\\\"name\\\":\\\"a.md\\\"}") && !a.contains("data_base64"), a);
                check(p.savedName.equals("a.md") && new String(p.saved, StandardCharsets.UTF_8).equals("# A\n"), "saved");
                core.close();
            });

            test("core: the workspace's events, by name, unknown ones dropped", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                java.io.File root = java.nio.file.Files.createTempDirectory("kozo-events").toFile();
                core.setReplicaRoot(root);
                core.setStore(arg -> Json.object("ok", true));
                core.tell("kozo.request", Json.object("id", 201, "method", "GET", "path", "/api/v1/auth/me"));
                await(core, "\"id\":201");
                String owner = Paths.encode(stub.origin) + "/usr_1";
                core.tell("kozo.store", Json.object("id", 202, "op", "unlock", "owner", owner));
                String generation = Json.str(((List<?>) Json.parse(await(core, "\"store\":202"))).get(0), "generation");
                stub.events = new CountDownLatch(1);
                core.tell("kozo.subscribe", Json.object("owner", owner, "generation", generation, "ws", "ws_1", "server_ws", "ws_1"));
                String a = await(core, "workspace.changed");
                stub.events.countDown();
                check(a.contains("\"event\":\"doc.changed\"") && a.contains("\"ws\":\"ws_1\"") && a.contains("\\\"rev\\\":\\\"r2\\\"") && !a.contains("something.else") && a.contains("folder.moved"), a);
                core.close();
                remove(root);
            });

            test("media reader: verified offline Range and HEAD; strangers 404", () -> {
                KozoCore core = new KozoCore(new FakePlatform(), stub.origin, "", "");
                java.io.File root = java.nio.file.Files.createTempDirectory("kozo-local-media").toFile();
                MediaProxy proxy = new MediaProxy(core);
                try {
                    core.setReplicaRoot(root);
                    core.setMediaRoot(proxy.root());
                    core.setStore(arg -> Json.object("ok", true));
                    String owner = Paths.encode(stub.origin) + "/local";
                    core.tell("kozo.store", Json.object("id", 301, "op", "unlock", "owner", owner));
                    Object unlock = ((List<?>) Json.parse(await(core, "\"store\":301"))).get(0);
                    Map<String, Object> q = new java.util.LinkedHashMap<>();
                    q.put("owner", owner);
                    q.put("ws", "local_1");
                    q.put("generation", Json.str(unlock, "generation"));
                    ReplicaFiles files = core.replicaFiles();
                    Object pick = Json.parse(files.picked(Json.encode(q), "asset", "image.png", "image/png", generated(1000)));
                    q.put("source", Json.str(Json.parse(Json.str(pick, "value")), "source"));
                    q.put("op", "asset_stage");
                    LocalStore store = arg -> Json.object("ok", true);
                    Object asset = ((Map<?, ?>) Json.parse(files.answer(q, store))).get("asset");
                    q.put("hash", Json.str(asset, "hash"));
                    q.put("ext", "png");
                    q.put("op", "asset_open");
                    String url = Json.str(Json.parse(files.answer(q, store)), "url");
                    HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
                    c.setRequestProperty("Range", "bytes=10-19");
                    check(c.getResponseCode() == 206 && "bytes 10-19/1000".equals(c.getHeaderField("Content-Range")), "206");
                    check(Arrays.equals(c.getInputStream().readAllBytes(), "kkkkkkkkkk".getBytes(StandardCharsets.US_ASCII)), "exact offline bytes");
                    HttpURLConnection head = (HttpURLConnection) new URL(url).openConnection();
                    head.setRequestMethod("HEAD");
                    check(head.getResponseCode() == 200 && "1000".equals(head.getHeaderField("Content-Length")) &&
                            "no-store".equals(head.getHeaderField("Cache-Control")), "HEAD");
                    HttpURLConnection bad = (HttpURLConnection) new URL(url.replace("/media", "x/media")).openConnection();
                    check(bad.getResponseCode() == 404, "wrong secret");
                    HttpURLConnection up = (HttpURLConnection) new URL(proxy.root() + "/../../etc/passwd").openConnection();
                    check(up.getResponseCode() == 404, "unknown path");
                    // Over-limit request headers (>64) are rejected with 431.
                    int port = new URL(proxy.root()).getPort();
                    try (java.net.Socket sock = new java.net.Socket("127.0.0.1", port)) {
                        StringBuilder req = new StringBuilder("GET /bad HTTP/1.1\r\nHost: 127.0.0.1\r\n");
                        for (int i = 0; i < 70; i++) req.append("X-H-").append(i).append(": v\r\n");
                        req.append("\r\n");
                        sock.getOutputStream().write(req.toString().getBytes(StandardCharsets.ISO_8859_1));
                        sock.getOutputStream().flush();
                        String line = new java.io.BufferedReader(new java.io.InputStreamReader(sock.getInputStream(), StandardCharsets.ISO_8859_1)).readLine();
                        check(line != null && line.contains("431"), "expected 431, got " + line);
                    }
                } finally {
                    proxy.close();
                    core.close();
                    remove(root);
                }
            });

            test("client & cookie jar reliability: Max-Age overflow clamp, atomic replaceAll, and sendOnce 401 renewal", () -> {
                CookieJar jar = new CookieJar();
                jar.take("big=1; Path=/; Max-Age=9223372036854775807", "/", 1000L);
                check("big=1".equals(jar.header("/", 2000L)), "Max-Age overflow must clamp instead of wrapping negative");
                AtomicInteger changes = new AtomicInteger();
                jar.onChange(changes::incrementAndGet);
                long g0 = jar.generation();
                jar.replaceAll(Arrays.asList(new String[] {"kozo_access", "a0", "/"}, new String[] {"kozo_refresh", stub.refreshToken, "/auth"}));
                check(jar.generation() == g0 + 1 && changes.get() == 1 && jar.header("/auth/refresh", 2000L).contains("kozo_refresh=" + stub.refreshToken),
                        "replaceAll bumps generation and fires onChange once");
                KozoClient.Credentials creds = new KozoClient.Credentials() {
                    @Override public String token() { return ""; }
                    @Override public void tokenRefused() {}
                    @Override public void sessionEnded() {}
                };
                KozoClient client = new KozoClient(jar, creds);
                client.setOrigin(stub.origin);
                stub.refreshes.set(0);
                stub.access.clear();
                KozoClient.Response res = client.sendOnce("PUT", "/api/v1/workspaces/ws_1/doc",
                        KozoClient.bytes("{\"path\":\"a.md\",\"content\":\"x\",\"base_rev\":\"r1\"}".getBytes(StandardCharsets.UTF_8)),
                        "application/json", Collections.emptyMap());
                check(res.status == 409 && stub.refreshes.get() == 1, "sendOnce renews 401 via /auth/refresh: status=" + res.status + " refreshes=" + stub.refreshes.get());
            });

            test("legacy store: corrupt stable file falls back to valid .tmp", () -> {
                java.io.File root = java.nio.file.Files.createTempDirectory("kozo-legacy-tmp").toFile();
                try {
                    String owner = "https%3A%2F%2Fkozo.example/usr_1";
                    String key = owner + "/ws_1/a.md";
                    java.io.File docsDir = new java.io.File(new java.io.File(root, LegacyStore.name(owner)), "docs");
                    docsDir.mkdirs();
                    String hash = LegacyStore.name(key);
                    java.nio.file.Files.writeString(new java.io.File(docsDir, hash).toPath(), "corrupt-no-newline", StandardCharsets.UTF_8);
                    String validRecord = Json.object("key", key, "seq", 7L, "dirty", true, "updated", 10L, "head", "{}") + "\n" + Json.quote("# Recovered") + "\n";
                    java.nio.file.Files.writeString(new java.io.File(docsDir, hash + ".tmp").toPath(), validRecord, StandardCharsets.UTF_8);
                    List<String> seen = new ArrayList<>();
                    new LegacyStore(root).readOwner(owner, (k, seq, dirty, updated, head, body) -> {
                        if (k.equals(key) && seq == 7L && "# Recovered".equals(body)) seen.add(k);
                    }, (k, v) -> {});
                    check(seen.size() == 1, "recovered from .tmp");
                } finally {
                    remove(root);
                }
            });

            test("replica asset_save and asset_copy export verified image bytes without mutating original", () -> {
                java.io.File root = java.nio.file.Files.createTempDirectory("kozo-asset-ops").toFile();
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "", "");
                core.setStore(arg -> Json.object("ok", true));
                core.setReplicaRoot(root);
                try {
                    String owner = Paths.encode(stub.origin) + "/local";
                    core.tell("kozo.store", Json.object("id", 1L, "op", "unlock", "owner", owner, "ws", ""));
                    String unlockRaw = await(core, "\"store\":1");
                    String gen = Json.str(((List<?>) Json.parse(unlockRaw)).get(0), "generation");
                    byte[] png = new byte[]{(byte) 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4};
                    Map<String, Object> q = new java.util.LinkedHashMap<>();
                    q.put("owner", owner);
                    q.put("ws", "local_1");
                    q.put("generation", gen);
                    ReplicaFiles files = core.replicaFiles();
                    Object pick = Json.parse(files.picked(Json.encode(q), "asset", "desk.png", "image/png", new KozoCore.Source() {
                        @Override public InputStream open() { return new java.io.ByteArrayInputStream(png); }
                        @Override public long length() { return png.length; }
                    }));
                    q.put("source", Json.str(Json.parse(Json.str(pick, "value")), "source"));
                    q.put("op", "asset_stage");
                    Object asset = ((Map<?, ?>) Json.parse(files.answer(q, arg -> Json.object("ok", true)))).get("asset");
                    String hash = Json.str(asset, "hash");

                    core.tell("kozo.store", Json.object("id", 21L, "op", "asset_save", "owner", owner, "ws", "local_1",
                            "generation", gen, "hash", hash, "ext", "png", "name", "Desk Photo.png"));
                    String saveAns = await(core, "\"store\":21");
                    check(saveAns.contains("\"ok\":true") && "Desk Photo.png".equals(p.savedName) && Arrays.equals(p.saved, png),
                            "asset_save failed: " + saveAns);

                    core.tell("kozo.store", Json.object("id", 22L, "op", "asset_copy", "owner", owner, "ws", "local_1",
                            "generation", gen, "hash", hash, "ext", "png"));
                    String copyAns = await(core, "\"store\":22");
                    check(copyAns.contains("\"ok\":true") && "image/png".equals(p.copiedType) && Arrays.equals(p.copied, png),
                            "asset_copy failed: " + copyAns);

                    core.tell("kozo.store", Json.object("id", 23L, "op", "asset_copy", "owner", owner, "ws", "local_1",
                            "generation", gen, "hash", hash, "ext", "png"));
                    String copyAgain = await(core, "\"store\":23");
                    check(copyAgain.contains("\"ok\":true") && Arrays.equals(p.copied, png), "original preserved across copies");
                } finally {
                    core.close();
                    remove(root);
                }
            });
        }

        System.out.println(passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }
}
