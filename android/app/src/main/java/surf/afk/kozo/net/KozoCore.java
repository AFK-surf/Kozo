package surf.afk.kozo.net;

import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.Map;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;

/**
 * The app's side of the program's calls (ui/packages/kozo_android/src/main.pion has the protocol), as the web page's
 * kozo.js is the browser's: every request, the event stream, uploads and imports run on the bridge's own threads,
 * their answers queued for the program, which takes them before its next frame ({@code said kozo.answers}) and is
 * woken for one as each arrives. Nothing here waits on the program's thread, and nothing the program calls here waits
 * on the network. Pure Java: Android's side ({@link Platform}) keeps what lasts and talks to the system.
 */
public final class KozoCore {
    /** What only the system can do, and what is kept between starts. */
    public interface Platform {
        /** A frame wanted: an answer is waiting. */
        void wake();

        /** Keeps the server chosen ("" none). */
        void keepOrigin(String origin);

        /** Keeps the API token in use, privately ("" none). */
        void keepToken(String token);

        /** Keeps the cookies ({@link CookieJar#save}). */
        void keepCookies(String saved);

        /** The system's document picker for media, Markdown and ZIP files (scoped to a device workspace). */
        void pick(String workspace);

        /** The system's document picker restricted to Markdown and ZIP imports only. */
        void pickImport(String workspace);

        /** Saves an export where the person says ({@code done(true)} once written, false where they declined). */
        void save(String name, String type, byte[] data, Consumer<Boolean> done);

        default void saveFile(String name, String type, Source source, Consumer<Boolean> done) {
            done.accept(false);
        }

        void clearClipboardImages();

        default void copyImage(String name, String type, Source source, Consumer<Boolean> done) {
            done.accept(false);
        }

        /** The server's sign-in page at {@code url} in a login screen, back with its cookies ({@link #signedIn}). */
        void openLogin(String url);
    }

    /** A file to send as it is read (a picked document's stream). */
    public interface Source {
        InputStream open() throws IOException;
        default void finished() {}

        long length();
    }

