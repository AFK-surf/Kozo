package surf.afk.kozo.net;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FilterInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Locale;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;

/** Streams picked and remote originals into the private account partition. */
final class ReplicaFiles {
    private static final String CURSOR = "(\\?epoch=[A-Za-z0-9_-]+&seq=[0-9]{1,19}&commit_id=[A-Za-z0-9_-]+)?";
    static final String MEDIA = "_kozo_local_media/";
    static final int PART_BYTES = 1024 * 1024;
    private final File root;
    final Object originalPublication = new Object();
    private final KozoClient client;
    private final ReplicaAccess access;
    private final ReplicaArchive archives = new ReplicaArchive(this);
    private final Map<String, Pick> picks = new ConcurrentHashMap<>();
    private final Map<String, Handle> handles = new ConcurrentHashMap<>();
    private volatile String mediaRoot = "";

    ReplicaFiles(File root, KozoClient client, ReplicaAccess access) {
        this.root = root;
        this.client = client;
        this.access = access;
    }

    static final class Scope {
        final String owner, ws, generation;

        Scope(Object q) {
            owner = Json.str(q, "owner");
            ws = Json.str(q, "ws");
            generation = Json.str(q, "generation");
        }

        boolean matches(Scope that) {
            return owner.equals(that.owner) && ws.equals(that.ws) && generation.equals(that.generation);
        }
    }

    record Pick(Scope scope, String kind, String name, String type, boolean restore, KozoCore.Source source) {}
    record Handle(Scope scope, File file, String mime) {}

    private final String mediaSalt = UUID.randomUUID().toString();

    void setMediaRoot(String value) {
        mediaRoot = value;
    }

    String picked(String context, String kind, String name, String type, KozoCore.Source source) {
        Object q = Json.parse(context);
        Scope scope = new Scope(q);
        if (!allows(scope)) return "";
        String key = "picker:" + UUID.randomUUID();
        putPick(key, new Pick(scope, kind, name, type, Json.bool(q, "restore"), source));
        return pickEvent(q, scope, name, "kind", kind, "source", key, "size", source.length(), "mime", type);
    }

    String pickerFailure(String context, String name) {
        Object q = Json.parse(context);
        Scope scope = new Scope(q);
        return allows(scope) ? pickEvent(q, scope, name, "error", "unreadable") : "";
    }

    private static String pickEvent(Object q, Scope scope, String name, Object... extra) {
        Object[] base = {"name", name, "owner", scope.owner, "ws", scope.ws, "generation", scope.generation,
                "uid", Json.num(q, "uid", 0), "restore", Json.bool(q, "restore"), "object_id", Json.str(q, "object_id"),
                "object_generation", Json.num(q, "object_generation", 0), "target_path", Json.str(q, "target_path")};
        Object[] fields = java.util.Arrays.copyOf(base, base.length + extra.length);
        System.arraycopy(extra, 0, fields, base.length, extra.length);
        return Json.object("host", "picked", "value", Json.object(fields));
    }

    void consumed(Object q, Pick pick) {
        if (picks.remove(Json.str(q, "source"), pick)) pick.source().finished();
    }

    void discardLockedPicks() {
        picks.forEach((key, pick) -> {
            if (!allows(pick.scope) && picks.remove(key, pick)) pick.source().finished();
        });
    }

    private void putPick(String key, Pick pick) {
        discardLockedPicks();
        picks.put(key, pick);
    }

    Handle media(String key) {
        Handle h = handles.get(key);
        if (h != null && valid(h)) return h;
        handles.remove(key);
        return null;
    }

    boolean valid(Handle h) {
        return allows(h.scope);
    }

    private boolean allows(Scope scope) {
        return !scope.ws.isEmpty() && access.allows(scope.owner, scope.ws, scope.generation);
    }

    void require(Scope scope) throws IOException {
        if (!allows(scope)) throw new IOException("locked");
    }

