package surf.afk.kozo.net;

import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;
import java.util.Locale;

/**
 * A server's origin as the program hands it over ({@code kozo_core::server_origin} made it from what the person
 * typed): checked again here before anything is sent there, so nothing but an {@code http(s)://host[:port]} origin is
 * ever connected to.
 */
public final class ServerUrl {
    private ServerUrl() {}

    /** {@code origin} as {@code scheme://host[:port]} in lower case, or null where it is not one. */
    public static String origin(String origin) {
        if (origin == null) return null;
        String t = origin.trim();
        String lower = t.toLowerCase(Locale.ROOT);
        String scheme;
        String rest;
        if (lower.startsWith("https://")) {
            scheme = "https";
            rest = lower.substring(8);
        } else if (lower.startsWith("http://")) {
            scheme = "http";
            rest = lower.substring(7);
        } else {
            return null;
        }
        if (rest.endsWith("/")) rest = rest.substring(0, rest.length() - 1);
        if (rest.isEmpty()) return null;
        for (int i = 0; i < rest.length(); i++) {
            char c = rest.charAt(i);
            boolean ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == ':'
                    || c == '[' || c == ']' || c == '_';
            if (!ok) return null;
        }
        int portAt;
        if (rest.charAt(0) == '[') {
            int close = rest.lastIndexOf(']');
            if (close < 2) return null;
            if (close + 1 < rest.length() && rest.charAt(close + 1) != ':') return null;
            portAt = close + 1;
        } else {
            int colon = rest.indexOf(':');
            if (colon == 0 || rest.charAt(0) == '.') return null;
            portAt = colon < 0 ? rest.length() : colon;
        }
        if (portAt < rest.length()) {
            String port = rest.substring(portAt + 1);
            if (port.isEmpty() || port.length() > 5) return null;
            for (int i = 0; i < port.length(); i++) {
                if (port.charAt(i) < '0' || port.charAt(i) > '9') return null;
            }
        }
        if (scheme.equals("http") && !localHost(rest.substring(0, portAt))) return null;
        return scheme + "://" + rest;
    }

    /** Checks the origin of a full navigation URL, including redirects and OAuth callbacks. */
    public static String navigationOrigin(String url) {
        if (url == null) return null;
        try {
            URI uri = URI.create(url);
            if (uri.getScheme() == null || uri.getRawAuthority() == null || uri.getRawUserInfo() != null) return null;
            return origin(uri.getScheme() + "://" + uri.getRawAuthority());
        } catch (IllegalArgumentException e) {
            return null;
        }
    }

    public static boolean allowsVideo(String url, String mediaRoot) {
        String target = navigationOrigin(url);
        return target != null && (target.startsWith("https://") ||
                (!mediaRoot.isEmpty() && url.startsWith(mediaRoot + "/")));
    }

    private static boolean localHost(String host) {
        String name = host.endsWith(".") ? host.substring(0, host.length() - 1) : host;
        if (name.equals("localhost") || name.matches("(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.)+local")) return true;
        if (host.startsWith("[") && host.endsWith("]")) {
            String address = host.substring(1, host.length() - 1);
            // Only numeric IPv6 literals reach getByName. Never resolve a host to decide whether HTTP is allowed.
            if (!address.contains(":") || !address.matches("[0-9a-f:]+")) return false;
            try {
                byte[] bytes = InetAddress.getByName(address).getAddress();
                return bytes.length == 16 && ((bytes[0] & 0xfe) == 0xfc ||
                        ((bytes[0] & 0xff) == 0xfe && (bytes[1] & 0xc0) == 0x80) ||
                        InetAddress.getByAddress(bytes).isLoopbackAddress());
            } catch (UnknownHostException e) {
                return false;
            }
        }
        String[] octets = host.split("\\.", -1);
        if (octets.length != 4) return false;
        int[] bytes = new int[4];
        for (int i = 0; i < bytes.length; i++) {
            if (!octets[i].matches("0|[1-9][0-9]{0,2}")) return false;
            bytes[i] = Integer.parseInt(octets[i]);
            if (bytes[i] > 255) return false;
        }
        return bytes[0] == 127 || bytes[0] == 10 ||
                (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
                (bytes[0] == 192 && bytes[1] == 168) ||
                (bytes[0] == 169 && bytes[1] == 254);
    }

    /** The server and invite secret of a link the app was opened with, or null where it is not one of Kozo's. */
    public static String[] invite(String link) {
        if (link == null) return null;
        String t = link.trim();
        String secret = query(t, "invite");
        if (secret == null || secret.isEmpty()) return null;
        String server;
        if (t.toLowerCase(Locale.ROOT).startsWith("kozo://")) {
            // kozo://invite?server=https%3A%2F%2Fkozo.example.com&invite=<secret>
            String s = query(t, "server");
            server = s == null || s.isEmpty() ? "" : origin(decode(s));
            if (server == null) return null;
        } else {
            int q = t.indexOf('?');
            int slash = t.indexOf('/', t.indexOf("://") + 3);
            int end = slash < 0 ? (q < 0 ? t.length() : q) : Math.min(slash, q < 0 ? t.length() : q);
            server = origin(t.substring(0, end));
            if (server == null) return null;
        }
        return new String[] {server, decode(secret)};
    }

    static String query(String url, String key) {
        int q = url.indexOf('?');
        if (q < 0) return null;
        int hash = url.indexOf('#', q);
        String qs = url.substring(q + 1, hash < 0 ? url.length() : hash);
        for (String kv : qs.split("&")) {
            int eq = kv.indexOf('=');
            if (eq > 0 && kv.substring(0, eq).equals(key)) return kv.substring(eq + 1);
        }
        return null;
    }

    static String decode(String s) {
        try {
            return java.net.URLDecoder.decode(s, "UTF-8");
        } catch (Exception e) {
            return s;
        }
    }
}
