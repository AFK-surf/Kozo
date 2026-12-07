package surf.afk.kozo.net;

/**
 * A server-sent events stream read a line at a time (the WHATWG event-stream format): {@code event:} names the
 * message, {@code data:} lines are joined with newlines, a blank line ends it, {@code :} lines are comments (the
 * server's keep-alives).
 */
public final class Sse {
    /** One message: its {@code event:} name ("message" where it gave none) and data. */
    public static final class Event {
        public final String name, data;

        Event(String name, String data) {
            this.name = name;
            this.data = data;
        }
    }

    private String name = "";
    private StringBuilder data;

    /** The next line (without its line ending): the message it ends, else null. */
    public Event line(String line) {
        if (line.isEmpty()) {
            Event e = data == null ? null : new Event(name.isEmpty() ? "message" : name, data.toString());
            name = "";
            data = null;
            return e;
        }
        if (line.startsWith(":")) return null;
        int colon = line.indexOf(':');
        String field = colon < 0 ? line : line.substring(0, colon);
        String value = colon < 0 ? "" : line.substring(colon + 1);
        if (value.startsWith(" ")) value = value.substring(1);
        if (field.equals("event")) {
            name = value;
        } else if (field.equals("data")) {
            if (data == null) data = new StringBuilder();
            else data.append('\n');
            data.append(value);
        }
        return null;
    }
}
