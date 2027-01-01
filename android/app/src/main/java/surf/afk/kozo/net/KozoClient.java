package surf.afk.kozo.net;

import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;

/**
 * HTTP to the one Kozo server the app is set to, as the web page's kozo.js does it from a browser: the session's
 * cookies ({@link CookieJar}) or an API token ({@code Authorization: Bearer}), and a request answered 401 sent once
 * more after one {@code POST /auth/refresh} that every request failing together shares (a second rotation of the same
 * refresh token would be its reuse, which ends the session). 409 from the refresh means it was rotated a moment ago:
 * the cookies are new already. With a token there is nothing to renew: its 401 is the token refused. Blocking: called
 * on the bridge's own threads, never the app's.
 */
public final class KozoClient {
    /** The credential in use beside the cookies, and what to say when one ends. */
    public interface Credentials {
        /** The API token to send ("" none: the session's cookies). */
        String token();

        /** The token was refused (401): it is forgotten. */
        void tokenRefused();

        /** The session could not be renewed: the program shows the sign-in page. */
        void sessionEnded();
    }

    /** A request's body, opened again when it is sent again (after a refresh): a file is read anew, not kept. */
    public interface Body {
        InputStream open() throws IOException;

        /** Its length in bytes, -1 not known (sent chunked). */
        long length();
    }

    public static Body bytes(byte[] b) {
        return new Body() {
            @Override public InputStream open() {
                return new java.io.ByteArrayInputStream(b);
            }

            @Override public long length() {
                return b.length;
            }
        };
    }

    /** A whole answer. Status 0: the server could not be reached ({@code body} says why, as kozo.js's offline). */
    public static final class Response {
        public final int status;
        public final byte[] body;

        Response(int status, byte[] body) {
            this.status = status;
            this.body = body;
        }

        public String text() {
            return new String(body, StandardCharsets.UTF_8);
        }
    }

    /** An answer read as it comes (SSE, media): closed by its reader. */
    public static final class Stream implements Closeable {
        private static final int MAX_RESPONSE_BYTES = 64 * 1024 * 1024;
        public final int status;
        public final HttpURLConnection conn;
        public final InputStream in;

        Stream(int status, HttpURLConnection conn, InputStream in) {
            this.status = status;
            this.conn = conn;
            this.in = in;
        }

        public String header(String name) {
            return conn == null ? null : conn.getHeaderField(name);
        }

        public byte[] readAll() throws IOException {
            return readAll(MAX_RESPONSE_BYTES);
        }

        byte[] readAll(int maxBytes) throws IOException {
            if (in == null) return new byte[0];
            if (conn != null && conn.getContentLengthLong() > maxBytes) throw new IOException("response too large");
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[16 * 1024];
            for (int n; (n = in.read(buf)) >= 0; ) {
                if (n > maxBytes - out.size()) throw new IOException("response too large");
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        }

        @Override public void close() {
            try {
                if (in != null) in.close();
            } catch (IOException ignored) {
                // closing what is gone
            }
            if (conn != null) conn.disconnect();
        }
    }

    public static final int CONNECT_TIMEOUT_MS = 15_000;
    public static final int READ_TIMEOUT_MS = 60_000;
    public static final int ME_TIMEOUT_MS = 8_000;

    private final CookieJar jar;
    private final Credentials creds;
    private volatile String origin = "";
    private final Object refreshing = new Object();
    /** Moves on with every refresh: a request that began before one shares its outcome instead of refreshing again. */
    private volatile long refreshes;
    private Renewal lastRefresh = Renewal.OFFLINE;

    /** What became of a renewal. Not answered (no network, a server in trouble) it says nothing of the session. */
    enum Renewal { RENEWED, ENDED, OFFLINE }

    public KozoClient(CookieJar jar, Credentials creds) {
        this.jar = jar;
        this.creds = creds;
    }

    /** The server's origin (checked: {@link ServerUrl#origin}); "" none. */
    public void setOrigin(String o) {
        String checked = o == null || o.isEmpty() ? "" : ServerUrl.origin(o);
        origin = checked == null ? "" : checked;
    }

    public String origin() {
        return origin;
    }

    /** {@code method path} with a JSON (or no) body, read whole. */
    public Response request(String method, String path, String jsonBody) {
        return request(method, path, jsonBody, null);
    }

    Response request(String method, String path, String jsonBody, Map<String, String> headers) {
        byte[] b = jsonBody == null || jsonBody.isEmpty() ? null : jsonBody.getBytes(StandardCharsets.UTF_8);
        return send(method, path, b == null ? null : bytes(b), b == null ? null : "application/json", headers);
    }

    /** {@code method path} with a body read as it is sent (an upload: never held whole), its answer read whole. */
    public Response send(String method, String path, Body body, String contentType) {
        return send(method, path, body, contentType, null);
    }

    private Response send(String method, String path, Body body, String contentType, Map<String, String> headers) {
        try (Stream s = exchange(method, path, body, contentType, headers, READ_TIMEOUT_MS)) {
            if (s.status == 0) return new Response(0, offline(s.conn == null ? "no server" : "unreachable"));
            return new Response(s.status, s.readAll());
        } catch (IOException e) {
            return new Response(0, offline(e.toString()));
        }
    }

    /** Sends a transfer part with automatic 401 session renewal (matching other authenticated API calls). */
    Response sendOnce(String method, String path, Body body, String contentType, Map<String, String> headers) {
        return send(method, path, body, contentType, headers);
    }

