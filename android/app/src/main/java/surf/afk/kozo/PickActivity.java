package surf.afk.kozo;

import android.app.Activity;
import android.content.ClipData;
import android.content.ContentResolver;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.provider.OpenableColumns;

import java.io.FileNotFoundException;
import java.io.InputStream;

import surf.afk.kozo.net.KozoCore;

/**
 * The system's document picker (Storage Access Framework, ACTION_OPEN_DOCUMENT) for what can go into a workspace:
 * images and videos are uploaded, streamed from the document as they are read (never whole in memory), Markdown and
 * ZIP files imported, as kozo.js does with files a page is given. No window of its own; gone once the picker is.
 */
public final class PickActivity extends Activity {
    private static final int PICK = 1;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        if (saved != null) return;
        Intent i = new Intent(Intent.ACTION_OPEN_DOCUMENT)
                .addCategory(Intent.CATEGORY_OPENABLE)
                .setType("*/*")
                .putExtra(Intent.EXTRA_MIME_TYPES, new String[] {
                        "image/*", "video/*", "text/markdown", "text/x-markdown", "text/plain", "application/zip",
                        "application/x-zip-compressed", "application/octet-stream"})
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
        if (request == PICK && result == RESULT_OK && data != null) {
            ClipData clips = data.getClipData();
            if (clips != null) {
                for (int i = 0; i < clips.getItemCount(); i++) send(clips.getItemAt(i).getUri());
            } else if (data.getData() != null) {
                send(data.getData());
            }
        }
        finish();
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
        String type = cr.getType(uri);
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
        switch (KozoCore.kindOf(name, type)) {
            case "upload": core.upload(name, type, src); break;
            case "import": core.importFile(name, src); break;
            default: break;
        }
    }
}
