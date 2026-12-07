package surf.afk.kozo.net;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * The device's store (kozo_core's local.pion has the protocol and what is in the records), as kozo.js keeps it in
 * IndexedDB: the documents as they are here, unsent words among them, in files of the app's own folder, a folder for
 * each person ({@code <origin>/<user>}, hashed), a file for each document. A file is written beside its place, forced
 * to the disk and moved over it in one step, so one in its place is always whole, whatever happens to the app or the
 * power; of one left beside it, whole and newer (the app ended between the two), the words are taken, a half one is
 * let go of. Best effort: what cannot be kept is answered {@code ok: false}, never thrown. Called on one thread.
 */
public class LocalStore {
    /** The most documents kept that the server has anyway. */
    static final int CLEAN_MOST = 500;

    private final File root;
    /** The last {@code seq} given, by person. */
    private final Map<String, Long> seqs = new HashMap<>();
    /** The documents written since the app started: no one else writes here. */
    private final Set<String> mine = new HashSet<>();

    /** {@code root} null: nothing is kept, and every question is answered so. */
    public LocalStore(File root) {
        this.root = root;
    }

    /** A document's file: what it is on the first line, its texts on the second. */
    private static final class Rec {
        String key = "";
        long seq;
        boolean dirty;
        long updated;
        String head = "";
        String body = "";

        String json(boolean whole) {
            return Json.object("key", key, "seq", seq, "dirty", dirty, "updated", updated, "head", head, "body", whole ? body : "");
        }

        byte[] bytes() {
            return (Json.object("key", key, "seq", seq, "dirty", dirty, "updated", updated, "head", head) + "\n" + Json.quote(body) + "\n")
                    .getBytes(StandardCharsets.UTF_8);
        }

        static Rec of(Object v) {
            Rec r = new Rec();
            r.key = Json.str(v, "key");
            r.seq = Json.num(v, "seq", 0);
            r.dirty = Json.bool(v, "dirty");
            r.updated = Json.num(v, "updated", 0);
            r.head = Json.str(v, "head");
            r.body = Json.str(v, "body");
            return r;
        }
    }

    /** The answer to {@code arg} ({@code kozo.store}), as JSON. */
    public String answer(String arg) {
        long id = 0;
        try {
            Object c = Json.parse(arg);
            id = Json.num(c, "id", 0);
            if (root == null) return Json.object("store", id, "ok", false, "error", "no store");
            return run(id, c);
        } catch (IOException | RuntimeException e) {
            return Json.object("store", id, "ok", false, "error", String.valueOf(e));
        }
    }

    private String run(long id, Object c) throws IOException {
        String key = Json.str(c, "key");
        String owner = Json.str(c, "owner");
        switch (Json.str(c, "op")) {
            case "session": {
                File f = new File(new File(root, "session"), name(key));
                return Json.object("store", id, "ok", true, "value", f.isFile() ? read(f) : "");
            }
            case "keep_session": {
                File f = new File(new File(root, "session"), name(key));
                String value = Json.str(c, "value");
                if (value.isEmpty()) delete(f);
                else write(f, value.getBytes(StandardCharsets.UTF_8));
                return Json.object("store", id, "ok", true);
            }
            case "keep_folder": {
                String value = Json.object("key", key, "value", Json.str(c, "value"));
                write(new File(folders(ownerOf(key)), name(key)), value.getBytes(StandardCharsets.UTF_8));
                return Json.object("store", id, "ok", true);
            }
            case "open": return open(id, owner);
            case "get": {
                Rec r = record(key, true);
                return Json.object("store", id, "ok", true, "doc", r == null ? null : new Json.Raw(r.json(true)));
            }
            case "commit": {
                List<Rec> puts = new ArrayList<>();
                for (Object p : list(c, "put")) puts.add(Rec.of(p));
                return commit(id, puts, list(c, "del"));
            }
            case "forget": {
                for (File f : files(docs(owner))) {
                    Rec r = head(f);
                    if (r != null && !r.dirty) delete(f);
                }
                for (File f : files(folders(owner))) delete(f);
                return Json.object("store", id, "ok", true);
            }
            default: throw new IOException("no such operation");
        }
    }

