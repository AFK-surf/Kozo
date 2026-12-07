package surf.afk.kozo;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;

import java.io.OutputStream;
import java.util.function.Consumer;

/**
 * Saves an export (`export.doc`, `export.workspace`: a .md or .zip) where the person says, with the system's
 * "save as" (ACTION_CREATE_DOCUMENT): the file written off the main thread, the program told once it is (or that it
 * was not). No window of its own.
 */
public final class SaveActivity extends Activity {
    private static final int SAVE = 1;
    private static String name, type;
    private static byte[] data;
    private static Consumer<Boolean> done;

    static synchronized void start(Context ctx, String n, String t, byte[] d, Consumer<Boolean> after) {
        // (one at a time: an export asked for while another waits for its place ends that one unsaved)
        if (done != null) done.accept(false);
        name = n;
        type = t == null || t.isEmpty() ? "application/octet-stream" : t;
        data = d;
        done = after;
        Bridge.start(new Intent(ctx, SaveActivity.class));
    }

    private static synchronized Object[] take() {
        Object[] o = {data, done};
        data = null;
        done = null;
        return o;
    }

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        if (saved != null) return;
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType(type)
                .putExtra(Intent.EXTRA_TITLE, name);
        try {
            startActivityForResult(i, SAVE);
        } catch (android.content.ActivityNotFoundException e) {
            finishWith(false, null);
        }
    }

    @Override
    protected void onActivityResult(int request, int result, Intent got) {
        super.onActivityResult(request, result, got);
        finishWith(request == SAVE && result == RESULT_OK && got != null && got.getData() != null, got);
    }

    @SuppressWarnings("unchecked")
    private void finishWith(boolean write, Intent got) {
        Object[] o = take();
        byte[] bytes = (byte[]) o[0];
        Consumer<Boolean> after = (Consumer<Boolean>) o[1];
        finish();
        if (after == null) return;
        if (!write || bytes == null) {
            after.accept(false);
            return;
        }
        android.content.ContentResolver cr = getApplicationContext().getContentResolver();
        android.net.Uri uri = got.getData();
        new Thread(() -> {
            boolean ok;
            try (OutputStream out = cr.openOutputStream(uri, "wt")) {
                if (out == null) throw new java.io.IOException("no stream");
                out.write(bytes);
                ok = true;
            } catch (Exception e) {
                ok = false;
            }
            after.accept(ok);
        }, "kozo-save").start();
    }
}
