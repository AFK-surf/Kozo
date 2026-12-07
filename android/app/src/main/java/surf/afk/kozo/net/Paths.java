package surf.afk.kozo.net;

import java.nio.charset.StandardCharsets;

/** The server's paths the bridge makes itself, encoded as {@code kozo_core::url_encode} encodes them. */
public final class Paths {
    private Paths() {}

    /** Percent-encodes a path segment or query value (RFC 3986 unreserved characters kept). */
    public static String encode(String s) {
        StringBuilder b = new StringBuilder();
        for (byte x : s.getBytes(StandardCharsets.UTF_8)) {
            int c = x & 0xFF;
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_'
                    || c == '.' || c == '~') {
                b.append((char) c);
            } else {
                b.append('%').append(Character.toUpperCase(Character.forDigit(c >> 4, 16)))
                        .append(Character.toUpperCase(Character.forDigit(c & 15, 16)));
            }
        }
        return b.toString();
    }

    /** A workspace's API root. */
    public static String workspace(String ws) {
        return "/api/v1/workspaces/" + encode(ws);
    }

    /**
     * Where a document's media file {@code src} (as the document names it, {@code assets/7a/7a3f….jpg}) is read from
     * on the server: {@code kozo_core::asset_url} without its origin. Null for what is not the workspace's own.
     */
    public static String media(String ws, String src) {
        if (ws.isEmpty() || src.isEmpty() || src.startsWith("/") || src.contains("://") || src.contains("..")) return null;
        if (src.startsWith("assets/")) {
            String base = src.substring(src.lastIndexOf('/') + 1);
            return workspace(ws) + "/assets/" + encode(base);
        }
        return workspace(ws) + "/" + src;
    }
}