    private String open(long id, String owner) {
        recover(docs(owner));
        List<String> found = new ArrayList<>();
        List<Rec> clean = new ArrayList<>();
        for (File f : files(docs(owner))) {
            Rec r = head(f);
            if (r == null || !ownerOf(r.key).equals(owner) || !f.getName().equals(name(r.key))) continue;
            if (r.dirty) {
                r = whole(f);
                if (r == null) continue;
            } else {
                clean.add(r);
            }
            found.add(r.json(r.dirty));
        }
        trim(clean, CLEAN_MOST);
        List<String> folders = new ArrayList<>();
        for (File f : files(folders(owner))) {
            try {
                String v = read(f);
                Json.parse(v);
                folders.add(v);
            } catch (IOException | RuntimeException e) {
                // one listing less
            }
        }
        return Json.object("store", id, "ok", true, "docs", new Json.Raw("[" + String.join(",", found) + "]"),
                "folders", new Json.Raw("[" + String.join(",", folders) + "]"));
    }

    private String commit(long id, List<Rec> puts, List<?> dels) throws IOException {
        List<String> clash = new ArrayList<>();
        for (Rec p : puts) {
            Rec r = mine.contains(p.key) ? null : record(p.key, true);
            if (r != null && r.dirty && r.seq != p.seq) clash.add(r.json(true));
        }
        if (!clash.isEmpty()) {
            return Json.object("store", id, "ok", false, "clash", new Json.Raw("[" + String.join(",", clash) + "]"));
        }
        // Each file is whole or as it was. They are written in the order given and only then let go of: the app ended
        // in between leaves words twice, never nowhere.
        List<Long> given = new ArrayList<>();
        for (Rec p : puts) {
            p.seq = next(ownerOf(p.key));
            File f = new File(docs(ownerOf(p.key)), name(p.key));
            try {
                write(f, p.bytes());
            } catch (IOException e) {
                // No room: what the server has anyway makes some.
                if (!makeRoom()) throw e;
                write(f, p.bytes());
            }
            mine.add(p.key);
            given.add(p.seq);
        }
        for (Object d : dels) {
            String key = Json.str(d, "key");
            Rec r = record(key, false);
            if (r != null && (!r.dirty || mine.contains(key) || r.seq == Json.num(d, "seq", 0))) {
                delete(new File(docs(ownerOf(key)), name(key)));
            }
        }
        return Json.object("store", id, "ok", true, "seqs", new Json.Raw(given.toString()));
    }

    /** Lets go of every document the server has anyway: false when there was none. */
    private boolean makeRoom() {
        boolean any = false;
        File[] people = root.listFiles(File::isDirectory);
        if (people == null) return false;
        for (File p : people) {
            List<Rec> clean = new ArrayList<>();
            for (File f : files(new File(p, "docs"))) {
                Rec r = head(f);
                if (r != null && !r.dirty) clean.add(r);
            }
            any |= !clean.isEmpty();
            trim(clean, 0);
        }
        return any;
    }

    private void trim(List<Rec> clean, int most) {
        if (clean.size() <= most) return;
        clean.sort((a, b) -> Long.compare(b.updated, a.updated));
        for (Rec r : clean.subList(most, clean.size())) delete(new File(docs(ownerOf(r.key)), name(r.key)));
    }

    private long next(String owner) {
        Long last = seqs.get(owner);
        if (last == null) {
            long most = 0;
            for (File f : files(docs(owner))) {
                Rec r = head(f);
                if (r != null) most = Math.max(most, r.seq);
            }
            last = most;
        }
        seqs.put(owner, last + 1);
        return last + 1;
    }

    // --- files ----------------------------------------------------------------------------------------------------

