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

    static String seal(Context ctx, String plain) {
        if (plain == null || plain.isEmpty()) return "";
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, key());
            byte[] iv = c.getIV();
            byte[] sealed = c.doFinal(plain.getBytes(StandardCharsets.UTF_8));
            ByteBuffer b = ByteBuffer.allocate(1 + iv.length + sealed.length);
            b.put((byte) iv.length).put(iv).put(sealed);
            return Base64.encodeToString(b.array(), Base64.NO_WRAP);
        } catch (Exception e) {
            Log.w("kozo", "seal: " + e);
            return "";
        }
    }

    static String read(Context ctx, String sealed) {
        if (sealed == null || sealed.isEmpty()) return "";
        try {
            byte[] all = Base64.decode(sealed, Base64.NO_WRAP);
            int n = all[0];
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, all, 1, n));
            return new String(c.doFinal(all, 1 + n, all.length - 1 - n), StandardCharsets.UTF_8);
        } catch (Exception e) {
            Log.w("kozo", "read: " + e);
            return "";
        }
    }

    private static SecretKey key() throws Exception {
        KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
        ks.load(null);
        KeyStore.Entry e = ks.getEntry(KEY, null);
        if (e instanceof KeyStore.SecretKeyEntry) return ((KeyStore.SecretKeyEntry) e).getSecretKey();
        KeyGenerator g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        g.init(new KeyGenParameterSpec.Builder(KEY, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build());
        return g.generateKey();
    }
}
