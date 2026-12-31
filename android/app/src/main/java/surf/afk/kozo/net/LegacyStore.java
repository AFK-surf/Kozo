package surf.afk.kozo.net;

import java.io.File;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** Read-only access to v1. The SQLite adapter imports a whole account inside one transaction. */
public final class LegacyStore {
    private final File root;

    public LegacyStore(File root) {
        this.root = root;
    }

    @FunctionalInterface
    public interface Document {
        void accept(String key, long seq, boolean dirty, long updated, String head, String body) throws IOException;
    }

    @FunctionalInterface
    public interface Folder {
        void accept(String key, String value) throws IOException;
    }

    public String session(String key) throws IOException {
        File file = new File(new File(root, "session"), name(key));
        return file.isFile() ? read(file) : "";
    }

    /** The complete newer temporary write is imported. Both original files stay in place. */
    public void readOwner(String owner, Document documents, Folder listings) throws IOException {
        File account = new File(root, name(owner));
        File docs = new File(account, "docs");
        Set<String> names = new HashSet<>();
        for (File file : files(docs)) {
            String n = file.getName();
            if (n.matches("[0-9a-f]{64}(\\.tmp)?")) names.add(n.substring(0, 64));
        }
        for (String name : names) {
            IOException stableError = null;
            Object[] stable = null;
            try {
                stable = record(new File(docs, name), false);
            } catch (IOException e) {
                stableError = e;
            }
            Object[] temp = record(new File(docs, name + ".tmp"), true);
            if (stableError != null && temp == null) throw stableError;
            Object[] chosen = temp != null && seq(temp) > seq(stable) ? temp : stable;
            if (chosen == null) continue;
            Object row = chosen[0];
            String key = Json.str(row, "key");
            if (!ownerOf(key).equals(owner) || !name(key).equals(name)) throw new IOException("invalid v1 document " + name);
            documents.accept(key, seq(chosen), Json.bool(row, "dirty"), Json.num(row, "updated", 0),
                    Json.str(row, "head"), (String) chosen[1]);
        }
        for (File file : files(new File(account, "folders"))) {
            if (!file.getName().matches("[0-9a-f]{64}")) continue;
            Object row = Json.parse(read(file));
            String key = Json.str(row, "key");
            if (!ownerOf(key).equals(owner) || !name(key).equals(file.getName())) throw new IOException("invalid v1 folder");
            listings.accept(key, Json.str(row, "value"));
        }
    }

    private static long seq(Object[] row) {
        return row == null ? -1 : Json.num(row[0], "seq", 0);
    }

    private static Object[] record(File file, boolean temporary) throws IOException {
        if (!file.exists()) return null;
        try {
            String text = read(file);
            int newline = text.indexOf('\n');
            if (newline < 0 || !text.endsWith("\n")) throw new IllegalArgumentException("truncated");
            Object head = Json.parse(text.substring(0, newline));
            Object body = Json.parse(text.substring(newline + 1));
            if (!(head instanceof Map) || !(body instanceof String)) throw new IllegalArgumentException("invalid record");
            return new Object[]{head, body};
        } catch (IllegalArgumentException | java.nio.charset.CharacterCodingException e) {
            if (temporary) return null;
            throw new IOException("corrupt v1 document " + file.getName(), e);
        }
    }

    private static File[] files(File directory) throws IOException {
        if (!directory.exists()) return new File[0];
        File[] files = directory.listFiles();
        if (files == null) throw new IOException("unreadable v1 directory");
        return files;
    }

    private static String read(File file) throws IOException {
        return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(Files.readAllBytes(file.toPath()))).toString();
    }

    public static String ownerOf(String key) {
        int first = key.indexOf('/');
        int second = first < 0 ? -1 : key.indexOf('/', first + 1);
        return second < 0 ? key : key.substring(0, second);
    }

    public static String name(String key) {
        try {
            return hex(MessageDigest.getInstance("SHA-256").digest(key.getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    static String hex(byte[] bytes) {
        StringBuilder out = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) out.append(Character.forDigit((b >> 4) & 15, 16)).append(Character.forDigit(b & 15, 16));
        return out.toString();
    }
}
