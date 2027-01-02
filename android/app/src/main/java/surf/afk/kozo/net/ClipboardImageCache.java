package surf.afk.kozo.net;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Comparator;
import java.util.UUID;
import java.util.concurrent.Executor;
import java.util.concurrent.atomic.AtomicInteger;

/** Private files backing image URIs on the system clipboard. */
public final class ClipboardImageCache {
    private static final int MAX_FILES = 4;
    private final File dir;
    private final AtomicInteger clearing = new AtomicInteger();
    private volatile boolean clearFailed;

    public ClipboardImageCache(File cacheDir) {
        dir = new File(cacheDir, "kozo-clipboard");
    }

    public File write(String ext, KozoCore.Source source) throws IOException {
        if (clearing.get() != 0 || clearFailed) {
            throw new IOException("clipboard_unavailable");
        }
        Files.createDirectories(dir.toPath());
        File out = new File(dir, UUID.randomUUID() + "." + ext);
        // Create the file before opening the scope-checked source. A concurrent clear can
        // unlink the open file and the copy will never recreate it after revocation.
        try {
            try (OutputStream os = new FileOutputStream(out); InputStream in = source.open()) {
                byte[] buf = new byte[64 * 1024];
                for (int n; (n = in.read(buf)) > 0; ) os.write(buf, 0, n);
            }
            if (!prune(MAX_FILES)) throw new IOException("clipboard_unavailable");
            if (!available(out)) throw new IOException("clipboard_unavailable");
            return out;
        } catch (IOException | RuntimeException e) {
            out.delete();
            throw e;
        }
    }

    public File resolve(String token) throws FileNotFoundException {
        if (token == null || !token.matches("[0-9a-f-]{36}\\.[a-z0-9]{1,10}")) {
            throw new FileNotFoundException("invalid");
        }
        File file = new File(dir, token);
        if (!available(file)) throw new FileNotFoundException("missing");
        return file;
    }

    public boolean available(File file) {
        return clearing.get() == 0 && !clearFailed && file.isFile();
    }

    /** Revoke access immediately, even when called from the render thread. */
    public void clear(Executor worker) {
        clearing.incrementAndGet();
        worker.execute(() -> {
            try {
                clearFailed = !prune(0);
            } finally {
                clearing.decrementAndGet();
            }
        });
    }

    private boolean prune(int keep) {
        File[] files = dir.listFiles(File::isFile);
        if (files == null) return !dir.exists();
        if (files.length <= keep) return true;
        if (keep > 0) Arrays.sort(files, Comparator.comparingLong(File::lastModified).reversed());
        boolean ok = true;
        for (int i = keep; i < files.length; i++) {
            if (!files[i].delete() && files[i].exists()) ok = false;
        }
        return ok;
    }
}
