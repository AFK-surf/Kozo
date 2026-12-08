package surf.afk.kozo.net;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.Collections;

/**
 * A workspace's event stream ({@code GET /api/v1/workspaces/:ws/events}), followed on a thread of its own, one
 * workspace at a time, as kozo.js's EventSource: each of the events the program reads handed on by name, the
 * stream opened again after it drops (a second, then longer, up to half a minute), and after the session is renewed
 * where it was refused (401).
 */
public final class Events {
    /** Receives each SSE event tagged with the stream's originating workspace id. */
    @FunctionalInterface
    public interface Listener {
        void onEvent(String ws, String event, String data);
    }

    /** The events the program decodes (server/src/kozo/events/event.gleam). */
    static final String[] NAMES = {"doc.changed", "doc.moved", "doc.deleted", "folder.moved", "folder.deleted", "workspace.changed"};

    private final KozoClient client;
    private final Listener said;
    /** The stream is followed again after a gap: what happened in it went unheard. */
    private final Runnable resumed;
    private Thread thread;
    private volatile KozoClient.Stream open;
    private String following = "";

    /** {@code said.onEvent(ws, event, data)} for each event, on the stream's thread. */
    public Events(KozoClient client, Listener said, Runnable resumed) {
        this.client = client;
        this.said = said;
        this.resumed = resumed;
    }

    /** Follows {@code ws} ("" none), letting go of the one followed before. */
    public synchronized void follow(String ws) {
        if (ws.equals(following) && thread != null && thread.isAlive()) return;
        stop();
        following = ws;
        if (ws.isEmpty()) return;
        Thread t = new Thread(() -> run(ws), "kozo-events");
        t.setDaemon(true);
        thread = t;
        t.start();
    }

    public synchronized void stop() {
        following = "";
        Thread t = thread;
        thread = null;
        if (t != null) t.interrupt();
        KozoClient.Stream s = open;
        if (s != null) s.close();
    }

    private boolean current(String ws) {
        synchronized (this) {
            return thread == Thread.currentThread() && ws.equals(following);
        }
    }

    private void run(String ws) {
        long backoff = 1000;
        boolean before = false;
        String path = "/api/v1/workspaces/" + Paths.encode(ws) + "/events";
        while (current(ws)) {
            boolean heard = false;
            try (KozoClient.Stream s = client.open(path, Collections.singletonMap("Accept", "text/event-stream"), 0)) {
                open = s;
                // refused even after the client renewed the session (it said so): nothing to follow
                if (s.status == 401 || s.status == 403 || s.status == 404) return;
                if (s.status == 200 && s.in != null) {
                    if (before) resumed.run();
                    before = true;
                    BufferedReader r = new BufferedReader(new InputStreamReader(s.in, StandardCharsets.UTF_8));
                    Sse sse = new Sse();
                    for (String line; current(ws) && (line = r.readLine()) != null; ) {
                        heard = true;
                        Sse.Event e = sse.line(line);
                        if (e != null && wanted(e.name)) said.onEvent(ws, e.name, e.data);
                    }
                }
            } catch (IOException e) {
                // dropped: opened again below
            } finally {
                open = null;
            }
            if (heard) backoff = 1000;
            try {
                Thread.sleep(backoff);
            } catch (InterruptedException e) {
                return;
            }
            backoff = Math.min(backoff * 2, 30_000);
        }
    }

    static boolean wanted(String name) {
        for (String n : NAMES) {
            if (n.equals(name)) return true;
        }
        return false;
    }
}
