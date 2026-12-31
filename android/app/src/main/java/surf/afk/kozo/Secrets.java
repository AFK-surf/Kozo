package surf.afk.kozo;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import android.util.Log;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/**
 * The API token and the session's cookies as the app keeps them: sealed with AES-GCM under a key of the device's
 * Android Keystore (never leaves it, not in backups), in the app's private preferences. Something that cannot be
 * opened (a restored backup, a key gone) is nothing: the person signs in again.
 */
final class Secrets {
    private static final String KEY = "kozo-secrets";

    private Secrets() {}

    /** Returns "" for empty plaintext, or null when KeyStore encryption fails (callers must not clobber stored secrets). */
    static String seal(Context ctx, String plain) {
        if (plain == null || plain.isEmpty()) return "";
        for (int attempt = 0; attempt < 2; attempt++) {
            try {
                Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
                c.init(Cipher.ENCRYPT_MODE, key(attempt > 0));
                byte[] iv = c.getIV();
                byte[] sealed = c.doFinal(plain.getBytes(StandardCharsets.UTF_8));
                ByteBuffer b = ByteBuffer.allocate(1 + iv.length + sealed.length);
                b.put((byte) iv.length).put(iv).put(sealed);
                return Base64.encodeToString(b.array(), Base64.NO_WRAP);
            } catch (Exception e) {
                if (attempt == 0 && keyBroken(e)) continue;
                Log.w("kozo", "seal: " + e);
                return null;
            }
        }
        return null;
    }

    static String read(Context ctx, String sealed) {
        if (sealed == null || sealed.isEmpty()) return "";
        try {
            byte[] all = Base64.decode(sealed, Base64.NO_WRAP);
            if (all.length < 2) return "";
            int n = all[0] & 0xFF;
            if (n == 0 || 1 + n >= all.length) return "";
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, key(false), new GCMParameterSpec(128, all, 1, n));
            return new String(c.doFinal(all, 1 + n, all.length - 1 - n), StandardCharsets.UTF_8);
        } catch (Exception e) {
            Log.w("kozo", "read: " + e);
            return "";
        }
    }

    private static boolean keyBroken(Exception e) {
        return e instanceof android.security.keystore.KeyPermanentlyInvalidatedException;
    }

    private static synchronized SecretKey key(boolean regenerate) throws Exception {
        KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
        ks.load(null);
        if (regenerate) {
            try { ks.deleteEntry(KEY); } catch (Exception ignored) {}
        } else {
            // Never delete an existing key on the read path: transient keystore busy errors must remain recoverable.
            KeyStore.Entry e = ks.getEntry(KEY, null);
            if (e instanceof KeyStore.SecretKeyEntry) return ((KeyStore.SecretKeyEntry) e).getSecretKey();
        }
        KeyGenerator g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        g.init(new KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build());
        return g.generateKey();
    }
}
