package surf.afk.kozo.net;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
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

        /** The server's sign-in page at {@code url} in a login screen, back with its cookies ({@link #signedIn}). */
        void openLogin(String url);
    }

    /** A file to send as it is read (a picked document's stream). */
    public interface Source {
        InputStream open() throws IOException;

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
                useToken("");
            }

            @Override public void sessionEnded() {
                answer(Json.object("unauthenticated", true));
            }
        });
        client.setOrigin(origin);
        events = new Events(client, (ws, name, data) -> answer(Json.object("sse", data, "event", name, "ws", ws)),
                () -> host("resumed"));
    }

    public KozoClient client() {
        return client;
    }

    public String workspace() {
        return workspace;
    }

    public void setMediaRoot(String root) {
        mediaRoot = root;
    }

    public void setFontsDir(String dir) {
        fontsDir = dir;
    }

    public void setStore(LocalStore s) {
        store = s;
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

    /** The program asks for something done (on its own thread: handed to the bridge's, at once). */
    public void tell(String name, String arg) {
        switch (name) {
            case "kozo.request": request(arg); break;
            case "kozo.store": keep(arg); break;
            case "kozo.subscribe":
                workspace = arg;
                events.follow(arg);
                break;
            case "kozo.pick": {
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
            case "kozo.invite_taken": invite = ""; break;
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
        storing.execute(() -> {
            answer((s == null ? new LocalStore(null) : s).answer(arg));
        });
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
        pool.execute(() -> {
            KozoClient.Response res = client.request(method, path, body);
            if (method.equals("GET") && path.equals("/api/v1/auth/me") && res.status == 200 && !token.isEmpty()
                    && !token.equals(keptToken)) {
                // the token just typed is someone's: kept from now on
                keptToken = token;
                platform.keepToken(token);
            }
            if (path.equals("/auth/logout")) {
                // signed out here whatever the server said, or did not: nothing of the session stays on the device
                jar.clear();
                useToken("");
            }
            if (save && res.status >= 200 && res.status < 300) {
                saveExport(id, res);
                return;
            }
            answer(Json.object("id", id, "status", res.status, "body", res.text()));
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
        for (String[] c : cookies) jar.put(c[0], c[1], c[2]);
        useToken("");
        answer(Json.object("host", "signed_in", "value", ""));
    }

    /** An invite link the app was opened with ({@link ServerUrl#invite}). */
    public void invited(String secret) {
        invite = secret;
        answer(Json.object("host", "invite", "value", secret));
    }

    /** The server chosen: everything of the one before (its cookies, a token) let go of. */
    public void useServer(String origin) {
        String o = origin.isEmpty() ? "" : ServerUrl.origin(origin);
        if (o == null) return;
        if (!o.equals(client.origin())) {
            events.stop();
            jar.clear();
            useToken("");
        }
        client.setOrigin(o);
        platform.keepOrigin(o);
    }

    void useToken(String t) {
        String next = t == null ? "" : t.trim();
        token = next;
        if (next.isEmpty() && !keptToken.isEmpty()) {
            keptToken = "";
            platform.keepToken("");
        }
    }

    /** Uploads a picked image or video, streamed from the system's document as it is read ({@code PUT …/assets}). */
    public void upload(String name, String type, Source src) {
        upload(pickWorkspace.isEmpty() ? workspace : pickWorkspace, name, type, src);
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

    /** Imports a picked Markdown file ({@code import.markdown}) or ZIP ({@code import.zip}), as ops.gleam declares. */
    public void importFile(String name, Source src) {
        importFile(workspace, name, src);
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

    /** Routes a picked file into {@code targetWs}: when {@code importOnly} is true, only Markdown/ZIP imports are accepted. */
    public boolean handlePicked(String targetWs, String name, String type, Source src, boolean importOnly) {
        switch (kindOf(name, type, importOnly)) {
            case "upload": upload(targetWs, name, type, src); return true;
            case "import": importFile(targetWs, name, src); return true;
            default: return false;
        }
    }

    /** Routes a picked file using the current workspace. */
    public boolean handlePicked(String name, String type, Source src, boolean importOnly) {
        return handlePicked("", name, type, src, importOnly);
    }

    /** What a picked file is: an upload (images, videos), an import (Markdown, ZIP), or nothing of Kozo's (""). */
    public static String kindOf(String name, String type) {
        return kindOf(name, type, false);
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
