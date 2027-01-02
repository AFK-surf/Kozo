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
import java.io.IOException;
import java.util.Locale;
import java.util.function.Consumer;

import surf.afk.kozo.net.ClipboardImageCache;
import surf.afk.kozo.net.KozoCore;

/** Read-only ContentProvider backing image copy to the Android system clipboard. */
public final class ClipboardImageProvider extends ContentProvider {
    private static volatile ClipboardImageCache cache;

    static void clear(java.util.concurrent.Executor worker) {
        cache.clear(worker);
    }

    static void copy(Context ctx, String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
        File out;
        try {
            out = cache.write(extension(name, type), source);
        } catch (IOException | RuntimeException e) {
            done.accept(false);
            return;
        }
        try {
            Uri uri = new Uri.Builder()
                    .scheme("content")
                    .authority(ctx.getPackageName() + ".clipboard")
                    .appendPath(out.getName())
                    .build();
            if (dev.invar.Host.mainHandler().post(() -> {
                boolean copied = false;
                try {
                    ClipboardManager cm = ctx.getSystemService(ClipboardManager.class);
                    if (cm != null && cache.available(out)) {
                        String label = name == null || name.isEmpty() ? "Image" : name;
                        cm.setPrimaryClip(ClipData.newUri(ctx.getContentResolver(), label, uri));
                        copied = true;
                    }
                } catch (RuntimeException ignored) {
                    // The system clipboard can refuse the URI.
                }
                if (!copied) out.delete();
                done.accept(copied);
            })) return;
        } catch (RuntimeException ignored) {
            // Could not schedule publication.
        }
        out.delete();
        done.accept(false);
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

    private File resolve(Uri uri) throws FileNotFoundException {
        return cache.resolve(uri == null ? null : uri.getLastPathSegment());
    }

    @Override public boolean onCreate() {
        cache = new ClipboardImageCache(getContext().getCacheDir());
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