    String answer(Object q, LocalStore store) {
        Scope scope = new Scope(q);
        try {
            String op = Json.str(q, "op");
            switch (op) {
                case "uuid": {
                    long count = Json.num(q, "count", 1);
                    if (count < 0 || count > 1024) throw new IOException("invalid count");
                    StringBuilder ids = new StringBuilder("[");
                    for (int i = 0; i < count; i++) {
                        if (i > 0) ids.append(',');
                        ids.append(Json.quote(UUID.randomUUID().toString()));
                    }
                    return success(q, "ids", new Json.Raw(ids.append(']').toString()));
                }
                case "sha256": {
                    Object items = q instanceof Map ? ((Map<?, ?>) q).get("items") : null;
                    if (items == null) return success(q, "sha256", LegacyStore.name(Json.str(q, "text")));
                    if (!(items instanceof java.util.List)) throw new IOException("invalid_digest_page");
                    require(scope);
                    for (Object item : (java.util.List<?>) items) {
                        if (!(item instanceof Map) || !(((Map<?, ?>) item).get("text") instanceof String)) {
                            throw new IOException("invalid_digest_page");
                        }
                        byte[] bytes = Json.str(item, "text").getBytes(StandardCharsets.UTF_8);
                        if (bytes.length != Json.num(item, "size", -1) ||
                                !LegacyStore.hex(digest().digest(bytes)).equals(Json.str(item, "sha256"))) {
                            throw new IOException("hash_mismatch");
                        }
                    }
                    require(scope);
                    return success(q);
                }
                case "storage": {
                    if (!scope.ws.isEmpty() || !access.allows(scope.owner, "", scope.generation)) {
                        throw new IOException("locked");
                    }
                    File volume = root.exists() ? root : root.getParentFile();
                    if (volume == null || !volume.exists()) {
                        return success(q, "usage", 0, "quota", 0, "persisted", true, "shell_ready", true);
                    }
                    long available = volume.getUsableSpace();
                    return success(q, "usage", 0, "quota", available, "available_bytes", available,
                            "persisted", true, "shell_ready", true);
                }
                default:
                    require(scope);
            }
            switch (op) {
                case "asset_stage":
                    return stage(q, scope);
                case "asset_open": {
                    File file = original(scope, hash(q, "hash"), ext(q, "ext"));
                    if (!file.isFile()) throw new IOException("missing_original");
                    if (mediaRoot.isEmpty()) throw new IOException("media_unavailable");
                    handles.values().removeIf(h -> !valid(h));
                    String key = LegacyStore.name(mediaSalt + "\0" + scope.generation + "\0" + file.getPath());
                    handles.putIfAbsent(key, new Handle(scope, file, mime(file.getName())));
                    return success(q, "url", mediaRoot + "/" + MEDIA + key);
                }
                case "asset_send":
                    return send(q, scope);
                case "body_fetch": {
                    String url = Json.str(q, "url");
                    String hash = hash(q, "sha256");
                    if (!url.matches(serverRoot(q) + "/sync/content/[A-Za-z0-9_-]+/" + hash + CURSOR)) {
                        throw new IOException("invalid content URL");
                    }
                    try (KozoClient.Stream response = client.open(url, ReplicaAccess.expectedUser(scope.owner), KozoClient.READ_TIMEOUT_MS)) {
                        if (response.status != 200 || response.in == null) throw new IOException("http_" + response.status);
                        return success(q, "text", text(scope, response.in, Json.num(q, "size", -1), hash));
                    }
                }
                case "zip_stage":
                    return archives.stage(q, scope, workspaceVersion(store, scope));
                case "zip_page":
                    return archives.page(q, scope);
                case "zip_begin":
                    return Json.bool(q, "records") ? archives.beginRecords(q, scope, workspaceVersion(store, scope)) : archives.begin(q, scope);
                case "zip_add":
                    return archives.add(q, scope);
                case "zip_discard": {
                    Object receipt = Json.parse(store.answer(Json.object("op", "workspace_version", "owner", scope.owner,
                            "ws", scope.ws, "manifest", Json.str(q, "manifest"))));
                    if (!Json.bool(receipt, "ok")) throw new IOException(Json.str(receipt, "error"));
                    return Json.bool(receipt, "archive_committed") ? success(q) : archives.discard(q, scope);
                }
                case "text_read": {
                    Pick pick = pick(q, scope, "markdown");
                    try (InputStream in = pick.source.open()) {
                        String decoded = text(scope, in, pick.source.length(), "");
                        consumed(q, pick);
                        return success(q, "text", decoded);
                    }
                }
                default:
                    throw new IOException("unknown file operation");
            }
        } catch (IOException | RuntimeException e) {
            return failure(q, e);
        }
    }

