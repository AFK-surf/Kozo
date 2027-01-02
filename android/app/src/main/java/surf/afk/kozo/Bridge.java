package surf.afk.kozo;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.AssetManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.function.Consumer;

import dev.invar.KozoHost;
import dev.invar.NativeViews;
import surf.afk.kozo.net.KozoCore;
import surf.afk.kozo.net.MediaProxy;
import surf.afk.kozo.net.ServerUrl;

/**
 * Kozo's app calls on Android (ui/packages/kozo_android/src/main.pion has the protocol): the program's {@code said}
 * and {@code tell} come here through native/kozo_bridge.c, on the program's thread, and go straight to
 * {@link KozoCore}, which answers from memory or hands the work to its own threads. What only Android can do (the
 * document picker, saving a file, the login screen, keeping things between starts) is {@link Platform}'s.
 */
public final class Bridge {
    private static final String TAG = "kozo";
    static final String PREFS = "kozo";

    static volatile KozoCore core;
    static volatile MediaProxy media;
    static Context app;

    private Bridge() {}

    static {
        System.loadLibrary("invar_android");
    }

    /** Hands the program's app calls to this class (native/kozo_bridge.c: invar_host_app_calls_utf8). */
    private static native void nativeInstall();

    /** Once, before the program starts (KozoActivity, ahead of Invar's MainActivity). */
    static synchronized void init(Context context) {
        if (core != null) return;
        app = context.getApplicationContext();
        SharedPreferences prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        String origin = prefs.getString("origin", "");
        String token = Secrets.read(app, prefs.getString("token", ""));
        String cookies = Secrets.read(app, prefs.getString("cookies", ""));
        core = new KozoCore(new Platform(), origin, token, cookies);
        core.setFontsDir(fonts(app));
        File copy = new File(app.getFilesDir(), "kozo-offline");
        core.setStore(new SqliteLocalStore(copy));
        core.setReplicaRoot(copy);
        followNetwork(app, core);
        try {
            media = new MediaProxy(core);
            core.setMediaRoot(media.root());
        } catch (IOException e) {
            Log.w(TAG, "media reader: " + e);
        }
        // A video's bytes, read by the host itself where the program names the media reader's URL (NativeViews' Direct).
        NativeViews.setDirect(Bridge::readVideo);
        nativeInstall();
    }

    /** The network there or gone, as the system says it (the program finds out for itself besides). */
    private static void followNetwork(Context ctx, KozoCore core) {
        try {
            ConnectivityManager net = ctx.getSystemService(ConnectivityManager.class);
            net.registerDefaultNetworkCallback(new ConnectivityManager.NetworkCallback() {
                @Override public void onAvailable(Network n) {
                    core.host("online");
                }

                @Override public void onLost(Network n) {
                    core.host("offline");
                }
            });
        } catch (RuntimeException e) {
            Log.w(TAG, "network state: " + e);
        }
    }

    // --- called from native/kozo_bridge.c, on the program's thread -----------------------------------------

    static byte[] said(byte[] name) {
        KozoCore c = core;
        String s = c == null ? "" : c.said(new String(name, StandardCharsets.UTF_8));
        return s.getBytes(StandardCharsets.UTF_8);
    }

    static void tell(byte[] name, byte[] arg) {
        KozoCore c = core;
        if (c != null) c.tell(new String(name, StandardCharsets.UTF_8), new String(arg, StandardCharsets.UTF_8));
    }

    // --- from Android's side ------------------------------------------------------------------------------------

    private static final java.util.concurrent.ExecutorService flushPool =
            java.util.concurrent.Executors.newSingleThreadExecutor(r -> {
                Thread t = new Thread(r, "kozo-flush");
                t.setDaemon(true);
                return t;
            });

    static void flush() {
        KozoCore c = core;
        if (c != null) flushPool.execute(() -> c.flushAndDrain(1500));
    }

    static void drainStore() {
        KozoCore c = core;
        if (c != null) flushPool.execute(c::drainStore);
    }

