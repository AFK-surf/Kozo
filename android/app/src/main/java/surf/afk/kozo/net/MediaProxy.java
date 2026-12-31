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

/** Streams verified device originals to Invar's image and video readers on loopback. */
public final class MediaProxy {
    private final String secret;
    private final ServerSocket socket;
    private final KozoCore local;
    private final ExecutorService pool = Executors.newFixedThreadPool(6, r -> {
        Thread t = new Thread(r, "kozo-media");
        t.setDaemon(true);
        return t;
    });

    public MediaProxy(KozoCore core) throws IOException {
        local = core;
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
                try {
                    pool.execute(() -> serve(s));
                } catch (java.util.concurrent.RejectedExecutionException e) {
                    try { s.close(); } catch (IOException ignored) {}
                }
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
            int headerCount = 0;
            for (String h; !(h = line(in)).isEmpty(); ) {
                if (++headerCount > 64) {
                    answer(out, 431, "Request Header Fields Too Large");
                    return;
                }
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
            ReplicaFiles files = local.replicaFiles();
            ReplicaFiles.Handle handle = resource.startsWith(ReplicaFiles.MEDIA) && files != null
                    ? files.media(resource.substring(ReplicaFiles.MEDIA.length())) : null;
            if (handle == null) answer(out, 404, "Not Found");
            else serveLocal(out, parts[0], heads.get("range"), files, handle);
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