    private String stage(Object q, Scope scope) throws IOException {
        Object remote = q instanceof Map ? ((Map<?, ?>) q).get("remote") : null;
        if (remote != null) {
            String hash = hash(remote, "sha256");
            String ext = ext(remote, "ext");
            String url = Json.str(remote, "url");
            if (!url.matches(serverRoot(q) + "/assets/" + hash + "\\." + ext + CURSOR)) throw new IOException("invalid asset URL");
            long size = Json.num(remote, "size", -1);
            if (size < 0) throw new IOException("invalid asset size");
            try (KozoClient.Stream response = client.open(url, ReplicaAccess.expectedUser(scope.owner), KozoClient.READ_TIMEOUT_MS)) {
                if (response.status != 200 || response.in == null) throw new IOException("http_" + response.status);
                File file = copy(scope, response.in, size, hash, ext);
                return success(q, "asset", metadata(file, mime(file.getName())));
            }
        }
        Pick pick = pick(q, scope, "asset");
        int dot = pick.name.lastIndexOf('.');
        String ext = dot < 0 ? "" : pick.name.substring(dot + 1).toLowerCase(Locale.ROOT);
        if (!ext.matches("[a-z0-9]{1,10}")) throw new IOException("invalid asset extension");
        try (InputStream in = pick.source.open()) {
            File file = copy(scope, in, pick.source.length(), "", ext);
            consumed(q, pick);
            return success(q, "asset", metadata(file, pick.type == null || pick.type.isEmpty() ? mime(file.getName()) : pick.type));
        }
    }

    private static long workspaceVersion(LocalStore store, Scope scope) throws IOException {
        Object reply = Json.parse(store.answer(Json.object("op", "workspace_version", "owner", scope.owner, "ws", scope.ws)));
        if (!Json.bool(reply, "ok")) throw new IOException(Json.str(reply, "error"));
        long version = Json.num(reply, "workspace_version", -1);
        if (version < 0) throw new IOException("view_changed");
        return version;
    }

    private String send(Object q, Scope scope) throws IOException {
        String ws = Json.str(q, "server_ws");
        String upload = Json.str(q, "upload_id");
        long offset = Json.num(q, "offset", -1);
        long length = Json.num(q, "length", -1);
        File file = original(scope, hash(q, "sha256"), ext(q, "ext"));
        if (ReplicaArchive.privateZipMarker(file).isFile()) throw new IOException("private_archive");
        if (!ws.matches("[A-Za-z0-9_-]+") || !upload.matches("[0-9a-f]{32}") || offset < 0 || length <= 0 ||
                length > PART_BYTES || !file.isFile() || offset > file.length() - length) throw new IOException("invalid part");
        require(scope);
        byte[] bytes = new byte[(int) length];
        try (java.io.RandomAccessFile in = new java.io.RandomAccessFile(file, "r")) {
            in.seek(offset);
            in.readFully(bytes);
        }
        require(scope);
        KozoClient.Response res = client.sendOnce("PUT", Paths.workspace(ws) + "/stages/" + upload + "/parts/" + offset,
                new KozoClient.Body() {
                    @Override public InputStream open() throws IOException {
                        require(scope);
                        return new FilterInputStream(new ByteArrayInputStream(bytes)) {
                            @Override public int read(byte[] b, int start, int count) throws IOException {
                                require(scope);
                                return super.read(b, start, count);
                            }
                        };
                    }
                    @Override public long length() { return length; }
                }, "application/octet-stream", ReplicaAccess.expectedUser(scope.owner));
        require(scope);
        if (res.status == 0) throw new IOException("offline");
        return success(q, "status", res.status, "body", res.text());
    }

    Pick pick(Object q, Scope scope, String kind) throws IOException {
        Pick pick = picks.get(Json.str(q, "source"));
        if (pick == null || !pick.scope.matches(scope) || !pick.kind.equals(kind)) throw new IOException("invalid picker source");
        return pick;
    }

