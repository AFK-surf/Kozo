package surf.afk.kozo;

import android.app.Activity;
import android.graphics.Bitmap;
import android.net.Uri;
import android.os.Bundle;
import android.webkit.CookieManager;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The server's own sign-in (`GET /auth/{provider}`, e.g. GitHub's OAuth) in a login screen, for the session cookies
 * it ends with: Kozo's server sets {@code kozo_access} and {@code kozo_refresh} on its callback and sends the browser
 * back to {@code return_to}, the app's page ({@code /?kozo_app=signed_in}), which this screen never loads: it takes
 * the cookies into the app's own jar, forgets them here, and closes. Only the sign-in runs in a web view; Kozo itself
 * is drawn natively. Back leaves it, signed out as before.
 */
public final class LoginActivity extends Activity {
    static final String URL = "url";
    private WebView web;
    private String origin;
    private boolean done;

    @Override
    protected void onCreate(Bundle saved) {
        super.onCreate(saved);
        String url = getIntent().getStringExtra(URL);
        Uri u = url == null ? null : Uri.parse(url);
        if (u == null || u.getScheme() == null || u.getAuthority() == null) {
            finish();
            return;
        }
        origin = u.getScheme() + "://" + u.getAuthority();
        web = new WebView(this);
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(false);
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return back(request.getUrl());
            }

            @Override
            public void onPageStarted(WebView view, String page, Bitmap favicon) {
                if (back(Uri.parse(page))) view.stopLoading();
            }
        });
        setContentView(web);
        CookieManager.getInstance().removeAllCookies(ignored -> {
            if (!isFinishing() && !isDestroyed() && web != null) web.loadUrl(url);
        });
    }

    /** The app's page on its server after the sign-in: the session taken, and this screen closed (true). */
    private boolean back(Uri u) {
        if (done || u == null || u.getScheme() == null || u.getAuthority() == null) return false;
        if (!origin.equals(u.getScheme() + "://" + u.getAuthority())) return false;
        String path = u.getPath();
        if (!(path == null || path.isEmpty() || path.equals("/")) || !"signed_in".equals(u.getQueryParameter("kozo_app"))) {
            return false;
        }
        done = true;
        CookieManager jar = CookieManager.getInstance();
        Map<String, String> atRoot = pairs(jar.getCookie(origin + "/"));
        Map<String, String> atAuth = pairs(jar.getCookie(origin + "/auth/refresh"));
        List<String[]> cookies = new ArrayList<>();
        for (Map.Entry<String, String> c : atAuth.entrySet()) {
            // what /auth alone is sent is the refresh token's (Path=/auth); the rest is the whole site's
            cookies.add(new String[] {c.getKey(), c.getValue(), atRoot.containsKey(c.getKey()) ? "/" : "/auth"});
        }
        for (Map.Entry<String, String> c : atRoot.entrySet()) {
            if (!atAuth.containsKey(c.getKey())) cookies.add(new String[] {c.getKey(), c.getValue(), "/"});
        }
        jar.removeAllCookies(ignored -> jar.flush());
        if (!cookies.isEmpty()) Bridge.signedIn(cookies);
        finish();
        return true;
    }

    static Map<String, String> pairs(String header) {
        Map<String, String> m = new LinkedHashMap<>();
        if (header == null) return m;
        for (String kv : header.split(";\\s*")) {
            int eq = kv.indexOf('=');
            if (eq > 0) m.put(kv.substring(0, eq).trim(), kv.substring(eq + 1).trim());
        }
        return m;
    }

    @Override
    public void onBackPressed() {
        if (web != null && web.canGoBack()) web.goBack();
        else super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        if (web != null) web.destroy();
        super.onDestroy();
    }
}
