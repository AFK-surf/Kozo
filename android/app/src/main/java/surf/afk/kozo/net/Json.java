package surf.afk.kozo.net;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The little JSON the bridge reads and writes: the program's requests ({@code { id, method, path, body, save }}), an
 * export's answer ({@code { name, content_type, data_base64 }}) and the answers it hands back. Pure Java (no
 * org.json), so the bridge's tests run on any JDK.
 */
public final class Json {
    private Json() {}

    /** {@code s} as a JSON string literal. */
    public static String quote(String s) {
        StringBuilder b = new StringBuilder(s.length() + 2);
        b.append('"');
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"': b.append("\\\""); break;
                case '\\': b.append("\\\\"); break;
                case '\n': b.append("\\n"); break;
                case '\r': b.append("\\r"); break;
                case '\t': b.append("\\t"); break;
                default:
                    if (c < 0x20) b.append(String.format("\\u%04x", (int) c));
                    else b.append(c);
            }
        }
        return b.append('"').toString();
    }

    /** An object of string, number, boolean, nested-JSON ({@link Raw}) or null values, in the order given. */
    public static String object(Object... kv) {
        StringBuilder b = new StringBuilder("{");
        for (int i = 0; i + 1 < kv.length; i += 2) {
            if (i > 0) b.append(',');
            b.append(quote((String) kv[i])).append(':');
            Object v = kv[i + 1];
            if (v == null) b.append("null");
            else if (v instanceof String) b.append(quote((String) v));
            else if (v instanceof Raw) b.append(((Raw) v).json);
            else b.append(v);
        }
        return b.append('}').toString();
    }

    /** Serializes values returned by parse, preserving object field order. */
    static String encode(Object value) {
        if (value instanceof Map) {
            StringBuilder out = new StringBuilder("{");
            for (Map.Entry<?, ?> entry : ((Map<?, ?>) value).entrySet()) {
                if (out.length() > 1) out.append(',');
                out.append(quote((String) entry.getKey())).append(':').append(encode(entry.getValue()));
            }
            return out.append('}').toString();
        }
        if (value instanceof List) {
            StringBuilder out = new StringBuilder("[");
            for (Object item : (List<?>) value) {
                if (out.length() > 1) out.append(',');
                out.append(encode(item));
            }
            return out.append(']').toString();
        }
        if (value instanceof String) return quote((String) value);
        if (value instanceof Raw) return ((Raw) value).json;
        return String.valueOf(value);
    }

    /** JSON text put into {@link #object} as it is. */
    public static final class Raw {
        final String json;

        public Raw(String json) {
            this.json = json;
        }
    }

    /** Parses JSON text: maps, lists, strings, Double or Long numbers, Booleans and null. */
    public static Object parse(String s) {
        Parser p = new Parser(s);
        p.ws();
        Object v = p.value(0);
        p.ws();
        if (p.i != s.length()) throw new IllegalArgumentException("trailing characters at " + p.i);
        return v;
    }

    /** A field of a parsed object as a string ("" where it is missing or not a string). */
    public static String str(Object obj, String key) {
        Object v = obj instanceof Map ? ((Map<?, ?>) obj).get(key) : null;
        return v instanceof String ? (String) v : "";
    }

    /** A field of a parsed object as a long ({@code dflt} where it is missing or not a number). */
    public static long num(Object obj, String key, long dflt) {
        Object v = obj instanceof Map ? ((Map<?, ?>) obj).get(key) : null;
        return v instanceof Number ? ((Number) v).longValue() : dflt;
    }

    /** A field of a parsed object as a boolean. */
    public static boolean bool(Object obj, String key) {
        Object v = obj instanceof Map ? ((Map<?, ?>) obj).get(key) : null;
        return Boolean.TRUE.equals(v);
    }

    private static final class Parser {
        final String s;
        int i;

        Parser(String s) {
            this.s = s;
        }

        void ws() {
            while (i < s.length() && " \t\r\n".indexOf(s.charAt(i)) >= 0) i++;
        }

        IllegalArgumentException bad(String what) {
            return new IllegalArgumentException(what + " at " + i);
        }

        Object value(int depth) {
            if (i >= s.length()) throw bad("end of text");
            char c = s.charAt(i);
            if (c == '{' || c == '[') {
                if (depth >= 128) throw new IllegalArgumentException("JSON nesting too deep");
                return c == '{' ? obj(depth + 1) : arr(depth + 1);
            }
            if (c == '"') return string();
            if (s.startsWith("true", i)) { i += 4; return Boolean.TRUE; }
            if (s.startsWith("false", i)) { i += 5; return Boolean.FALSE; }
            if (s.startsWith("null", i)) { i += 4; return null; }
            return number();
        }

        Map<String, Object> obj(int depth) {
            Map<String, Object> m = new LinkedHashMap<>();
            i++;
            ws();
            if (i < s.length() && s.charAt(i) == '}') { i++; return m; }
            for (;;) {
                ws();
                if (i >= s.length() || s.charAt(i) != '"') throw bad("a key");
                String k = string();
                ws();
                if (i >= s.length() || s.charAt(i) != ':') throw bad("':'");
                i++;
                ws();
                m.put(k, value(depth));
                ws();
                if (i >= s.length()) throw bad("end of object");
                char c = s.charAt(i++);
                if (c == '}') return m;
                if (c != ',') throw bad("',' or '}'");
            }
        }

        List<Object> arr(int depth) {
            List<Object> l = new ArrayList<>();
            i++;
            ws();
            if (i < s.length() && s.charAt(i) == ']') { i++; return l; }
            for (;;) {
                ws();
                l.add(value(depth));
                ws();
                if (i >= s.length()) throw bad("end of array");
                char c = s.charAt(i++);
                if (c == ']') return l;
                if (c != ',') throw bad("',' or ']'");
            }
        }

        String string() {
            StringBuilder b = new StringBuilder();
            i++;
            for (;;) {
                if (i >= s.length()) throw bad("end of string");
                char c = s.charAt(i++);
                if (c == '"') return b.toString();
                if (c != '\\') { b.append(c); continue; }
                if (i >= s.length()) throw bad("escape");
                char e = s.charAt(i++);
                switch (e) {
                    case '"': b.append('"'); break;
                    case '\\': b.append('\\'); break;
                    case '/': b.append('/'); break;
                    case 'b': b.append('\b'); break;
                    case 'f': b.append('\f'); break;
                    case 'n': b.append('\n'); break;
                    case 'r': b.append('\r'); break;
                    case 't': b.append('\t'); break;
                    case 'u':
                        if (i + 4 > s.length()) throw bad("\\u escape");
                        b.append((char) Integer.parseInt(s.substring(i, i + 4), 16));
                        i += 4;
                        break;
                    default: throw bad("escape \\" + e);
                }
            }
        }

        Object number() {
            int start = i;
            boolean real = false;
            while (i < s.length()) {
                char c = s.charAt(i);
                if (c == '.' || c == 'e' || c == 'E') real = true;
                else if (!(c == '-' || c == '+' || (c >= '0' && c <= '9'))) break;
                i++;
            }
            if (start == i) throw bad("a value");
            String t = s.substring(start, i);
            if (!real) {
                try {
                    return Long.parseLong(t);
                } catch (NumberFormatException e) {
                    // too long for a long: a double
                }
            }
            return Double.parseDouble(t);
        }
    }
}
