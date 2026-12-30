package surf.afk.kozo.net;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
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

        /** The system's document picker for media, Markdown and ZIP files ({@link #upload} / {@link #importFile}). */
        void pick(String workspace);

        /** The system's document picker restricted to Markdown and ZIP imports only ({@link #importFile}). */
        void pickImport(String workspace);

        /** Saves an export where the person says ({@code done(true)} once written, false where they declined). */
        void save(String name, String type, byte[] data, Consumer<Boolean> done);

        default void saveFile(String name, String type, Source source, Consumer<Boolean> done) {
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

    /** The most of a Markdown or ZIP file imported (it travels as JSON, as the web's import does). */
    public static final long IMPORT_MAX = 64L << 20;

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
    private final List<String> answers = new ArrayList<>();
    private volatile String token = "";
    /** The token the last {@code auth.me} took: kept from then on. */
    private volatile String keptToken = "";
    private volatile String workspace = "";
    private volatile String pickWorkspace = "";
    private volatile long pickUid = 0;
    private volatile String invite = "";
    private volatile String mediaRoot = "";
    private volatile String fontsDir = "";
    /** The device's store (null: none, everything is answered as not kept), and its one thread: in order. */
    private volatile LocalStore store;
    private volatile ReplicaFiles files;
    private volatile Object subscription;
    private final ReplicaAccess access = new ReplicaAccess();
    private final ExecutorService storing = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "kozo-store");
        t.setDaemon(true);
        return t;
    });

    public KozoCore(Platform platform, String origin, String token, String cookies) {
        this.platform = platform;
        jar.load(cookies, System.currentTimeMillis());
        jar.onChange(() -> platform.keepCookies(jar.save()));
        this.token = token == null ? "" : token;
        this.keptToken = this.token;
        client = new KozoClient(jar, new KozoClient.Credentials() {
            @Override public String token() {
                return KozoCore.this.token;
            }

            @Override public void tokenRefused() {
                keepTokenValue("");
            }

            @Override public void sessionEnded() {
                answer(Json.object("unauthenticated", true));
            }
        });
        client.setOrigin(origin);
        events = new Events(client, this::workspaceEvent, () -> host("resumed"));
    }

    public KozoClient client() {
        return client;
    }

    public String workspace() {
        return workspace;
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

    /** The program asks for something it reads (on its own thread: answered from memory, at once). */
    public String said(String name) {
        switch (name) {
            case "kozo.answers": {
                synchronized (lock) {
                    if (answers.isEmpty()) return "";
                    String out = "[" + String.join(",", answers) + "]";
                    answers.clear();
                    return out;
                }
            }
            case "kozo.origin": return client.origin();
            case "kozo.invite": return invite;
            case "kozo.media_root": return mediaRoot;
            case "kozo.fonts": return fontsDir;
            default: return "";
        }
    }

    private void workspaceEvent(String ws, String event, String data) {
        workspaceEvent(ws, event, data, null);
    }

    private void workspaceEvent(String ws, String event, String data, Object scope) {
        if (scope != subscription || !workspace.equals(ws)) return;
        if (scope == null) {
            answer(Json.object("sse", data, "event", event, "ws", ws));
            return;
        }
        String owner = Json.str(scope, "owner"), local = Json.str(scope, "ws"), generation = Json.str(scope, "generation");
        if (!ws.equals(Json.str(scope, "server_ws")) || !access.allows(owner, local, generation)) return;
        answer(Json.object("sse", data, "event", event, "owner", owner, "ws", local, "generation", generation, "server_ws", ws));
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
                    workspace = remote;
                    events.follow(remote, binding, ReplicaAccess.expectedUser(owner), (ws, event, data) -> workspaceEvent(ws, event, data, binding));
                } else {
                    subscription = null;
                    workspace = arg;
                    events.follow(workspace);
                }
                break;
            case "kozo.pick": {
                if (arg.startsWith("{")) {
                    platform.pick(arg);
                    break;
                }
                int nl = arg.indexOf('\n');
                String pickWs = nl >= 0 ? arg.substring(0, nl) : arg;
                long uid = 0;
                if (nl >= 0) {
                    try {
                        uid = Long.parseLong(arg.substring(nl + 1).trim());
                    } catch (NumberFormatException ignored) {
                        uid = 0;
                    }
                }
                if (!pickWs.isEmpty()) {
                    workspace = pickWs;
                    pickWorkspace = pickWs;
                } else {
                    pickWorkspace = workspace;
                }
                pickUid = uid;
                platform.pick(pickWorkspace);
                break;
            }
            case "kozo.pick_import": {
                if (arg.startsWith("{")) {
                    platform.pickImport(arg);
                    break;
                }
                String importWs = arg.trim();
                String targetWs = !importWs.isEmpty() ? importWs : workspace;
                if (!importWs.isEmpty()) {
                    workspace = importWs;
                }
                platform.pickImport(targetWs);
                break;
            }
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
                    case "forget":
                        if (!access.allowsBook(owner, generation) ||
                                (!ws.isEmpty() && !access.allows(owner, ws, generation))) throw new IOException("locked");
                        if (op.equals("open") && question instanceof Map) {
                            @SuppressWarnings("unchecked")
                            Map<String, Object> storeQuestion = (Map<String, Object>) question;
                            storeQuestion.put("omit", new ArrayList<>(access.blockedWorkspaces()));
                            reply = s.answer(Json.encode(storeQuestion));
                        } else {
                            reply = s.answer(arg);
                        }
                        break;
                    case "get":
                    case "keep_folder":
                        if (!access.allowsRecord(Json.str(question, "key"), owner, generation, ws)) throw new IOException("locked");
                        reply = s.answer(arg);
                        break;
                    case "commit":
                        synchronized (access) {
                            if (((Map<?, ?>) question).containsKey("import") &&
                                    (ws.isEmpty() || !access.allows(owner, ws, generation))) throw new IOException("locked");
                            for (String field : new String[]{"put", "del"}) {
                                Object rows = ((Map<?, ?>) question).get(field);
                                if (!(rows instanceof List)) throw new IOException("invalid changes");
                                for (Object row : (List<?>) rows) {
                                    if (!access.allowsRecord(Json.str(row, "key"), owner, generation, ws)) throw new IOException("locked");
                                }
                            }
                            reply = s.answer(arg);
                        }
                        break;
                    case "zip_save":
                    case "text_save":
                        pool.execute(() -> saveReplicaFile(f, question, epoch));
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
                        || op.equals("forget") || op.equals("keep_folder") || op.equals("guest_list"))) {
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
                    answer(ok ? ReplicaFiles.success(request) : ReplicaFiles.reply(request, false, "error", "not_saved"));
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
        if (logout) access.changed();
        long epoch = access.epoch();
        pool.execute(() -> {
            if (epoch != access.epoch()) return;
            if (scoped && !access.allows(scopedOwner, scopedWorkspace, generation)) return;
            KozoClient.Response res = client.request(method, path, body, scoped ? ReplicaAccess.expectedUser(scopedOwner) : null);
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
            if (logout) {
                jar.clear();
                useToken("");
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
        access.changed();
        jar.clear();
        for (String[] c : cookies) jar.put(c[0], c[1], c[2]);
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
        if (!next.equals(token)) access.changed();
        keepTokenValue(next);
    }

    private void keepTokenValue(String next) {
        token = next;
        if (next.isEmpty() && !keptToken.isEmpty()) {
            keptToken = "";
            platform.keepToken("");
        }
    }

    /** Uploads a picked image or video into an explicit {@code targetWs}. */
    public void upload(String targetWs, String name, String type, Source src) {
        String ws = (targetWs == null || targetWs.isEmpty()) ? (pickWorkspace.isEmpty() ? workspace : pickWorkspace) : targetWs;
        long uid = pickUid;
        pool.execute(() -> {
            KozoClient.Response r = ws.isEmpty()
                    ? new KozoClient.Response(0, KozoClient.offline("no workspace is open"))
                    : client.send("PUT", Paths.workspace(ws) + "/assets?name=" + Paths.encode(name), new KozoClient.Body() {
                        @Override public InputStream open() throws IOException {
                            return src.open();
                        }

                        @Override public long length() {
                            return src.length();
                        }
                    }, type == null || type.isEmpty() ? "application/octet-stream" : type);
            answer(Json.object("upload", name, "ws", ws, "uid", uid, "status", r.status, "body", r.text()));
        });
    }

    /** Imports a picked Markdown or ZIP file into an explicit {@code targetWs}. */
    public void importFile(String targetWs, String name, Source src) {
        String ws = (targetWs == null || targetWs.isEmpty()) ? workspace : targetWs;
        pool.execute(() -> {
            KozoClient.Response r;
            try {
                byte[] data = readBounded(src, IMPORT_MAX);
                boolean zip = name.toLowerCase(Locale.ROOT).endsWith(".zip");
                String body = zip
                        ? Json.object("data_base64", Base64.getEncoder().encodeToString(data))
                        : Json.object("name", name, "content", new String(data, StandardCharsets.UTF_8));
                r = ws.isEmpty()
                        ? new KozoClient.Response(0, KozoClient.offline("no workspace is open"))
                        : client.request("POST", Paths.workspace(ws) + (zip ? "/import/zip" : "/import/markdown"), body);
            } catch (IOException e) {
                r = new KozoClient.Response(0, Json.object("code", "unreadable", "message", "The file could not be read: "
                        + e.getMessage()).getBytes(StandardCharsets.UTF_8));
            }
            answer(Json.object("import", name, "status", r.status, "body", r.text()));
        });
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
        if (f != null && targetWs != null && targetWs.startsWith("{")) {
            String typeOf = kindOf(name, type, importOnly);
            if (typeOf.isEmpty()) return false;
            String kind = typeOf.equals("upload") ? "asset" : name.toLowerCase(Locale.ROOT).endsWith(".zip") ? "zip" : "markdown";
            String picked = f.picked(targetWs, kind, name, type == null ? "" : type, src);
            if (!picked.isEmpty()) answer(picked);
            return !picked.isEmpty();
        }
        switch (kindOf(name, type, importOnly)) {
            case "upload": upload(targetWs, name, type, src); return true;
            case "import": importFile(targetWs, name, src); return true;
            default: return false;
        }
    }

    /** What a picked file is, optionally restricted to Markdown/ZIP imports only (rejecting images and videos). */
    public static String kindOf(String name, String type, boolean importOnly) {
        String n = name.toLowerCase(Locale.ROOT);
        String t = type == null ? "" : type.toLowerCase(Locale.ROOT);
        if (n.endsWith(".zip") || n.endsWith(".md") || n.endsWith(".markdown")) return "import";
        if (importOnly) return "";
        if (t.startsWith("image/") || t.startsWith("video/")
                || n.matches(".*\\.(png|jpe?g|gif|webp|avif|svg|mp4|m4v|mov|webm)$")) return "upload";
        return "";
    }

    static byte[] readBounded(Source src, long max) throws IOException {
        if (src.length() > max) throw new IOException("larger than " + (max >> 20) + " MB");
        try (InputStream in = src.open()) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[64 * 1024];
            for (int n; (n = in.read(buf)) > 0; ) {
                out.write(buf, 0, n);
                if (out.size() > max) throw new IOException("larger than " + (max >> 20) + " MB");
            }
            return out.toByteArray();
        }
    }

    /** Lets go of the event stream and the threads (the app is gone). */
    public void close() {
        events.stop();
        pool.shutdownNow();
        storing.shutdown();
    }
}
