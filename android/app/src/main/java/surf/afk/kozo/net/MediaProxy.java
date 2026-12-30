package surf.afk.kozo.net;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Supplier;

/**
 * Where the app's images and videos are read from: a reader on this device's loopback that asks the server for a
 * document's media file with the session's cookies or the token ({@link KozoClient}), Range and all, and hands the
 * bytes on as they come. The host's own image and video readers (Invar's) know nothing of Kozo's credentials; the
 * program names its media under {@link #root()} instead of the server ({@code App::media_root}). Only this app's
 * readers know the root: it carries 128 random bits, and anything else is answered 404.
 */
public final class MediaProxy {
    private final KozoClient client;
    private final Supplier<String> workspace;
    private final String secret;
    private final ServerSocket socket;
    private volatile KozoCore local;
    private final ExecutorService pool = Executors.newFixedThreadPool(6, r -> {
        Thread t = new Thread(r, "kozo-media");
        t.setDaemon(true);
        return t;
    });

    /** Media of the workspace {@code workspace} says (the one followed), read through {@code client}. */
    public MediaProxy(KozoClient client, Supplier<String> workspace) throws IOException {
        this.client = client;
        this.workspace = workspace;
        byte[] r = new byte[16];
        new SecureRandom().nextBytes(r);
        StringBuilder b = new StringBuilder();
        for (byte x : r) b.append(String.format("%02x", x & 0xFF));
        this.secret = b.toString();
        // 127.0.0.1 itself: Android's getLoopbackAddress() is ::1, which root()'s URL does not name
        this.socket = new ServerSocket(0, 50, InetAddress.getByAddress(new byte[] {127, 0, 0, 1}));
        Thread t = new Thread(this::accept, "kozo-media-accept");
        t.setDaemon(true);
        t.start();
    }

    /** {@code App::media_root}: a document's {@code src} is read at {@code root + "/" + src}. */
    public String root() {
        return "http://127.0.0.1:" + socket.getLocalPort() + "/" + secret + "/media";
    }

    public void setLocal(KozoCore core) {
        local = core;
    }

    public void close() {
        try {
            socket.close();
        } catch (IOException ignored) {
            // closed already
        }
        pool.shutdownNow();
    }

    private void accept() {
        while (!socket.isClosed()) {
            try {
                Socket s = socket.accept();
                pool.execute(() -> serve(s));
            } catch (IOException e) {
                if (socket.isClosed()) return;
            }
        }
    }

