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
import java.util.function.LongSupplier;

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
            if (in == null) return new byte[0];
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[16 * 1024];
            for (int n; (n = in.read(buf)) > 0; ) out.write(buf, 0, n);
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

    private final CookieJar jar;
    private final Credentials creds;
    private final LongSupplier clock;
    private volatile String origin = "";
    private final Object refreshing = new Object();
    /** Moves on with every refresh: a request that began before one shares its outcome instead of refreshing again. */
    private volatile long refreshes;
    private boolean lastRefreshOk;

    public KozoClient(CookieJar jar, Credentials creds, LongSupplier clock) {
        this.jar = jar;
        this.creds = creds;
        this.clock = clock;
    }

    public KozoClient(CookieJar jar, Credentials creds) {
        this(jar, creds, System::currentTimeMillis);
    }

    /** The server's origin (checked: {@link ServerUrl#origin}); "" none. */
    public void setOrigin(String o) {
        String checked = o == null || o.isEmpty() ? "" : ServerUrl.origin(o);
        origin = checked == null ? "" : checked;
    }

    public String origin() {
        return origin;
    }

    public CookieJar jar() {
        return jar;
    }

    /** {@code method path} with a JSON (or no) body, read whole. */
    public Response request(String method, String path, String jsonBody) {
        byte[] b = jsonBody == null || jsonBody.isEmpty() ? null : jsonBody.getBytes(StandardCharsets.UTF_8);
        return send(method, path, b == null ? null : bytes(b), b == null ? null : "application/json");
    }

    /** {@code method path} with a body read as it is sent (an upload: never held whole), its answer read whole. */
    public Response send(String method, String path, Body body, String contentType) {
        try (Stream s = exchange(method, path, body, contentType, null, READ_TIMEOUT_MS)) {
            if (s.status == 0) return new Response(0, offline(s.conn == null ? "no server" : "unreachable"));
            return new Response(s.status, s.readAll());
        } catch (IOException e) {
            return new Response(0, offline(e.toString()));
        }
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
            if (!refresh(seen)) return s;
            s.close();
        }
    }

    private Stream once(String o, String method, String path, Body body, String contentType,
                        Map<String, String> headers, int readTimeoutMs, String token) throws IOException {
        HttpURLConnection c = (HttpURLConnection) new URL(o + path).openConnection();
        c.setInstanceFollowRedirects(false);
        c.setConnectTimeout(CONNECT_TIMEOUT_MS);
        c.setReadTimeout(readTimeoutMs);
        c.setUseCaches(false);
        c.setRequestMethod(method);
        if (!token.isEmpty()) {
            c.setRequestProperty("Authorization", "Bearer " + token);
        } else {
            String cookie = jar.header(path, clock.getAsLong());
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
                for (String v : h.getValue()) jar.take(v, path, clock.getAsLong());
            }
        }
        InputStream in = status >= 400 ? c.getErrorStream() : c.getInputStream();
        return new Stream(status, c, in);
    }

    /**
     * One {@code POST /auth/refresh} for every request that failed since {@code seen}: true when the session goes on
     * (renewed, or renewed by another a moment ago: 409).
     */
    boolean refresh(long seen) {
        synchronized (refreshing) {
            if (refreshes != seen) return lastRefreshOk;
            boolean ok;
            try (Stream s = once(origin, "POST", "/auth/refresh", null, null, null, READ_TIMEOUT_MS, "")) {
                ok = (s.status >= 200 && s.status < 300) || s.status == 409;
            } catch (IOException e) {
                ok = false;
            }
            lastRefreshOk = ok;
            refreshes = seen + 1;
            if (!ok) creds.sessionEnded();
            return ok;
        }
    }
}
