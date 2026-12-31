package surf.afk.kozo;

import android.app.Activity;
import android.content.ClipData;
import android.content.ContentResolver;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.util.ArrayList;
import java.util.List;
import java.io.InputStream;

import surf.afk.kozo.net.KozoCore;

/**
 * The system's document picker (Storage Access Framework, ACTION_OPEN_DOCUMENT) for what can go into a workspace:
 * images and videos are uploaded, streamed from the document as they are read (never whole in memory), Markdown and
 * ZIP files imported, as kozo.js does with files a page is given. No window of its own; gone once the picker is.
 */
public final class PickActivity extends Activity {
    static final String IMPORT_ONLY = "import_only";
    static final String WORKSPACE = "workspace";
    private static final int PICK = 1;
    private boolean importOnly;
    private String pickWorkspace = "";

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        Intent launch = getIntent();
        importOnly = launch != null && launch.getBooleanExtra(IMPORT_ONLY, false);
        String ws = launch != null ? launch.getStringExtra(WORKSPACE) : null;
        pickWorkspace = ws == null ? "" : ws;
        if (saved != null) return;
        String[] mimes = importOnly
                ? new String[] {
                        "text/markdown", "text/x-markdown", "text/plain", "application/zip",
                        "application/x-zip-compressed", "application/octet-stream"}
                : new String[] {
                        "image/*", "video/*", "audio/mpeg", "audio/mp4", "text/markdown", "text/x-markdown", "text/plain", "application/zip",
                        "application/x-zip-compressed", "application/octet-stream"};
        Intent i = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*")
                .putExtra(Intent.EXTRA_MIME_TYPES, mimes)
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
        try {
            startActivityForResult(i, PICK);
        } catch (android.content.ActivityNotFoundException e) {
            finish();
        }
    }

    @Override
    protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request != PICK || result != RESULT_OK || data == null) {
            finish();
            return;
        }
        List<Uri> uris = new ArrayList<>();
        ClipData clips = data.getClipData();
        if (clips != null) {
            for (int i = 0; i < clips.getItemCount(); i++) uris.add(clips.getItemAt(i).getUri());
        } else if (data.getData() != null) {
            uris.add(data.getData());
        }
        // Keep the system's read grant alive while a scoped pick is copied off the activity thread.
        new Thread(() -> {
            try {
                for (Uri uri : uris) send(uri);
            } finally {
                runOnUiThread(this::finish);
            }
        }, "kozo-document-picker").start();
    }

    private void send(Uri uri) {
        KozoCore core = Bridge.core;
        if (core == null || uri == null) return;
        ContentResolver cr = getApplicationContext().getContentResolver();
        String name = "file";
        try (Cursor c = cr.query(uri, new String[] {OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                if (!c.isNull(0)) name = c.getString(0);
            }
        } catch (RuntimeException ignored) {
            // a provider that says nothing of its documents
        }
        String type;
        try {
            type = cr.getType(uri);
        } catch (RuntimeException e) {
            core.pickerUnreadable(pickWorkspace, name);
            return;
        }
        name = withMimeExtension(name, type);
        sendScoped(core, cr, uri, name, type);
    }

    private static String withMimeExtension(String name, String type) {
        if (name == null || name.isEmpty()) name = "file";
        if (name.indexOf('.') >= 0 || type == null || type.isEmpty()) return name;
        String t = type.toLowerCase(java.util.Locale.ROOT);
        int semi = t.indexOf(';');
        if (semi >= 0) t = t.substring(0, semi).trim();
        String ext;
        switch (t) {
            case "image/jpeg": ext = "jpg"; break;
            case "image/png": ext = "png"; break;
            case "image/gif": ext = "gif"; break;
            case "image/webp": ext = "webp"; break;
            case "image/avif": ext = "avif"; break;
            case "image/svg+xml": ext = "svg"; break;
            case "video/mp4": ext = "mp4"; break;
            case "video/quicktime": ext = "mov"; break;
            case "video/webm": ext = "webm"; break;
            case "audio/mpeg": ext = "mp3"; break;
            case "audio/mp4": ext = "m4a"; break;
            case "text/markdown":
            case "text/x-markdown": ext = "md"; break;
            case "application/zip":
            case "application/x-zip-compressed": ext = "zip"; break;
            default: ext = ""; break;
        }
        return ext.isEmpty() ? name : name + "." + ext;
    }

    private void sendScoped(KozoCore core, ContentResolver resolver, Uri uri, String name, String type) {
        File copied = null;
        try {
            copied = File.createTempFile("kozo-picked-", ".part", getCacheDir());
            try (InputStream in = resolver.openInputStream(uri); FileOutputStream out = new FileOutputStream(copied)) {
                if (in == null) throw new FileNotFoundException(name);
                byte[] bytes = new byte[64 * 1024];
                for (int count; (count = in.read(bytes)) >= 0;) {
                    if (count != 0) out.write(bytes, 0, count);
                }
            }
            File selected = copied;
            KozoCore.Source source = new KozoCore.Source() {
                @Override public InputStream open() throws IOException { return new FileInputStream(selected); }
                @Override public long length() { return selected.length(); }
                @Override public void finished() { selected.delete(); }
            };
            if (core.handlePicked(pickWorkspace, name, type, source, importOnly)) copied = null;
        } catch (IOException | RuntimeException e) {
            core.pickerUnreadable(pickWorkspace, name);
        } finally {
            if (copied != null) copied.delete();
        }
    }

}