    private void serve(Socket s) {
        try (Socket sock = s) {
            sock.setSoTimeout(30_000);
            InputStream in = new BufferedInputStream(sock.getInputStream());
            OutputStream out = sock.getOutputStream();
            String request = line(in);
            Map<String, String> heads = new HashMap<>();
            for (String h; !(h = line(in)).isEmpty(); ) {
                int colon = h.indexOf(':');
                if (colon > 0) heads.put(h.substring(0, colon).trim().toLowerCase(Locale.ROOT), h.substring(colon + 1).trim());
            }
            String[] parts = request.split(" ");
            if (parts.length < 2 || !(parts[0].equals("GET") || parts[0].equals("HEAD"))) {
                answer(out, 405, "Method Not Allowed");
                return;
            }
            String prefix = "/" + secret + "/media/";
            String resource = parts[1].startsWith(prefix) ? decode(parts[1].substring(prefix.length())) : "";
            if (resource.startsWith(ReplicaFiles.MEDIA)) {
                KozoCore core = local;
                ReplicaFiles files = core == null ? null : core.replicaFiles();
                ReplicaFiles.Handle handle = files == null ? null : files.media(resource.substring(ReplicaFiles.MEDIA.length()));
                if (handle == null) answer(out, 404, "Not Found");
                else serveLocal(out, parts[0], heads.get("range"), files, handle);
                return;
            }
            String path = Paths.media(workspace.get(), resource);
            if (path == null) {
                answer(out, 404, "Not Found");
                return;
            }
            Map<String, String> ask = new HashMap<>();
            if (heads.containsKey("range")) ask.put("Range", heads.get("range"));
            try (KozoClient.Stream r = client.open(path, ask, KozoClient.READ_TIMEOUT_MS)) {
                StringBuilder head = new StringBuilder();
                head.append("HTTP/1.1 ").append(r.status).append(' ').append(r.status < 400 ? "OK" : "Error").append("\r\n");
                for (String k : new String[] {"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "ETag", "Last-Modified"}) {
                    String v = r.header(k);
                    if (v != null) head.append(k).append(": ").append(v).append("\r\n");
                }
                head.append("Cache-Control: no-store\r\nConnection: close\r\n\r\n");
                out.write(head.toString().getBytes(StandardCharsets.ISO_8859_1));
                if (parts[0].equals("GET") && r.in != null) {
                    byte[] buf = new byte[64 * 1024];
                    for (int n; (n = r.in.read(buf)) > 0; ) out.write(buf, 0, n);
                }
                out.flush();
            } catch (IOException e) {
                answer(out, 502, "Bad Gateway");
            }
        } catch (IOException ignored) {
            // the reader went away
        }
    }

    private static void serveLocal(OutputStream out, String method, String range, ReplicaFiles files,
                                   ReplicaFiles.Handle handle) throws IOException {
        try (RandomAccessFile original = new RandomAccessFile(handle.file(), "r")) {
            long size = original.length();
            long first = 0;
            long end = size - 1;
            if (range != null) {
                try {
                    if (size == 0 || !range.matches("bytes=[0-9]*-[0-9]*")) throw new NumberFormatException();
                    String[] bounds = range.substring(6).split("-", -1);
                    if (bounds[0].isEmpty()) {
                        first = Math.max(0, size - Long.parseLong(bounds[1]));
                    } else {
                        first = Long.parseLong(bounds[0]);
                        if (!bounds[1].isEmpty()) end = Math.min(end, Long.parseLong(bounds[1]));
                    }
                    if (first > end) throw new NumberFormatException();
                } catch (NumberFormatException e) {
                    writeHead(out, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */" + size +
                            "\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n");
                    return;
                }
            }
            if (!files.valid(handle)) {
                answer(out, 404, "Not Found");
                return;
            }
            long left = end - first + 1;
            String response = range == null ? "HTTP/1.1 200 OK\r\n" :
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes " + first + "-" + end + "/" + size + "\r\n";
            writeHead(out, response + "Content-Type: " + handle.mime() + "\r\nContent-Length: " + left +
                    "\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n");
            if (method.equals("HEAD")) return;
            original.seek(first);
            byte[] bytes = new byte[64 * 1024];
            while (left > 0 && files.valid(handle)) {
                int n = original.read(bytes, 0, (int) Math.min(left, bytes.length));
                if (n < 0) break;
                out.write(bytes, 0, n);
                left -= n;
            }
        }
    }

    private static void writeHead(OutputStream out, String head) throws IOException {
        out.write(head.getBytes(StandardCharsets.ISO_8859_1));
        out.flush();
    }

    private static void answer(OutputStream out, int status, String reason) throws IOException {
        String head = "HTTP/1.1 " + status + " " + reason + "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        out.write(head.getBytes(StandardCharsets.ISO_8859_1));
        out.flush();
    }

    private static String line(InputStream in) throws IOException {
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        for (int c; (c = in.read()) >= 0; ) {
            if (c == '\n') break;
            if (c != '\r') b.write(c);
            if (b.size() > 8192) throw new IOException("line too long");
        }
        return b.toString("ISO-8859-1");
    }

    static String decode(String s) {
        int q = s.indexOf('?');
        if (q >= 0) s = s.substring(0, q);
        ByteArrayOutputStream b = new ByteArrayOutputStream();
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c == '%' && i + 2 < s.length()) {
                try {
                    b.write(Integer.parseInt(s.substring(i + 1, i + 3), 16));
                    i += 2;
                    continue;
                } catch (NumberFormatException ignored) {
                    // a lone %
                }
            }
            byte[] u = String.valueOf(c).getBytes(StandardCharsets.UTF_8);
            b.write(u, 0, u.length);
        }
        return new String(b.toByteArray(), StandardCharsets.UTF_8);
    }
}