    /** A GET read as it comes ({@code readTimeoutMs} 0: no limit, as an event stream's), headers added. */
    public Stream open(String path, Map<String, String> headers, int readTimeoutMs) throws IOException {
        return exchange("GET", path, null, null, headers, readTimeoutMs);
    }

    static byte[] offline(String why) {
        return Json.object("code", "offline", "message", "Offline: " + why).getBytes(StandardCharsets.UTF_8);
    }

    private Stream exchange(String method, String path, Body body, String contentType, Map<String, String> headers,
                            int readTimeoutMs) throws IOException {
        String o = origin;
        long generation = jar.generation();
        if (o.isEmpty()) throw new IOException("no server is chosen");
        if (!path.startsWith("/")) throw new IOException("not a path of the server: " + path);
        for (int attempt = 0; ; attempt++) {
            long seen = refreshes;
            String token = creds.token();
            Stream s = once(o, method, path, body, contentType, headers, readTimeoutMs, token);
            if (s.status != 401) return s;
            if (!token.isEmpty()) {
                // a token is not renewed: refused (unless the program let go of it meanwhile)
                if (token.equals(creds.token())) creds.tokenRefused();
                return s;
            }
            if (attempt > 0 || path.startsWith("/auth/")) return s;
            if (generation != jar.generation() || !o.equals(origin)) return s;
            Renewal how = refresh(seen, o, generation);
            if (how == Renewal.ENDED) return s;
            s.close();
            if (how == Renewal.OFFLINE) throw new IOException("the session could not be renewed");
        }
    }

    private Stream once(String o, String method, String path, Body body, String contentType,
                        Map<String, String> headers, int readTimeoutMs, String token) throws IOException {
        long generation = jar.generation();
        if (!origin.equals(o)) throw new IOException("server changed");
        HttpURLConnection c = (HttpURLConnection) new URL(o + path).openConnection();
        c.setInstanceFollowRedirects(false);
        // (auth.me is what the app starts with: no server soon is no server)
        boolean first = path.equals("/api/v1/auth/me");
        c.setConnectTimeout(first ? ME_TIMEOUT_MS : CONNECT_TIMEOUT_MS);
        c.setReadTimeout(first ? ME_TIMEOUT_MS : readTimeoutMs);
        c.setUseCaches(false);
        c.setRequestMethod(method);
        if (!token.isEmpty()) {
            c.setRequestProperty("Authorization", "Bearer " + token);
        } else {
            String cookie = jar.header(path, System.currentTimeMillis());
            if (!cookie.isEmpty()) c.setRequestProperty("Cookie", cookie);
        }
        if (headers != null) {
            for (Map.Entry<String, String> h : headers.entrySet()) c.setRequestProperty(h.getKey(), h.getValue());
        }
        if (body != null) {
            c.setDoOutput(true);
            if (contentType != null) c.setRequestProperty("Content-Type", contentType);
            long n = body.length();
            if (n >= 0) c.setFixedLengthStreamingMode(n);
            else c.setChunkedStreamingMode(64 * 1024);
            try (InputStream in = body.open(); OutputStream out = c.getOutputStream()) {
                byte[] buf = new byte[64 * 1024];
                for (int k; (k = in.read(buf)) > 0; ) out.write(buf, 0, k);
            }
        } else if (method.equals("POST") || method.equals("PUT")) {
            c.setDoOutput(true);
            c.setFixedLengthStreamingMode(0);
            c.getOutputStream().close();
        }
        int status;
        try {
            status = c.getResponseCode();
        } catch (IOException e) {
            c.disconnect();
            throw e;
        }
        for (Map.Entry<String, List<String>> h : c.getHeaderFields().entrySet()) {
            if (h.getKey() != null && h.getKey().equalsIgnoreCase("Set-Cookie")) {
                if (origin.equals(o)) {
                    for (String v : h.getValue()) jar.take(v, path, System.currentTimeMillis(), generation);
                }
            }
        }
        InputStream in = status >= 400 ? c.getErrorStream() : c.getInputStream();
        return new Stream(status, c, in);
    }

    Renewal refresh(long seen) {
        return refresh(seen, origin, jar.generation());
    }

    /**
     * One {@code POST /auth/refresh} for every request that failed since {@code seen}: the session goes on (renewed, or
     * renewed by another a moment ago: 409), is over (refused: 401, 403), or is as it was (no answer).
     */
    Renewal refresh(long seen, String expectedOrigin, long expectedGeneration) {
        synchronized (refreshing) {
            if (!expectedOrigin.equals(origin) || expectedGeneration != jar.generation()) return Renewal.OFFLINE;
            if (refreshes != seen) return lastRefresh;
            Renewal how;
            try (Stream s = once(expectedOrigin, "POST", "/auth/refresh", null, null, null, READ_TIMEOUT_MS, "")) {
                how = (s.status >= 200 && s.status < 300) || s.status == 409 ? Renewal.RENEWED
                        : s.status == 401 || s.status == 403 ? Renewal.ENDED : Renewal.OFFLINE;
            } catch (IOException e) {
                how = Renewal.OFFLINE;
            }
            lastRefresh = how;
            refreshes = seen + 1;
            if (how == Renewal.ENDED && expectedOrigin.equals(origin) && expectedGeneration == jar.generation()) {
                creds.sessionEnded();
            }
            return how;
        }
    }
}
