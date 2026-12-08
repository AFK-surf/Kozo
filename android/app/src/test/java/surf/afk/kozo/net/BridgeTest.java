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
        volatile String origin = "", token = "", cookies = "", loginUrl = "", savedName = "";
        volatile byte[] saved;

        @Override public void wake() { wakes.incrementAndGet(); }
        @Override public void keepOrigin(String o) { origin = o; }
        @Override public void keepToken(String t) { token = t; }
        @Override public void keepCookies(String c) { cookies = c; }
        @Override public void pick(String ws) { picks.incrementAndGet(); lastPickWs = ws; }
        @Override public void pickImport(String ws) { pickImports.incrementAndGet(); lastPickImportWs = ws; }
        @Override public void save(String name, String type, byte[] data, Consumer<Boolean> done) { savedName = name; saved = data; done.accept(true); }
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

    static String doc(String key, long seq, boolean dirty, String body) {
        return Json.object("key", key, "seq", seq, "dirty", dirty, "updated", 1L, "head", "{\"title\":\"纸\"}", "body", body);
    }

    static Object ask(LocalStore s, String op, Object... kv) {
        Object[] all = new Object[kv.length + 4];
        all[0] = "id"; all[1] = 7L; all[2] = "op"; all[3] = op;
        System.arraycopy(kv, 0, all, 4, kv.length);
        return Json.parse(s.answer(Json.object(all)));
    }

    static Object commit(LocalStore s, String puts, String dels) {
        return ask(s, "commit", "put", new Json.Raw("[" + puts + "]"), "del", new Json.Raw("[" + dels + "]"));
    }

    static List<?> docsOf(LocalStore s, String owner) {
        return (List<?>) ((Map<?, ?>) ask(s, "open", "owner", owner)).get("docs");
    }

    static String bodyOf(LocalStore s, String key) {
        Object d = ((Map<?, ?>) ask(s, "get", "key", key)).get("doc");
        return d == null ? null : Json.str(d, "body");
    }

    static java.io.File fileOf(java.io.File root, String owner, String key) {
        return new java.io.File(new java.io.File(new java.io.File(root, LocalStore.name(owner)), "docs"), LocalStore.name(key));
    }

    static void remove(java.io.File f) {
        java.io.File[] below = f.listFiles();
        if (below != null) for (java.io.File b : below) remove(b);
        f.delete();
    }

    static void stores() throws Exception {
        java.io.File root = java.nio.file.Files.createTempDirectory("kozo-store").toFile();
        String key = LIN + "/ws_1/notes%2F..%2F..%2F%E7%BA%B8.md";
        String words = "# 纸与字\r\n\"引\"\\\t\u0001\n";
        try {
            test("store: written and read again by the next start, unsent whole, the rest by their heads", () -> {
                LocalStore s = new LocalStore(root);
                Object r = commit(s, doc(key, 0, true, words) + "," + doc(LIN + "/ws_1/clean.md", 0, false, "c"), "");
                check(Json.bool(r, "ok") && r.toString().contains("seqs=[1, 2]"), r.toString());
                check(Json.bool(ask(s, "keep_folder", "key", LIN + "/ws_1/", "value", "{}"), "ok"), "folder");
                check(Json.bool(ask(s, "keep_session", "key", "o", "value", "{\"u\":1}"), "ok"), "session");
                LocalStore t = new LocalStore(root);
                List<?> docs = docsOf(t, LIN);
                check(docs.size() == 2, docs.toString());
                for (Object d : docs) check(Json.str(d, "body").equals(Json.bool(d, "dirty") ? words : ""), d.toString());
                check(words.equals(bodyOf(t, key)) && "c".equals(bodyOf(t, LIN + "/ws_1/clean.md")) && bodyOf(t, LIN + "/x") == null, "each whole");
                check(Json.str(ask(t, "session", "key", "o"), "value").equals("{\"u\":1}"), "session read");
                check(commit(t, doc(key, 1, true, words + "2"), "").toString().contains("seqs=[3]"), "counted on");
            });

            test("store: nothing of one person's is another's; signing out keeps what is unsent", () -> {
                LocalStore s = new LocalStore(root);
                check(docsOf(s, MIRA).isEmpty() && docsOf(s, "https%3A%2F%2Fother.example/usr_1").isEmpty(), "nothing");
                commit(s, doc(MIRA + "/ws_1/a.md", 0, false, "mira"), "");
                ask(s, "forget", "owner", LIN);
                List<?> left = docsOf(s, LIN);
                check(left.size() == 1 && Json.str(left.get(0), "body").equals(words + "2"), left.toString());
                check(docsOf(s, MIRA).size() == 1, "hers untouched");
            });

            test("store: the app ended while writing: a half file beside is let go of, the one in place is whole", () -> {
                java.io.File f = fileOf(root, LIN, key);
                java.io.File tmp = new java.io.File(f.getPath() + ".tmp");
                byte[] whole = java.nio.file.Files.readAllBytes(f.toPath());
                for (int cut : new int[] {0, 1, 40, whole.length / 2, whole.length - 1}) {
                    java.nio.file.Files.write(tmp.toPath(), java.util.Arrays.copyOf(whole, cut));
                    LocalStore s = new LocalStore(root);
                    check(docsOf(s, LIN).size() == 1 && bodyOf(s, key).equals(words + "2") && !tmp.exists(), "cut at " + cut);
                }
            });

            test("store: ended after writing, before the move: the newer words are taken", () -> {
                LocalStore s = new LocalStore(root);
                java.io.File f = fileOf(root, LIN, key);
                java.io.File tmp = new java.io.File(f.getPath() + ".tmp");
                byte[] old = java.nio.file.Files.readAllBytes(f.toPath());
                commit(s, doc(key, 3, true, "newest"), "");
                java.nio.file.Files.move(f.toPath(), tmp.toPath());
                java.nio.file.Files.write(f.toPath(), old);
                check(bodyOf(new LocalStore(root), key).equals(words + "2"), "as if ended there");
                LocalStore t = new LocalStore(root);
                check(docsOf(t, LIN).toString().contains("newest") && !tmp.exists(), "taken");
                // An older one beside never replaces it.
                java.nio.file.Files.write(tmp.toPath(), old);
                LocalStore u = new LocalStore(root);
                docsOf(u, LIN);
                check(bodyOf(u, key).equals("newest") && !tmp.exists(), "not gone back");
            });

            test("store: a rename writes the new before it lets go of the old", () -> {
                LocalStore s = new LocalStore(root) {
                    @Override void write(java.io.File f, byte[] data) throws IOException {
                        check(fileOf(root, LIN, key).isFile(), "the old one is still there");
                        super.write(f, data);
                    }
                };
                docsOf(s, LIN);
                Object r = commit(s, doc(LIN + "/ws_1/b.md", 0, true, "newest"), Json.object("key", key, "to", LIN + "/ws_1/b.md", "seq", 4L));
                check(Json.bool(r, "ok") && bodyOf(s, key) == null && bodyOf(s, LIN + "/ws_1/b.md").equals("newest"), r.toString());
            });

            test("store: no room: what the server has goes first; none at all is said, what is there stays", () -> {
                final int[] failing = {1};
                LocalStore s = new LocalStore(root) {
                    @Override void write(java.io.File f, byte[] data) throws IOException {
                        if (failing[0] > 0) {
                            failing[0]--;
                            throw new IOException("No space left on device");
                        }
                        super.write(f, data);
                    }
                };
                Object stale = commit(s, doc(LIN + "/ws_1/b.md", 1, true, "older"), "");
                check(!Json.bool(stale, "ok") && stale.toString().contains("newest"), "made on an older one: refused, with what is there");
                long seq = Json.num(docsOf(s, LIN).get(0), "seq", 0);
                check(Json.bool(commit(s, doc(LIN + "/ws_1/b.md", seq, true, "more"), ""), "ok"), "kept at the second try");
                check(docsOf(s, MIRA).isEmpty() && bodyOf(s, LIN + "/ws_1/b.md").equals("more"), "a clean one made room");
                failing[0] = 2;
                Object r = commit(s, doc(LIN + "/ws_1/b.md", 0, true, "lost?"), "");
                check(!Json.bool(r, "ok") && Json.str(r, "error").contains("No space"), r.toString());
                check(bodyOf(s, LIN + "/ws_1/b.md").equals("more"), "as it was: " + bodyOf(s, LIN + "/ws_1/b.md"));
            });

            test("store: no folder to write in, a question that is none: answered, never thrown", () -> {
                java.io.File file = new java.io.File(root, "a-file");
                java.nio.file.Files.write(file.toPath(), new byte[] {1});
                LocalStore s = new LocalStore(file);
                check(!Json.bool(commit(s, doc(key, 0, true, "x"), ""), "ok") && docsOf(s, LIN).isEmpty(), "not kept");
                check(s.answer("{").contains("\"ok\":false"), "answered");
                LocalStore none = new LocalStore(null);
                for (String op : new String[] {"session", "keep_session", "keep_folder", "open", "get", "forget"}) {
                    Object r = ask(none, op, "key", key, "owner", LIN, "value", "v");
                    check(!Json.bool(r, "ok") && Json.num(r, "store", 0) == 7, op + ": " + r);
                }
                check(!Json.bool(commit(none, doc(key, 0, true, "x"), ""), "ok"), "commit");
                check(!new java.io.File(LocalStore.name(LIN)).exists() && !new java.io.File("session").exists(), "nothing written where the app runs");
            });

            test("core: the store on its own thread, in order, with no server at all; the network said", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, "http://127.0.0.1:1", "", "");
                core.setStore(new LocalStore(root));
                for (long i = 1; i <= 20; i++) {
                    core.tell("kozo.store", Json.object("id", i, "op", "commit", "put", new Json.Raw("[" + doc(LIN + "/ws_1/fast.md", 0, true, "v" + i) + "]"), "del", new Json.Raw("[]")));
                }
                core.tell("kozo.store", Json.object("id", 21L, "op", "get", "key", LIN + "/ws_1/fast.md"));
                check(await(core, "\"store\":21").contains("\"body\":\"v20\""), "the last one");
                core.host("offline");
                check(await(core, "offline").contains("\"host\":\"offline\""), "said");
                KozoCore bare = new KozoCore(p, "", "", "");
                bare.tell("kozo.store", Json.object("id", 1L, "op", "open", "owner", LIN));
                check(await(bare, "\"store\":1").contains("\"store\":1"), "answered without one");
                core.close();
                bare.close();
            });
        } finally {
            remove(root);
        }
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
            check(!j.has("kozo_access", now), "deleted by Max-Age=0");
            j.take("old=x; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT", "/", now);
            check(!j.has("old", now), "expired by date");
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
                core.tell("kozo.server", "https://other.example");
                check(p.origin.equals("https://other.example") && p.cookies.isEmpty(), "another server, nothing of the first");
                core.tell("kozo.server", stub.origin);
                core.tell("kozo.request", Json.object("id", 3L, "method", "POST", "path", "/auth/password", "body", "{\"password\":\"paper and ink\"}", "save", false));
                await(core, "\"id\":3");
                check(p.cookies.contains("kozo_refresh"), "cookies of the password sign-in kept");
                core.tell("kozo.request", Json.object("id", 4L, "method", "POST", "path", "/auth/logout", "body", "", "save", false));
                await(core, "\"id\":4");
                check(p.cookies.isEmpty() && p.token.isEmpty(), "nothing left after signing out: " + p.cookies);
                core.close();
            });

            test("core: a 48 MB video streamed to PUT …/assets with its length, never held whole", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                core.tell("kozo.subscribe", "");
                core.tell("kozo.pick", "ws_1\n42");
                long n = 48L << 20;
                core.upload("trip film.mp4", "video/mp4", generated(n));
                String a = await(core, "\"upload\"");
                check(a.contains("\"upload\":\"trip film.mp4\"") && a.contains("\"status\":201")
                        && a.contains("\"ws\":\"ws_1\"") && a.contains("\"uid\":42"), a);
                check(stub.uploaded.get() == n && stub.uploadLength.equals(String.valueOf(n)), "bytes " + stub.uploaded.get() + " length " + stub.uploadLength);
                check(a.contains("name=trip%20film.mp4"), "name encoded: " + a);
                core.close();
            });

            test("core: Markdown and ZIP imports as import.markdown / import.zip", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                core.tell("kozo.pick", "ws_1");
                byte[] md = "# 纸\n".getBytes(StandardCharsets.UTF_8);
                core.importFile("纸.md", new KozoCore.Source() {
                    @Override public InputStream open() { return new java.io.ByteArrayInputStream(md); }
                    @Override public long length() { return md.length; }
                });
                check(await(core, "\"import\"").contains("\"status\":200"), "imported");
                check(stub.imported.startsWith("markdown ") && stub.imported.contains("\"content\":\"# 纸\\n\""), stub.imported);
                core.importFile("notes.zip", generated(10));
                await(core, "notes.zip");
                check(stub.imported.startsWith("zip ") && stub.imported.contains("\"data_base64\":\"a2tra2tra2traw==\""), stub.imported);
                check(KozoCore.kindOf("IMG_1.HEIC", "image/heic").equals("upload") && KozoCore.kindOf("a.txt", "text/plain").isEmpty(), "kinds");
                core.close();
            });

            test("core: kozo.pick_import uses import-only picker and rejects media uploads", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                stub.uploaded.set(0);
                stub.imported = "";
                core.tell("kozo.pick_import", "ws_1");
                check(p.pickImports.get() == 1 && p.picks.get() == 0, "pickImport called instead of pick");
                check(!core.handlePicked("photo.png", "image/png", generated(8), true), "png rejected in import-only mode");
                check(!core.handlePicked("clip.mp4", "video/mp4", generated(8), true), "mp4 rejected in import-only mode");
                check(stub.uploaded.get() == 0, "no asset upload triggered");
                byte[] md = "# Import\n".getBytes(StandardCharsets.UTF_8);
                check(core.handlePicked("note.md", "text/markdown", new KozoCore.Source() {
                    @Override public InputStream open() { return new java.io.ByteArrayInputStream(md); }
                    @Override public long length() { return md.length; }
                }, true), "md accepted in import-only mode");
                check(await(core, "note.md").contains("\"status\":200"), "md imported");
                check(stub.importedWs.equals("ws_1") && stub.imported.startsWith("markdown ") && stub.imported.contains("\"name\":\"note.md\""), stub.imported);
                core.close();
            });

            test("core: cancelled kozo.pick_import in ws_1 never hijacks subsequent kozo.pick import in ws_2", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                stub.imported = "";
                stub.importedWs = "";
                // Start import-only picker in ws_1 and cancel without picking any file.
                core.tell("kozo.pick_import", "ws_1");
                check(p.lastPickImportWs.equals("ws_1"), "pickImport bound to ws_1");
                // Switch to ws_2 and pick a .md file via normal picker.
                core.tell("kozo.pick", "ws_2\n1");
                check(p.lastPickWs.equals("ws_2"), "pick bound to ws_2");
                byte[] md = "# Workspace Two\n".getBytes(StandardCharsets.UTF_8);
                check(core.handlePicked(p.lastPickWs, "two.md", "text/markdown", new KozoCore.Source() {
                    @Override public InputStream open() { return new java.io.ByteArrayInputStream(md); }
                    @Override public long length() { return md.length; }
                }, false), "md imported in ws_2");
                check(await(core, "two.md").contains("\"status\":200"), "import succeeded");
                check(stub.importedWs.equals("ws_2"), "import landed in ws_2, not ws_1: " + stub.importedWs);
                core.close();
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
                stub.events = new CountDownLatch(1);
                core.tell("kozo.subscribe", "ws_1");
                String a = await(core, "workspace.changed");
                stub.events.countDown();
                check(a.contains("\"event\":\"doc.changed\"") && a.contains("\"ws\":\"ws_1\"") && a.contains("\\\"rev\\\":\\\"r2\\\"") && !a.contains("something.else") && a.contains("folder.moved"), a);
                core.close();
            });

            test("media reader: Range passed to the server with the credential, 206 handed back; strangers 404", () -> {
                FakePlatform p = new FakePlatform();
                KozoCore core = new KozoCore(p, stub.origin, "kozo_pat_good", "");
                core.tell("kozo.subscribe", "ws_1");
                MediaProxy proxy = new MediaProxy(core.client(), core::workspace);
                HttpURLConnection c = (HttpURLConnection) new URL(proxy.root() + "/assets/7a/7a3f.png").openConnection();
                c.setRequestProperty("Range", "bytes=10-19");
                check(c.getResponseCode() == 206 && "bytes 10-19/1000".equals(c.getHeaderField("Content-Range")), "206");
                byte[] b = c.getInputStream().readAllBytes();
                check(b.length == 10 && b[0] == 10 && b[9] == 19 && stub.lastRange.equals("bytes=10-19"), "bytes");
                HttpURLConnection bad = (HttpURLConnection) new URL(proxy.root().replace("/media", "x/media") + "/assets/7a/7a3f.png").openConnection();
                check(bad.getResponseCode() == 404, "wrong secret");
                HttpURLConnection up = (HttpURLConnection) new URL(proxy.root() + "/../../etc/passwd").openConnection();
                check(up.getResponseCode() == 404, "no way out of the workspace");
                check(proxy.serverPath(proxy.root() + "/assets/7a/7a3f.png").equals("/api/v1/workspaces/ws_1/assets/7a3f.png"), "path");
                proxy.close();
                core.close();
            });
        }

        System.out.println(passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }
}
