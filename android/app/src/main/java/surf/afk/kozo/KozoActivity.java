package surf.afk.kozo;

import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;

import surf.afk.kozo.net.ServerUrl;

/**
 * Kozo's one screen: Invar's native GPU host (dev.invar.MainActivity: EGL/GLES3, input, the system's back) running
 * the same program as the web's, with Kozo's bridge in place before it starts, and the invite links it is opened with
 * ({@code kozo://invite?server=…&invite=…}, or a server's {@code https://…/?invite=…} shared to it).
 */
public final class KozoActivity extends dev.invar.MainActivity {
    @Override
    protected void onCreate(Bundle saved) {
        Bridge.init(this);
        super.onCreate(saved);
        if (saved == null) take(getIntent());
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        take(intent);
    }

    @Override
    protected void onPause() {
        // Invar still draws between onPause and onStop, so trigger flush while frames can still poll kozo.answers.
        Bridge.flush();
        super.onPause();
    }

    @Override
    protected void onStop() {
        // Invar pauses rendering in super.onStop(); only drain already-queued store writes without waiting for a new frame.
        Bridge.drainStore();
        super.onStop();
    }

    private static void take(Intent intent) {
        if (intent == null) return;
        String link = null;
        Uri data = intent.getData();
        if (Intent.ACTION_VIEW.equals(intent.getAction()) && data != null) link = data.toString();
        if (Intent.ACTION_SEND.equals(intent.getAction())) link = intent.getStringExtra(Intent.EXTRA_TEXT);
        if (link == null) return;
        // a link among other words (a message shared whole): its first http(s) or kozo:// word
        for (String word : link.split("\\s+")) {
            String[] invite = ServerUrl.invite(word);
            if (invite != null) {
                Bridge.invited(invite[0], invite[1]);
                return;
            }
        }
    }
}