    String text(Scope scope, InputStream in, long size, String hash) throws IOException {
        if (size > Integer.MAX_VALUE) throw new IOException("text too large");
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        stream(scope, in, bytes, size, hash);
        return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes.toByteArray())).toString();
    }

    File copy(Scope scope, InputStream in, long size, String expected, String ext) throws IOException {
        File directory = original(scope, "", "").getParentFile();
        mkdir(directory);
        StagedOriginal staged = stageOriginal(scope, directory, in, size, expected, ext);
        try {
            synchronized (originalPublication) {
                require(scope);
                publishOriginal(staged);
                forceDirectory(directory);
            }
            return staged.original();
        } finally {
            Files.deleteIfExists(staged.temporary().toPath());
        }
    }

    record StagedOriginal(File temporary, File original) {}

    StagedOriginal stageOriginal(Scope scope, File dir, InputStream in, long size, String expected, String ext) throws IOException {
        File temporary = File.createTempFile(".stage-", ".part", dir);
        try {
            String hash;
            try (FileOutputStream out = new FileOutputStream(temporary)) {
                hash = stream(scope, in, out, size, expected);
                out.getFD().sync();
            }
            return new StagedOriginal(temporary, original(scope, hash, ext));
        } catch (IOException | RuntimeException e) {
            try {
                Files.deleteIfExists(temporary.toPath());
            } catch (IOException cleanup) {
                e.addSuppressed(cleanup);
            }
            throw e;
        }
    }

    static void publishOriginal(StagedOriginal staged) throws IOException {
        Files.move(staged.temporary().toPath(), staged.original().toPath(),
                StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
    }

    String stream(Scope scope, InputStream in, java.io.OutputStream out, long expectedSize, String expectedHash) throws IOException {
        MessageDigest digest = digest();
        long count = 0;
        byte[] bytes = new byte[64 * 1024];
        for (int n; (n = in.read(bytes)) >= 0; ) {
            require(scope);
            if (n == 0) continue;
            count += n;
            if (expectedSize >= 0 && count > expectedSize) throw new IOException("size_mismatch");
            digest.update(bytes, 0, n);
            if (out != null) out.write(bytes, 0, n);
        }
        require(scope);
        if (expectedSize >= 0 && expectedSize != count) throw new IOException("size_mismatch");
        String hash = LegacyStore.hex(digest.digest());
        if (!expectedHash.isEmpty() && !expectedHash.equals(hash)) throw new IOException("hash_mismatch");
        return hash;
    }

    String guestClaim(LocalStore store, Object q) throws IOException {
        Scope target = new Scope(q);
        require(target);
        String answer = guestStep(store, q, "guest_prepare", -1);
        Object prepared = Json.parse(answer);
        if (!Json.bool(prepared, "ok") || Json.bool(prepared, "claimed")) return answer;
        int boundary = target.owner.indexOf('/');
        if (boundary <= 0) throw new IOException("invalid claimant");
        String guest = target.owner.substring(0, boundary) + "/local";
        Scope source = new Scope(Json.parse(Json.object("owner", guest, "ws", target.ws)));
        File sourceDir = original(source, "", "").getParentFile();
        if (sourceDir.isDirectory()) {
            File[] originals = sourceDir.listFiles(File::isFile);
            if (originals == null) throw new IOException("unreadable originals");
            for (File file : originals) {
                String name = file.getName();
                if (!name.matches("[0-9a-f]{64}\\.[a-z0-9]{1,10}")) continue;
                String hash = name.substring(0, 64);
                String ext = name.substring(65);
                if (ReplicaArchive.privateZipMarker(file).isFile()) {
                    ReplicaArchive.markPrivateZip(original(target, hash, ext));
                }
                try (InputStream in = new java.io.FileInputStream(file)) {
                    copy(target, in, file.length(), hash, ext);
                }
            }
        }
        require(target);
        return guestStep(store, q, "guest_publish", Json.num(prepared, "proof", -1));
    }

    private static String guestStep(LocalStore store, Object q, String op, long proof) {
        String result = store.answer(Json.object("id", Json.num(q, "id", 0), "op", op,
                "owner", Json.str(q, "owner"), "ws", Json.str(q, "ws"), "seq", Json.num(q, "seq", -1), "proof", proof));
        @SuppressWarnings("unchecked")
        Map<String, Object> fields = (Map<String, Object>) Json.parse(result);
        fields.put("owner", Json.str(q, "owner"));
        fields.put("ws", Json.str(q, "ws"));
        fields.put("generation", Json.str(q, "generation"));
        return Json.encode(fields);
    }

    ReplicaArchive.Export export(Object request) throws IOException {
        Scope scope = new Scope(request);
        require(scope);
        String op = Json.str(request, "op");
        if (op.equals("text_save")) return archives.text(request, scope);
        if (op.equals("asset_save") || op.equals("asset_copy")) return archives.assetExport(request, scope);
        return archives.zip(request, scope);
    }

    void validateUtf8(Scope scope, InputStream in) throws IOException {
        try (java.io.Reader reader = new java.io.InputStreamReader(in, StandardCharsets.UTF_8.newDecoder())) {
            char[] buffer = new char[16 * 1024];
            while (reader.read(buffer) >= 0) require(scope);
        }
    }

    static MessageDigest digest() {
        try {
            return MessageDigest.getInstance("SHA-256");
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e);
        }
    }

    File original(Scope scope, String hash, String ext) {
        return new File(partition(root, scope.owner, scope.ws), hash + "." + ext);
    }

    File root() { return root; }

    static File partition(File root, String owner, String ws) {
        return new File(new File(new File(root, "originals"), LegacyStore.name(owner)), LegacyStore.name(ws));
    }

    static void mkdir(File dir) throws IOException {
        if (dir.isDirectory()) return;
        mkdir(dir.getParentFile());
        if (!dir.mkdir() && !dir.isDirectory()) throw new IOException("storage directory");
        forceDirectory(dir.getParentFile());
    }

    static void forceDirectory(File dir) throws IOException {
        try (FileChannel channel = FileChannel.open(dir.toPath(), StandardOpenOption.READ)) {
            channel.force(true);
        }
    }

    private static String serverRoot(Object request) throws IOException {
        String id = Json.str(request, "server_ws");
        if (!id.matches("[A-Za-z0-9_-]+")) throw new IOException("invalid server workspace");
        return Paths.workspace(id);
    }

    static String hash(Object q, String key) throws IOException {
        String value = Json.str(q, key);
        if (!value.matches("[0-9a-f]{64}")) throw new IOException("invalid hash");
        return value;
    }

    static String ext(Object q, String key) throws IOException {
        String value = Json.str(q, key);
        if (!value.matches("[a-z0-9]{1,10}")) throw new IOException("invalid extension");
        return value;
    }

    static String mime(String name) {
        String lower = name.toLowerCase(java.util.Locale.ROOT);
        if (lower.endsWith(".png")) return "image/png";
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        if (lower.endsWith(".gif")) return "image/gif";
        if (lower.endsWith(".webp")) return "image/webp";
        if (lower.endsWith(".avif")) return "image/avif";
        if (lower.endsWith(".svg")) return "image/svg+xml";
        if (lower.endsWith(".mp3")) return "audio/mpeg";
        if (lower.endsWith(".m4a")) return "audio/mp4";
        String type = java.net.URLConnection.guessContentTypeFromName(name);
        return type == null ? "application/octet-stream" : type;
    }

    static Json.Raw metadata(File file, String type) {
        return metadata(file.getName(), file.length(), type);
    }

    static Json.Raw metadata(String name, long size, String type) {
        int dot = name.indexOf('.');
        return new Json.Raw(Json.object("hash", name.substring(0, dot), "ext", name.substring(dot + 1),
                "size", size, "mime", type, "width", 0, "height", 0));
    }

    static String success(Object q, Object... fields) {
        return reply(q, true, fields);
    }

    static String failure(Object q, Exception e) {
        return reply(q, false, "error", e.getMessage() == null ? "storage" : e.getMessage());
    }

    static String reply(Object q, boolean ok, Object... fields) {
        Object[] base = {"store", Json.num(q, "id", 0), "ok", ok, "owner", Json.str(q, "owner"), "ws", Json.str(q, "ws"),
                "generation", Json.str(q, "generation")};
        Object[] all = java.util.Arrays.copyOf(base, base.length + fields.length);
        System.arraycopy(fields, 0, all, base.length, fields.length);
        return Json.object(all);
    }
}