    /** The {@code <origin>/<user>} a key starts with. */
    static String ownerOf(String key) {
        int a = key.indexOf('/');
        int b = a < 0 ? -1 : key.indexOf('/', a + 1);
        return b < 0 ? key : key.substring(0, b);
    }

    private File docs(String owner) {
        return new File(new File(root, name(owner)), "docs");
    }

    private File folders(String owner) {
        return new File(new File(root, name(owner)), "folders");
    }

    /** A file name for a key: no path of a document's is ever a path here. */
    static String name(String key) {
        try {
            StringBuilder b = new StringBuilder();
            for (byte x : MessageDigest.getInstance("SHA-256").digest(key.getBytes(StandardCharsets.UTF_8))) b.append(String.format("%02x", x));
            return b.toString();
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    private static List<?> list(Object c, String key) {
        Object v = c instanceof Map ? ((Map<?, ?>) c).get(key) : null;
        return v instanceof List ? (List<?>) v : Collections.emptyList();
    }

    private static List<File> files(File dir) {
        List<File> out = new ArrayList<>();
        File[] all = dir.listFiles((d, n) -> !n.contains("."));
        if (all != null) Collections.addAll(out, all);
        return out;
    }

    private static String read(File f) throws IOException {
        return new String(Files.readAllBytes(f.toPath()), StandardCharsets.UTF_8);
    }

    private Rec record(String key, boolean whole) {
        File f = new File(docs(ownerOf(key)), name(key));
        if (!f.isFile()) return null;
        return whole ? whole(f) : head(f);
    }

    private static Rec head(File f) {
        try (BufferedReader r = new BufferedReader(new InputStreamReader(new FileInputStream(f), StandardCharsets.UTF_8))) {
            String line = r.readLine();
            return line == null ? null : Rec.of(Json.parse(line));
        } catch (IOException | RuntimeException e) {
            return null;
        }
    }

    /** The record, or null where the file is not a whole one. */
    private static Rec whole(File f) {
        try {
            String s = read(f);
            int nl = s.indexOf('\n');
            if (nl < 0 || !s.endsWith("\n") || s.length() == nl + 1) return null;
            Rec r = Rec.of(Json.parse(s.substring(0, nl)));
            Object body = Json.parse(s.substring(nl + 1));
            if (!(body instanceof String) || r.key.isEmpty()) return null;
            r.body = (String) body;
            return r;
        } catch (IOException | RuntimeException e) {
            return null;
        }
    }

    /** What a write that did not end left beside its place. */
    private static void recover(File dir) {
        File[] left = dir.listFiles((d, n) -> n.endsWith(".tmp"));
        if (left == null) return;
        for (File t : left) {
            File f = new File(dir, t.getName().substring(0, t.getName().length() - 4));
            Rec r = whole(t);
            Rec there = f.isFile() ? head(f) : null;
            if (r != null && name(r.key).equals(f.getName()) && (there == null || there.seq < r.seq)) {
                try {
                    Files.move(t.toPath(), f.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
                    continue;
                } catch (IOException e) {
                    // left for the next start
                    continue;
                }
            }
            t.delete();
        }
    }

    /** Puts {@code data} at {@code f}: whole, or not at all. */
    void write(File f, byte[] data) throws IOException {
        File dir = f.getParentFile();
        if (!dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) throw new IOException("no folder " + dir);
        File tmp = new File(dir, f.getName() + ".tmp");
        try {
            try (FileOutputStream out = new FileOutputStream(tmp)) {
                out.write(data);
                out.getFD().sync();
            }
            Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
        } catch (IOException e) {
            tmp.delete();
            throw e;
        }
        // The move too, where the system lets a folder be forced.
        try (FileChannel c = FileChannel.open(dir.toPath(), StandardOpenOption.READ)) {
            c.force(true);
        } catch (IOException e) {
            // it is there as soon as the system writes it
        }
    }

    private static void delete(File f) {
        f.delete();
    }
}