    private final Platform platform;
    private final CookieJar jar = new CookieJar();
    private final KozoClient client;
    private final Events events;
    private final ExecutorService pool = Executors.newFixedThreadPool(4, r -> {
        Thread t = new Thread(r, "kozo-net");
        t.setDaemon(true);
        return t;
    });
    private final Object lock = new Object();
    private final Object cookiePersistLock = new Object();
    private final Object flushLock = new Object();
    private long flushSeq, flushDrainedSeq;
    private final List<String> answers = new ArrayList<>();
    private volatile String token = "";
    /** The token the last {@code auth.me} took: kept from then on. */
    private volatile String keptToken = "";
    private volatile String invite = "";
    private volatile String mediaRoot = "";
    private volatile String fontsDir = "";
    /** The device's store (null: none, everything is answered as not kept), and its one thread: in order. */
    private volatile LocalStore store;
    private volatile ReplicaFiles files;
    private volatile Object subscription;
    private final ReplicaAccess access;
    private final ExecutorService storing = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "kozo-store");
        t.setDaemon(true);
        return t;
    });

    public KozoCore(Platform platform, String origin, String token, String cookies) {
        this.platform = platform;
        access = new ReplicaAccess(platform::clearClipboardImages);
        jar.load(cookies, System.currentTimeMillis());
        jar.onChange(() -> {
            synchronized (cookiePersistLock) {
                platform.keepCookies(jar.save());
            }
        });
        this.token = token == null ? "" : token;
        this.keptToken = this.token;
        client = new KozoClient(jar, new KozoClient.Credentials() {
            @Override public String token() {
                return KozoCore.this.token;
            }

            @Override public void tokenRefused() {
                platform.clearClipboardImages();
                keepTokenValue("");
            }

            @Override public void sessionEnded() {
                platform.clearClipboardImages();
                answer(Json.object("unauthenticated", true));
            }
        });
        client.setOrigin(origin);
        events = new Events(client);
    }

    public KozoClient client() {
        return client;
    }

    public void setMediaRoot(String root) {
        mediaRoot = root;
        ReplicaFiles f = files;
        if (f != null) f.setMediaRoot(root);
    }

    public void setFontsDir(String dir) {
        fontsDir = dir;
    }

    public void setStore(LocalStore s) {
        store = s;
    }

    ReplicaFiles replicaFiles() {
        return files;
    }

    public void setReplicaRoot(java.io.File directory) {
        files = new ReplicaFiles(directory, client, access);
    }

    /** Something of the host's the program should know: the network is there ({@code online}) or gone. */
    public void host(String what) {
        answer(Json.object("host", what, "value", ""));
    }

    /** Waits (bounded) for already-queued serial store operations to finish on disk. */
    public void drainStore() {
        try {
            storing.submit(() -> {}).get(2, java.util.concurrent.TimeUnit.SECONDS);
        } catch (Exception ignored) {
            // Bounded wait so background lifecycle never hangs.
        }
    }

    /** Posts flush, waits up to {@code timeoutMs} for the program thread to drain answers, then drains the store worker. */
    public void flushAndDrain(long timeoutMs) {
        long target;
        synchronized (lock) {
            answers.add(Json.object("host", "flush", "value", ""));
            target = ++flushSeq;
        }
        platform.wake();
        long deadline = System.nanoTime() + Math.max(1L, timeoutMs) * 1_000_000L;
        boolean drained;
        synchronized (flushLock) {
            while (flushDrainedSeq < target) {
                long leftMs = (deadline - System.nanoTime()) / 1_000_000L;
                if (leftMs <= 0) break;
                try {
                    flushLock.wait(leftMs);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
            drained = flushDrainedSeq >= target;
        }
        if (drained) {
            try { Thread.sleep(50); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
        }
        drainStore();
    }

    /** The program asks for something it reads (on its own thread: answered from memory, at once). */
    public String said(String name) {
        switch (name) {
            case "kozo.answers": {
                String out;
                long seq;
                synchronized (lock) {
                    if (answers.isEmpty()) return "";
                    out = "[" + String.join(",", answers) + "]";
                    answers.clear();
                    seq = flushSeq;
                }
                synchronized (flushLock) {
                    if (flushDrainedSeq < seq) {
                        flushDrainedSeq = seq;
                        flushLock.notifyAll();
                    }
                }
                return out;
            }
            case "kozo.origin": return client.origin();
            case "kozo.invite": return invite;
            case "kozo.media_root": return mediaRoot;
            case "kozo.fonts": return fontsDir;
            default: return "";
        }
    }

    private void workspaceEvent(String remote, String event, String data, Object scope) {
        if (scope != subscription || !remote.equals(Json.str(scope, "server_ws"))) return;
        String owner = Json.str(scope, "owner"), local = Json.str(scope, "ws"), generation = Json.str(scope, "generation");
        if (!access.allows(owner, local, generation)) return;
        if (event.isEmpty()) {
            answer(Json.object("host", "resumed", "value", "", "owner", owner, "ws", local, "generation", generation, "server_ws", remote));
        } else {
            answer(Json.object("sse", data, "event", event, "owner", owner, "ws", local, "generation", generation, "server_ws", remote));
        }
    }

    /** The program asks for something done (on its own thread: handed to the bridge's, at once). */
    public void tell(String name, String arg) {
        switch (name) {
            case "kozo.request": request(arg); break;
            case "kozo.store": keep(arg); break;
            case "kozo.subscribe":
                if (arg.startsWith("{")) {
                    Object scope = Json.parse(arg);
                    if (!access.allows(Json.str(scope, "owner"), Json.str(scope, "ws"), Json.str(scope, "generation"))) break;
                    String remote = Json.str(scope, "server_ws");
                    String owner = Json.str(scope, "owner");
                    if (owner.endsWith("/local") || !remote.matches("[A-Za-z0-9_-]+")) break;
                    Object binding = scope.equals(subscription) ? subscription : scope;
                    subscription = binding;
                    events.follow(remote, binding, ReplicaAccess.expectedUser(owner),
                            (ws, event, data) -> workspaceEvent(ws, event, data, binding),
                            () -> workspaceEvent(remote, "", "", binding));
                } else {
                    subscription = null;
                    events.stop();
                }
                break;
            case "kozo.pick":
                if (arg.startsWith("{")) platform.pick(arg);
                break;
            case "kozo.pick_import":
                if (arg.startsWith("{")) platform.pickImport(arg);
                break;
            case "kozo.sign_in": signIn(arg); break;
            case "kozo.server": useServer(arg); break;
            case "kozo.token": useToken(arg); break;
            case "kozo.invite_taken":
                synchronized (lock) {
                    if (arg == null || arg.isEmpty() || arg.equals(invite)) invite = "";
                }
                break;
            default: break;
        }
    }

    /** An answer for the program, and a frame to take it in. */
    void answer(String json) {
        synchronized (lock) {
            answers.add(json);
        }
        platform.wake();
    }

    private void keep(String arg) {
        LocalStore s = store;
        ReplicaFiles f = files;
        long epoch = access.epoch();
        storing.execute(() -> {
            if (s == null || f == null) {
                answer(s == null ? LocalStore.unavailable(arg) : s.answer(arg));
                return;
            }
            Object question;
            try {
                question = Json.parse(arg);
            } catch (IllegalArgumentException e) {
                answer(LocalStore.unavailable(arg));
                return;
            }
            String op = Json.str(question, "op");
            long id = Json.num(question, "id", 0);
            String owner = Json.str(question, "owner");
            String ws = Json.str(question, "ws");
            String generation = Json.str(question, "generation");
            if (epoch != access.epoch()) return;
            String reply;
            try {
                switch (op) {
                    case "session":
                    case "keep_session":
                        if (!Paths.encode(client.origin()).equals(Json.str(question, "key"))) throw new IOException("locked");
                        if (op.equals("keep_session")) {
                            String value = Json.str(question, "value");
                            Object session = value.isEmpty() ? null : Json.parse(value);
                            if (session == null || Json.bool(session, "leaving") || Json.bool(session, "ended")) {
                                platform.clearClipboardImages();
                            }
                        }
                        reply = s.answer(arg);
                        if (op.equals("session")) {
                            String saved = Json.str(Json.parse(reply), "value");
                            if (!saved.isEmpty() && epoch == access.epoch()) access.restore(client.origin(), Json.parse(saved));
                        }
                        break;
                    case "unlock":
                        String next = access.unlock(client.origin(), owner, ws);
                        if (next.isEmpty()) throw new IOException("locked");
                        reply = Json.object("store", id, "ok", true, "generation", next, "owner", owner, "ws", ws);
                        break;
                    case "lock":
                        access.lock(owner, ws);
                        if (f != null) f.discardLockedPicks();
                        Object current = subscription;
                        if (current != null && owner.equals(Json.str(current, "owner")) &&
                                (ws.isEmpty() || ws.equals(Json.str(current, "ws")))) events.stop();
                        reply = Json.object("store", id, "ok", true, "owner", owner, "ws", ws, "generation", generation);
                        break;
                    case "guest_list":
                        if (!access.allows(owner, "", generation)) throw new IOException("locked");
                        reply = s.answer(arg);
                        break;
                    case "guest_claim":
                        if (!access.allows(owner, ws, generation)) throw new IOException("locked");
                        reply = f.guestClaim(s, question);
                        break;
                    case "open":
                        if (!access.allowsBook(owner, generation) ||
                                (!ws.isEmpty() && !access.allows(owner, ws, generation))) throw new IOException("locked");
                        if (question instanceof Map) {
                            @SuppressWarnings("unchecked")
                            Map<String, Object> storeQuestion = (Map<String, Object>) question;
                            storeQuestion.put("omit", new ArrayList<>(access.blockedWorkspaces()));
                            reply = s.answer(Json.encode(storeQuestion));
                        } else {
                            reply = s.answer(arg);
                        }
                        break;
                    case "get":
                        if (!access.allowsRecord(Json.str(question, "key"), owner, generation, ws)) throw new IOException("locked");
                        reply = s.answer(arg);
                        break;
                    case "commit":
                        synchronized (access) {
                            if (!access.allows(owner, ws, generation) || (((Map<?, ?>) question).containsKey("import") && ws.isEmpty())) {
                                throw new IOException("locked");
                            }
                            for (String field : new String[]{"put", "del"}) {
                                Object rows = ((Map<?, ?>) question).get(field);
                                if (!(rows instanceof List)) throw new IOException("invalid changes");
                                for (Object row : (List<?>) rows) {
                                    if (!access.allowsRecord(Json.str(row, "key"), owner, generation, ws)) throw new IOException("locked");
                                }
                            }
                        }
                        reply = s.answer(arg);
                        break;
                    case "zip_save":
                    case "text_save":
                    case "asset_save":
                        pool.execute(() -> saveReplicaFile(f, question, epoch));
                        return;
                    case "asset_copy":
                        pool.execute(() -> copyReplicaAsset(f, question, epoch));
                        return;
                    case "asset_stage":
                    case "asset_send":
                    case "body_fetch":
                        pool.execute(() -> fileAnswer(f, question, epoch));
                        return;
                    default:
                        reply = f.answer(question, s);
                        break;
                }
            } catch (IOException | RuntimeException e) {
                reply = ReplicaFiles.failure(question, e);
            }
            if (epoch == access.epoch()) {
                if (!generation.isEmpty() && (op.equals("open") || op.equals("get") || op.equals("commit")
                        || op.equals("guest_list"))) {
                    @SuppressWarnings("unchecked")
                    Map<String, Object> fields = (Map<String, Object>) Json.parse(reply);
                    fields.put("owner", owner);
                    fields.put("ws", ws);
                    fields.put("generation", generation);
                    Object changed = fields.remove("changes");
                    reply = Json.encode(fields);
                    answer(reply);
                    if (changed instanceof List) {
                        for (Object item : (List<?>) changed) {
                            if (access.allows(Json.str(item, "owner"), Json.str(item, "ws"), generation)) {
                                answer(Json.object("sync_changed", new Json.Raw(Json.encode(item))));
                            }
                        }
                    }
                } else {
                    answer(reply);
                }
            }
        });
    }

    private void saveReplicaFile(ReplicaFiles files, Object request, long epoch) {
        ReplicaFiles.Scope scope = new ReplicaFiles.Scope(request);
        try {
            ReplicaArchive.Export export = files.export(request);
            platform.saveFile(export.name(), export.mime(), new Source() {
                @Override public InputStream open() throws IOException {
                    files.require(scope);
                    return new java.io.FilterInputStream(new java.io.FileInputStream(export.file())) {
                        @Override public int read(byte[] b, int offset, int length) throws IOException {
                            files.require(scope);
                            return super.read(b, offset, length);
                        }
                    };
                }
                @Override public long length() { return export.file().length(); }
            }, ok -> {
                export.file().delete();
                if (epoch == access.epoch() && access.allows(scope.owner, scope.ws, scope.generation)) {
                    answer(ok ? ReplicaFiles.success(request, "name", export.name())
                            : ReplicaFiles.reply(request, false, "error", "not_saved"));
                }
            });
        } catch (ReplicaArchive.Missing e) {
            if (epoch == access.epoch()) {
                answer(ReplicaFiles.reply(request, false, "error", "missing_entries", "missing", new Json.Raw(Json.encode(e.paths))));
            }
        } catch (IOException | RuntimeException e) {
            if (epoch == access.epoch()) answer(ReplicaFiles.failure(request, e));
        }
    }

    private void copyReplicaAsset(ReplicaFiles files, Object request, long epoch) {
        ReplicaFiles.Scope scope = new ReplicaFiles.Scope(request);
        try {
            ReplicaArchive.Export export = files.export(request);
            platform.copyImage(export.name(), export.mime(), new Source() {
                @Override public InputStream open() throws IOException {
                    files.require(scope);
                    return new java.io.FilterInputStream(new java.io.FileInputStream(export.file())) {
                        @Override public int read(byte[] b, int offset, int length) throws IOException {
                            files.require(scope);
                            return super.read(b, offset, length);
                        }
                    };
                }
                @Override public long length() { return export.file().length(); }
            }, ok -> {
                export.file().delete();
                if (epoch == access.epoch() && access.allows(scope.owner, scope.ws, scope.generation)) {
                    answer(ok ? ReplicaFiles.success(request)
                            : ReplicaFiles.reply(request, false, "error", "clipboard_unavailable"));
                }
            });
        } catch (IOException | RuntimeException e) {
            if (epoch == access.epoch()) answer(ReplicaFiles.failure(request, e));
        }
    }

    private void fileAnswer(ReplicaFiles f, Object q, long epoch) {
        if (epoch != access.epoch()) return;
        String reply = f.answer(q, store);
        if (epoch == access.epoch()) answer(reply);
    }

    private static boolean scopedPath(String method, String path, String local, String remote) {
        int query = path.indexOf('?');
        String route = query < 0 ? path : path.substring(0, query);
        if (!remote.isEmpty()) {
            if (local.isEmpty() || !remote.matches("[A-Za-z0-9_-]+")) return false;
            String workspace = Paths.workspace(remote);
            return route.equals(workspace) || route.startsWith(workspace + "/");
        }
        if (!local.isEmpty()) return method.equals("POST") && route.equals("/api/v1/sync/workspaces");
        switch (method) {
            case "GET":
                return route.equals("/api/v1/auth/me") || route.equals("/api/v1/auth/providers") ||
                        route.equals("/api/v1/workspaces") || route.equals("/api/v1/system/health") ||
                        route.equals("/api/v1/tokens") || route.equals("/api/v1/tokens/status");
            case "POST":
                return route.equals("/api/v1/sync/tokens") || route.equals("/api/v1/invites/accept");
            case "DELETE":
                return route.matches("/api/v1/tokens/tok_[0-9a-f]{16}");
            default:
                return false;
        }
    }

    private void request(String arg) {
        Object r;
        try {
            r = Json.parse(arg);
        } catch (IllegalArgumentException e) {
            return;
        }
        long id = Json.num(r, "id", -1);
        String method = Json.str(r, "method");
        String path = Json.str(r, "path");
        String body = Json.str(r, "body");
        boolean save = Json.bool(r, "save");
        String scopedOwner = Json.str(r, "owner");
        String scopedWorkspace = Json.str(r, "ws");
        String generation = Json.str(r, "generation");
        String scopeServer = Json.str(r, "server_ws");
        boolean scoped = !scopedOwner.isEmpty() || path.startsWith("/api/v1/sync/") ||
                path.matches("/api/v1/workspaces/[^/]+/(sync/.*|stages(?:/.*)?)");
        boolean correctPath = !scopedOwner.endsWith("/local") && scopedPath(method, path, scopedWorkspace, scopeServer);
        if (scoped && (!correctPath || !access.allows(scopedOwner, scopedWorkspace, generation))) {
            answer(Json.object("id", id, "status", 409, "body", Json.object("code", "account_changed"),
                    "owner", scopedOwner, "ws", scopedWorkspace, "generation", generation, "server_ws", Json.str(r, "server_ws")));
            return;
        }
        boolean logout = path.equals("/auth/logout");
        Map<String, String> logoutHeaders = null;
        if (logout) {
            events.stop();
            String cookie = jar.header(path, System.currentTimeMillis());
            String tok = token;
            logoutHeaders = new java.util.HashMap<>();
            if (!tok.isEmpty()) logoutHeaders.put("Authorization", "Bearer " + tok);
            else if (!cookie.isEmpty()) logoutHeaders.put("Cookie", cookie);
            jar.clear();
            useToken("");
            access.changed();
        }
        long epoch = access.epoch();
        Map<String, String> extraHeaders = logout ? logoutHeaders : (scoped ? ReplicaAccess.expectedUser(scopedOwner) : null);
        pool.execute(() -> {
            if (epoch != access.epoch()) return;
            if (scoped && !access.allows(scopedOwner, scopedWorkspace, generation)) return;
            KozoClient.Response res = client.request(method, path, body, extraHeaders);
            if (scoped && !access.allows(scopedOwner, scopedWorkspace, generation)) return;
            if (epoch != access.epoch()) return;
            if (method.equals("GET") && path.equals("/api/v1/auth/me") && res.status == 200) {
                try {
                    Object profile = Json.parse(res.text());
                    if (profile instanceof Map) access.verified(client.origin(), Json.str(((Map<?, ?>) profile).get("user"), "id"));
                } catch (IllegalArgumentException ignored) {
                    // The app still receives the malformed response and can report it.
                }
                if (!token.isEmpty() && !token.equals(keptToken)) {
                    keptToken = token;
                    platform.keepToken(token);
                }
            }
            if (save && res.status >= 200 && res.status < 300) {
                saveExport(id, res);
                return;
            }
            answer(Json.object("id", id, "status", res.status, "body", res.text(),
                    "owner", scopedOwner, "ws", scopedWorkspace, "generation", generation, "server_ws", Json.str(r, "server_ws")));
        });
    }

    private void saveExport(long id, KozoClient.Response res) {
        Object file;
        byte[] data;
        try {
            file = Json.parse(res.text());
            data = Base64.getDecoder().decode(Json.str(file, "data_base64"));
        } catch (IllegalArgumentException e) {
            answer(Json.object("id", id, "status", 0, "body",
                    Json.object("code", "bad_export", "message", "The export could not be saved: " + e.getMessage())));
            return;
        }
        String name = Json.str(file, "name").isEmpty() ? "export" : Json.str(file, "name");
        platform.save(name, Json.str(file, "content_type"), data, ok -> answer(ok
                ? Json.object("id", id, "status", res.status, "body", Json.object("name", name))
                : Json.object("id", id, "status", 0, "body",
                        Json.object("code", "not_saved", "message", "The export was not saved."))));
    }

    private void signIn(String url) {
        String o = client.origin();
        // same-site paths only (auth.providers gives them), back to the app's own page, which the login screen ends at
        if (o.isEmpty() || !url.startsWith("/") || url.startsWith("//")) return;
        String back = "/?kozo_app=signed_in";
        platform.openLogin(o + url + (url.contains("?") ? "&" : "?") + "return_to=" + Paths.encode(back));
    }

    /** The login screen came back from the server's sign-in with its cookies ({@code name=value} pairs, by path). */
    public void signedIn(List<String[]> cookies) {
        events.stop();
        access.changed();
        jar.replaceAll(cookies);
        useToken("");
        answer(Json.object("host", "signed_in", "value", ""));
    }

    /** An invite link the app was opened with ({@link ServerUrl#invite}). */
    public void invited(String server, String secret) {
        synchronized (lock) {
            String chosen = client.origin();
            if (!server.isEmpty() && !chosen.isEmpty() && !server.equals(chosen)) {
                answers.add(Json.object("host", "invite_elsewhere", "value", server));
            } else {
                if (!server.isEmpty() && chosen.isEmpty()) useServer(server);
                invite = secret;
                answers.add(Json.object("host", "invite", "value", secret));
            }
        }
        platform.wake();
    }

    /** The server chosen: everything of the one before (its cookies, a token) let go of. */
    public void useServer(String origin) {
        String o = origin.isEmpty() ? "" : ServerUrl.origin(origin);
        if (o == null) return;
        synchronized (lock) {
            if (!o.equals(client.origin())) {
                invite = "";
                answers.removeIf(answer -> answer.startsWith("{\"host\":\"invite\",") ||
                        answer.startsWith("{\"host\":\"invite_elsewhere\","));
                access.changed();
                events.stop();
                jar.clear();
                useToken("");
            }
            client.setOrigin(o);
            platform.keepOrigin(o);
        }
    }

    void useToken(String t) {
        String next = t == null ? "" : t.trim();
        if (!next.equals(token)) {
            events.stop();
            access.changed();
        }
        keepTokenValue(next);
    }

    private void keepTokenValue(String next) {
        token = next;
        if (next.isEmpty() && !keptToken.isEmpty()) {
            keptToken = "";
            platform.keepToken("");
        }
    }

    public void pickerUnreadable(String target, String name) {
        ReplicaFiles f = files;
        if (f == null || target == null || !target.startsWith("{")) return;
        String reply = f.pickerFailure(target, name);
        if (!reply.isEmpty()) answer(reply);
    }

    /** Routes a picked file into {@code targetWs}: when {@code importOnly} is true, only Markdown/ZIP imports are accepted. */
    public boolean handlePicked(String targetWs, String name, String type, Source src, boolean importOnly) {
        ReplicaFiles f = files;
        if (f == null || targetWs == null || !targetWs.startsWith("{")) return false;
        String kind = kindOf(name, type, importOnly);
        if (kind.isEmpty()) return false;
        String picked = f.picked(targetWs, kind, name, type == null ? "" : type, src);
        if (!picked.isEmpty()) answer(picked);
        return !picked.isEmpty();
    }

    /** What a picked file is, optionally restricted to Markdown/ZIP imports only (rejecting images and videos). */
    public static String kindOf(String name, String type, boolean importOnly) {
        String n = name.toLowerCase(Locale.ROOT);
        String t = type == null ? "" : type.toLowerCase(Locale.ROOT);
        if (n.endsWith(".zip")) return "zip";
        if (n.endsWith(".md") || n.endsWith(".markdown")) return "markdown";
        if (importOnly) return "";
        if (t.startsWith("image/") || t.startsWith("video/")
                || n.matches(".*\\.(png|jpe?g|gif|webp|avif|svg|mp4|m4v|mov|webm|mp3|m4a)$")) return "asset";
        return "";
    }

    /** Lets go of the event stream and the threads (the app is gone). */
    public void close() {
        events.stop();
        pool.shutdownNow();
        storing.shutdown();
    }
}
