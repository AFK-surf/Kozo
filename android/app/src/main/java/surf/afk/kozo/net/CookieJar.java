package surf.afk.kozo.net;

import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * The session's cookies for the one server the app talks to (host-only: a new server starts an empty jar), kept as
 * the server sets them (RFC 6265 paths and expiry): the 15-minute {@code kozo_access} (Path=/) and the 30-day
 * {@code kozo_refresh} (Path=/auth). Saved by the app in its private storage as {@link #save()} writes it.
 */
public final class CookieJar {
    /** The two Kozo session cookies visible at their server-defined paths after WebView sign-in. */
    public static List<String[]> loginCookies(String root, String auth) {
        List<String[]> cookies = new ArrayList<>(2);
        loginCookie(cookies, root, "kozo_access", "/");
        loginCookie(cookies, auth, "kozo_refresh", "/auth");
        return cookies;
    }

    private static void loginCookie(List<String[]> cookies, String header, String name, String path) {
        if (header == null) return;
        for (String pair : header.split(";")) {
            int eq = pair.indexOf('=');
            if (eq < 0 || !pair.substring(0, eq).trim().equals(name)) continue;
            String value = pair.substring(eq + 1).trim();
            if (!value.isEmpty()) cookies.add(new String[] {name, value, path});
            return;
        }
    }

    static final class Cookie {
        final String name, value, path;
        /** Unix ms; {@link Long#MAX_VALUE}: until the session ends (kept across starts, as a browser restoring tabs). */
        final long expires;

        Cookie(String name, String value, String path, long expires) {
            this.name = name;
            this.value = value;
            this.path = path;
            this.expires = expires;
        }
    }

    private final Map<String, Cookie> cookies = new LinkedHashMap<>();
    private long generation;
    private Runnable changed = () -> {};

    /** What runs (on the caller's thread) after the jar changed: the app saves it. */
    public synchronized void onChange(Runnable r) {
        changed = r != null ? r : () -> {};
    }

    /** Takes one {@code Set-Cookie} header of an answer to a request for {@code requestPath}. */
    public void take(String setCookie, String requestPath, long now) {
        take(setCookie, requestPath, now, generation());
    }

    synchronized long generation() { return generation; }

    void take(String setCookie, String requestPath, long now, long sentGeneration) {
        Runnable after;
        synchronized (this) {
            if (sentGeneration != generation || !takeLocked(setCookie, requestPath, now)) return;
            after = changed;
        }
        after.run();
    }

    private boolean takeLocked(String setCookie, String requestPath, long now) {
        if (setCookie == null) return false;
        String[] parts = setCookie.split(";");
        int eq = parts[0].indexOf('=');
        if (eq <= 0) return false;
        String name = parts[0].substring(0, eq).trim();
        String value = parts[0].substring(eq + 1).trim();
        if (value.length() >= 2 && value.startsWith("\"") && value.endsWith("\"")) value = value.substring(1, value.length() - 1);
        String path = null;
        long expires = Long.MAX_VALUE;
        boolean maxAgeSeen = false;
        for (int i = 1; i < parts.length; i++) {
            String a = parts[i].trim();
            int e = a.indexOf('=');
            String k = (e < 0 ? a : a.substring(0, e)).trim().toLowerCase(Locale.ROOT);
            String v = e < 0 ? "" : a.substring(e + 1).trim();
            if (k.equals("path") && v.startsWith("/")) {
                path = v;
            } else if (k.equals("max-age")) {
                try {
                    long s = Long.parseLong(v);
                    long maxSec = (Long.MAX_VALUE - now) / 1000L;
                    expires = s <= 0 ? 0 : (s >= maxSec ? Long.MAX_VALUE : now + s * 1000L);
                    maxAgeSeen = true;
                } catch (NumberFormatException ignored) {
                    // an attribute that is not a number is ignored (RFC 6265 5.2.2)
                }
            } else if (k.equals("expires") && !maxAgeSeen) {
                try {
                    expires = ZonedDateTime.parse(v, DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli();
                } catch (RuntimeException ignored) {
                    // a date that cannot be read is ignored
                }
            }
        }
        if (path == null) path = defaultPath(requestPath);
        String key = name + "\u0000" + path;
        if (expires <= now) return cookies.remove(key) != null;
        cookies.put(key, new Cookie(name, value, path, expires));
        return true;
    }

    /** A cookie the app was handed another way (the login screen's), at a path, until the session ends. */
    public void put(String name, String value, String path) {
        Runnable after;
        synchronized (this) {
            cookies.put(name + "\u0000" + path, new Cookie(name, value, path, Long.MAX_VALUE));
            after = changed;
        }
        after.run();
    }

    /** Atomically replaces all cookies (e.g. after OAuth login), advancing generation and persisting once. */
    public void replaceAll(List<String[]> list) {
        Runnable after;
        synchronized (this) {
            generation++;
            cookies.clear();
            if (list != null) {
                for (String[] c : list) {
                    if (c != null && c.length >= 3) {
                        cookies.put(c[0] + "\u0000" + c[2], new Cookie(c[0], c[1], c[2], Long.MAX_VALUE));
                    }
                }
            }
            after = changed;
        }
        after.run();
    }

    /** The {@code Cookie} header for a request to {@code path} ("" none): longer paths first, as RFC 6265 5.4. */
    public synchronized String header(String path, long now) {
        List<Cookie> out = new ArrayList<>();
        for (Cookie c : cookies.values()) {
            if (c.expires > now && pathMatches(path, c.path)) out.add(c);
        }
        out.sort((a, b) -> b.path.length() - a.path.length());
        StringBuilder b = new StringBuilder();
        for (Cookie c : out) {
            if (b.length() > 0) b.append("; ");
            b.append(c.name).append('=').append(c.value);
        }
        return b.toString();
    }

    public void clear() {
        Runnable after;
        synchronized (this) {
            generation++;
            if (cookies.isEmpty()) return;
            cookies.clear();
            after = changed;
        }
        after.run();
    }

    /** One line a cookie: name, path, expiry and value, tab-separated (a value has no tab or newline). */
    public synchronized String save() {
        StringBuilder b = new StringBuilder();
        for (Cookie c : cookies.values()) {
            b.append(c.name).append('\t').append(c.path).append('\t').append(c.expires).append('\t').append(c.value).append('\n');
        }
        return b.toString();
    }

    /** Puts back what {@link #save()} wrote, dropping what has expired since. */
    public synchronized void load(String saved, long now) {
        generation++;
        cookies.clear();
        if (saved == null) return;
        for (String line : saved.split("\n")) {
            String[] f = line.split("\t", 4);
            if (f.length != 4) continue;
            try {
                long expires = Long.parseLong(f[2]);
                if (expires > now) cookies.put(f[0] + "\u0000" + f[1], new Cookie(f[0], f[3], f[1], expires));
            } catch (NumberFormatException ignored) {
                // a line not of ours
            }
        }
    }

    /** RFC 6265 5.1.4: the request path is the cookie's, or under it. */
    static boolean pathMatches(String requestPath, String cookiePath) {
        int q = requestPath.indexOf('?');
        String p = q >= 0 ? requestPath.substring(0, q) : requestPath;
        if (p.isEmpty()) p = "/";
        if (p.equals(cookiePath)) return true;
        if (!p.startsWith(cookiePath)) return false;
        return cookiePath.endsWith("/") || p.charAt(cookiePath.length()) == '/';
    }

    /** RFC 6265 5.1.4: the directory of the request's path. */
    static String defaultPath(String requestPath) {
        int q = requestPath.indexOf('?');
        String p = q >= 0 ? requestPath.substring(0, q) : requestPath;
        if (!p.startsWith("/")) return "/";
        int last = p.lastIndexOf('/');
        return last <= 0 ? "/" : p.substring(0, last);
    }
}