    static void signedIn(List<String[]> cookies) {
        KozoCore c = core;
        if (c != null) c.signedIn(cookies);
    }

    static void invited(String server, String secret) {
        KozoCore c = core;
        if (c != null) c.invited(server, secret);
    }

    /** Copies the bundled fonts out of the APK once (a later build's fonts replace them): their folder, or "". */
    static String fonts(Context ctx) {
        File dir = new File(ctx.getFilesDir(), "fonts");
        String[] names = {"Inter.ttf", "SourceSerif4.ttf", "JetBrainsMono.ttf"};
        long version;
        try {
            version = ctx.getPackageManager().getPackageInfo(ctx.getPackageName(), 0).lastUpdateTime;
        } catch (Exception e) {
            version = 0;
        }
        File stamp = new File(dir, ".version");
        String want = String.valueOf(version);
        try {
            if (stamp.isFile() && want.equals(new String(java.nio.file.Files.readAllBytes(stamp.toPath()), StandardCharsets.UTF_8))) {
                return dir.getAbsolutePath();
            }
            if (!dir.isDirectory() && !dir.mkdirs()) return "";
            AssetManager am = ctx.getAssets();
            for (String n : names) {
                File tmp = new File(dir, n + ".tmp");
                try (InputStream in = am.open("fonts/" + n); OutputStream out = new FileOutputStream(tmp)) {
                    byte[] buf = new byte[64 * 1024];
                    for (int k; (k = in.read(buf)) > 0; ) out.write(buf, 0, k);
                }
                if (!tmp.renameTo(new File(dir, n))) throw new IOException("rename " + n);
            }
            try (OutputStream out = new FileOutputStream(stamp)) {
                out.write(want.getBytes(StandardCharsets.UTF_8));
            }
            return dir.getAbsolutePath();
        } catch (IOException e) {
            Log.w(TAG, "fonts: " + e);
            return "";
        }
    }

    private static final java.util.concurrent.ExecutorService videoPool = createVideoPool();

    private static java.util.concurrent.ExecutorService createVideoPool() {
        java.util.concurrent.ThreadPoolExecutor ex = new java.util.concurrent.ThreadPoolExecutor(
                16, 16, 30L, java.util.concurrent.TimeUnit.SECONDS,
                new java.util.concurrent.LinkedBlockingQueue<>(),
                r -> {
                    Thread t = new Thread(r, "kozo-video");
                    t.setDaemon(true);
                    return t;
                });
        ex.allowCoreThreadTimeOut(true);
        return ex;
    }

