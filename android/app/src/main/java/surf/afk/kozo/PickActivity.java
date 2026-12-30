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
import java.io.FileInputStream;
import java.io.FileNotFoundException;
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
        long size = -1;
        try (Cursor c = cr.query(uri, new String[] {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE}, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                if (!c.isNull(0)) name = c.getString(0);
                if (!c.isNull(1)) size = c.getLong(1);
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
        if (pickWorkspace.startsWith("{")) {
            sendScoped(core, cr, uri, name, type);
            return;
        }
        final long length = size;
        KozoCore.Source src = new KozoCore.Source() {
            @Override public InputStream open() throws FileNotFoundException {
                InputStream in = cr.openInputStream(uri);
                if (in == null) throw new FileNotFoundException(uri.toString());
                return in;
            }

            @Override public long length() {
                return length;
            }
        };
        core.handlePicked(pickWorkspace, name, type, src, importOnly);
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
