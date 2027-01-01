package surf.afk.kozo;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.Arrays;
import java.util.Comparator;
import java.util.Locale;
import java.util.UUID;
import java.util.function.Consumer;

import surf.afk.kozo.net.KozoCore;

/** Read-only ContentProvider backing image copy to the Android system clipboard. */
public final class ClipboardImageProvider extends ContentProvider {
    private static final String DIR = "kozo-clipboard";
    private static final int MAX_FILES = 4;

    static void copy(Context ctx, String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
        try {
            File dir = new File(ctx.getCacheDir(), DIR);
            if (!dir.isDirectory() && !dir.mkdirs()) {
                done.accept(false);
                return;
            }
            String ext = extension(name, type);
            String token = UUID.randomUUID().toString() + "." + ext;
            File out = new File(dir, token);
            try (InputStream in = source.open(); OutputStream os = new FileOutputStream(out)) {
                byte[] buf = new byte[64 * 1024];
                for (int n; (n = in.read(buf)) > 0; ) os.write(buf, 0, n);
            }
            prune(dir);
            Uri uri = new Uri.Builder()
                    .scheme("content")
                    .authority(ctx.getPackageName() + ".clipboard")
                    .appendPath(token)
                    .build();
            dev.invar.Host.mainHandler().post(() -> {
                try {
                    ClipboardManager cm = ctx.getSystemService(ClipboardManager.class);
                    if (cm == null) {
                        done.accept(false);
                        return;
                    }
                    cm.setPrimaryClip(ClipData.newUri(ctx.getContentResolver(), name == null || name.isEmpty() ? "Image" : name, uri));
                    done.accept(true);
                } catch (RuntimeException e) {
                    done.accept(false);
                }
            });
        } catch (IOException | RuntimeException e) {
            done.accept(false);
        }
    }

    private static String extension(String name, String type) {
        if (name != null) {
            int dot = name.lastIndexOf('.');
            if (dot >= 0 && dot + 1 < name.length()) {
                String ext = name.substring(dot + 1).toLowerCase(Locale.ROOT);
                if (ext.matches("[a-z0-9]{1,10}")) return ext;
            }
        }
        if ("image/jpeg".equals(type)) return "jpg";
        if ("image/webp".equals(type)) return "webp";
        if ("image/gif".equals(type)) return "gif";
        if ("image/avif".equals(type)) return "avif";
        if ("image/svg+xml".equals(type)) return "svg";
        return "png";
    }

    private static void prune(File dir) {
        File[] files = dir.listFiles(File::isFile);
        if (files == null || files.length <= MAX_FILES) return;
        Arrays.sort(files, Comparator.comparingLong(File::lastModified).reversed());
        for (int i = MAX_FILES; i < files.length; i++) files[i].delete();
    }

    private File resolve(Uri uri) throws FileNotFoundException {
        Context ctx = getContext();
        String seg = uri == null ? null : uri.getLastPathSegment();
        if (ctx == null || seg == null || !seg.matches("[0-9a-f-]{36}\\.[a-z0-9]{1,10}")) {
            throw new FileNotFoundException("invalid");
        }
        File f = new File(new File(ctx.getCacheDir(), DIR), seg);
        if (!f.isFile()) throw new FileNotFoundException("missing");
        return f;
    }

    @Override public boolean onCreate() {
        return true;
    }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"r".equals(mode)) throw new SecurityException("read-only");
        return ParcelFileDescriptor.open(resolve(uri), ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override public String getType(Uri uri) {
        String seg = uri == null ? null : uri.getLastPathSegment();
        if (seg == null) return "application/octet-stream";
        String lower = seg.toLowerCase(Locale.ROOT);
        if (lower.endsWith(".png")) return "image/png";
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        if (lower.endsWith(".gif")) return "image/gif";
        if (lower.endsWith(".webp")) return "image/webp";
        if (lower.endsWith(".avif")) return "image/avif";
        if (lower.endsWith(".svg")) return "image/svg+xml";
        return "application/octet-stream";
    }

    @Override public Cursor query(Uri uri, String[] projection, String selection, String[] selectionArgs, String sortOrder) {
        try {
            File f = resolve(uri);
            String[] cols = projection != null ? projection : new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
            MatrixCursor cursor = new MatrixCursor(cols, 1);
            Object[] row = new Object[cols.length];
            for (int i = 0; i < cols.length; i++) {
                if (OpenableColumns.DISPLAY_NAME.equals(cols[i])) row[i] = f.getName();
                else if (OpenableColumns.SIZE.equals(cols[i])) row[i] = f.length();
            }
            cursor.addRow(row);
            return cursor;
        } catch (FileNotFoundException e) {
            return new MatrixCursor(new String[0], 0);
        }
    }

    @Override public Uri insert(Uri uri, ContentValues values) { throw new UnsupportedOperationException(); }
    @Override public int delete(Uri uri, String selection, String[] selectionArgs) { throw new UnsupportedOperationException(); }
    @Override public int update(Uri uri, ContentValues values, String selection, String[] selectionArgs) { throw new UnsupportedOperationException(); }
}
