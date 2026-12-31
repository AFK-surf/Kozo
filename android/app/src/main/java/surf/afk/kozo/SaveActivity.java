package surf.afk.kozo;

import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import surf.afk.kozo.net.KozoCore;
import java.util.function.Consumer;

/**
 * Saves an export (`export.doc`: a .md or .zip) where the person says, with the system's
 * "save as" (ACTION_CREATE_DOCUMENT): the file written off the main thread, the program told once it is (or that it
 * was not). No window of its own.
 */
public final class SaveActivity extends Activity {
    private static final int SAVE = 1;
    private static final String EXTRA_TASK_ID = "kozo_save_task_id";
    private static final java.util.concurrent.atomic.AtomicInteger nextTaskId = new java.util.concurrent.atomic.AtomicInteger(1);
    private static final java.util.Map<Integer, PendingSave> pending = new java.util.HashMap<>();

    private static final class PendingSave {
        final String name, type;
        final KozoCore.Source source;
        final Consumer<Boolean> done;
        PendingSave(String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
            this.name = name;
            this.type = type;
            this.source = source;
            this.done = done;
        }
    }

    static void start(Context ctx, String n, String t, byte[] d, Consumer<Boolean> after) {
        start(ctx, n, t, new KozoCore.Source() {
            @Override public InputStream open() { return new ByteArrayInputStream(d); }
            @Override public long length() { return d.length; }
        }, after);
    }

    static void start(Context ctx, String n, String t, KozoCore.Source value, Consumer<Boolean> after) {
        java.util.List<PendingSave> superseded;
        int id = nextTaskId.getAndIncrement();
        synchronized (pending) {
            // (one at a time: an export asked for while another waits for its place ends that one unsaved)
            superseded = new java.util.ArrayList<>(pending.values());
            pending.clear();
            pending.put(id, new PendingSave(n, t == null || t.isEmpty() ? "application/octet-stream" : t, value, after));
        }
        for (PendingSave old : superseded) {
            if (old.source != null) old.source.finished();
            if (old.done != null) old.done.accept(false);
        }
        Bridge.start(new Intent(ctx, SaveActivity.class).putExtra(EXTRA_TASK_ID, id));
    }

    private int taskId = -1;

    private static PendingSave peek(int id) {
        synchronized (pending) {
            return pending.get(id);
        }
    }

    private static PendingSave take(int id) {
        synchronized (pending) {
            return pending.remove(id);
        }
    }

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        taskId = getIntent().getIntExtra(EXTRA_TASK_ID, -1);
        PendingSave task = peek(taskId);
        if (task == null || task.source == null || task.done == null) {
            finish();
            return;
        }
        if (saved != null) return;
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType(task.type)
                .putExtra(Intent.EXTRA_TITLE, task.name);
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

    @Override
    protected void onDestroy() {
        // Keep the pending export intact across configuration changes (rotation/fold) so the recreated instance can finish it.
        if (isFinishing() && !isChangingConfigurations()) {
            PendingSave task = take(taskId);
            if (task != null) {
                if (task.source != null) task.source.finished();
                if (task.done != null) task.done.accept(false);
            }
        }
        super.onDestroy();
    }

    private void finishWith(boolean write, Intent got) {
        PendingSave task = take(taskId);
        if (task == null || task.done == null) {
            finish();
            return;
        }
        KozoCore.Source src = task.source;
        Consumer<Boolean> after = task.done;
        if (!write || src == null) {
            if (src != null) src.finished();
            finish();
            after.accept(false);
            return;
        }
        android.content.ContentResolver cr = getApplicationContext().getContentResolver();
        android.net.Uri uri = got.getData();
        // Keep the activity (and SAF write grant) alive until the stream finishes writing.
        new Thread(() -> {
            boolean ok;
            try {
                try (InputStream in = src.open(); OutputStream out = cr.openOutputStream(uri, "wt")) {
                    if (out == null) throw new IOException("no stream");
                    byte[] bytes = new byte[64 * 1024];
                    for (int n; (n = in.read(bytes)) >= 0; ) {
                        if (n > 0) out.write(bytes, 0, n);
                    }
                }
                ok = true;
            } catch (IOException | RuntimeException e) {
                ok = false;
            } finally {
                src.finished();
                runOnUiThread(this::finish);
            }
            after.accept(ok);
        }, "kozo-save").start();
    }
}