    /** NativeViews.Direct: {@code length} bytes from {@code offset} of the video at {@code how}, read on a thread. */
    static Runnable readVideo(String how, long offset, int length, NativeViews.Answers to) {
        MediaProxy proxy = media;
        if (!ServerUrl.allowsVideo(how, proxy == null ? "" : proxy.root())) return null;
        final boolean[] stopped = {false};
        final HttpURLConnection[] conn = {null};
        videoPool.execute(() -> {
            HttpURLConnection c = null;
            try {
                URL target = new URL(how);
                int status;
                for (int redirects = 0; ; redirects++) {
                    c = (HttpURLConnection) target.openConnection();
                    c.setInstanceFollowRedirects(false);
                    synchronized (conn) {
                        if (stopped[0]) return;
                        conn[0] = c;
                    }
                    c.setConnectTimeout(15_000);
                    c.setReadTimeout(60_000);
                    c.setRequestProperty("Range", "bytes=" + offset + "-" + (length > 0 ? offset + length - 1 : ""));
                    status = c.getResponseCode();
                    if (status != 301 && status != 302 && status != 303 && status != 307 && status != 308) break;
                    String location = c.getHeaderField("Location");
                    if (location == null || redirects == 19) break;
                    URL next = new URL(target, location);
                    if (!ServerUrl.allowsVideo(next.toString(), "")) break;
                    c.disconnect();
                    target = next;
                }
                double total = -1;
                String range = c.getHeaderField("Content-Range");
                if (range != null && range.contains("/")) {
                    try {
                        total = Double.parseDouble(range.substring(range.indexOf('/') + 1).trim());
                    } catch (NumberFormatException ignored) {
                        // "*": not known
                    }
                } else if (status == 200) {
                    total = c.getContentLengthLong();
                }
                if (status != 200 && status != 206) {
                    synchronized (conn) { if (stopped[0]) return; }
                    to.answer(new byte[0], -2, false);
                    return;
                }
                try (InputStream in = c.getInputStream()) {
                    if (status == 200 && offset > 0) {
                        long skipped = 0;
                        while (skipped < offset) {
                            long s = in.skip(offset - skipped);
                            if (s > 0) {
                                skipped += s;
                            } else {
                                if (in.read() < 0) break;
                                skipped++;
                            }
                        }
                    }
                    byte[] buf = new byte[256 * 1024];
                    long left = length > 0 ? length : Long.MAX_VALUE;
                    while (left > 0) {
                        synchronized (conn) { if (stopped[0]) return; }
                        int n = in.read(buf, 0, (int) Math.min(buf.length, left));
                        if (n <= 0) break;
                        left -= n;
                        byte[] piece = java.util.Arrays.copyOf(buf, n);
                        synchronized (conn) { if (stopped[0]) return; }
                        to.answer(piece, total, true);
                    }
                }
                synchronized (conn) { if (stopped[0]) return; }
                to.answer(new byte[0], total, false);
            } catch (IOException e) {
                synchronized (conn) { if (stopped[0]) return; }
                to.answer(new byte[0], -2, false);
            } finally {
                if (c != null) c.disconnect();
            }
        });
        return () -> {
            synchronized (conn) {
                stopped[0] = true;
                if (conn[0] != null) conn[0].disconnect();
            }
        };
    }

    /** Starts one of the app's own screens over Kozo's (on the main thread; from the app where none is in front). */
    static void start(Intent i) {
        dev.invar.Host.mainHandler().post(() -> {
            android.app.Activity a = dev.invar.Host.activity();
            if (a != null && !a.isFinishing()) {
                a.startActivity(i);
            } else {
                app.startActivity(i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            }
        });
    }

    /** Android's side of {@link KozoCore.Platform}. */
    static final class Platform implements KozoCore.Platform {
        @Override public void wake() {
            KozoHost.requestFrame();
        }

        @Override public void keepOrigin(String origin) {
            app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("origin", origin).apply();
        }

        @Override public void keepToken(String token) {
            String sealed = Secrets.seal(app, token);
            if (sealed == null) return;
            app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("token", sealed).apply();
        }

        @Override public void keepCookies(String saved) {
            String sealed = Secrets.seal(app, saved);
            if (sealed == null) return;
            app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("cookies", sealed).apply();
        }

        @Override public void pick(String workspace) {
            start(new Intent(app, PickActivity.class).putExtra(PickActivity.WORKSPACE, workspace));
        }

        @Override public void pickImport(String workspace) {
            start(new Intent(app, PickActivity.class)
                    .putExtra(PickActivity.IMPORT_ONLY, true)
                    .putExtra(PickActivity.WORKSPACE, workspace));
        }

        @Override public void save(String name, String type, byte[] data, Consumer<Boolean> done) {
            SaveActivity.start(app, name, type, data, done);
        }

        @Override public void saveFile(String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
            SaveActivity.start(app, name, type, source, done);
        }

        @Override public void clearClipboardImages() {
            ClipboardImageProvider.clear(flushPool);
        }

        @Override public void copyImage(String name, String type, KozoCore.Source source, Consumer<Boolean> done) {
            ClipboardImageProvider.copy(app, name, type, source, done);
        }

        @Override public void openLogin(String url) {
            start(new Intent(app, LoginActivity.class).putExtra(LoginActivity.URL, url));
        }
    }
}
