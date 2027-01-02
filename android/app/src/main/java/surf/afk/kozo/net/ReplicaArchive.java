package surf.afk.kozo.net;

import java.io.BufferedOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.text.Normalizer;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.zip.CRC32;
import java.util.zip.CheckedInputStream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

/** Archive manifests keep only paths and file references. Markdown bodies are read on demand. */
public final class ReplicaArchive {
    private static final String BACKUP_HEADER = "kozo-backup/manifest.json";
    private static final String BACKUP_ORIGINALS = "kozo-backup/originals/";
    private static final int MAX_MANIFEST_BYTES = 4096;
    private static final int MAX_IMPORT_ENTRIES = 10_000;
    private static final int MAX_RESTORE_ENTRIES = 100_000;
    private static final long MAX_IMPORT_BYTES = 2L << 30;
    private static final long MAX_RESTORE_BYTES = 64L << 30;
    private static final long MAX_TEXT_BYTES = 64L * 1024 * 1024;
    record Export(File file, String name, String mime) {}
    private final ReplicaFiles files;
    private final Set<File> cleanedExports = new HashSet<>();

    ReplicaArchive(ReplicaFiles files) {
        this.files = files;
    }

    String stage(Object q, ReplicaFiles.Scope scope, long version) throws IOException {
        return stage(q, scope, version, MAX_RESTORE_BYTES);
    }

    String stage(Object q, ReplicaFiles.Scope scope, long version, long byteLimit) throws IOException {
        ReplicaFiles.Pick pick = files.pick(q, scope, "zip");
        boolean restore = pick.restore();
        if (restore && version != 0) throw new IOException("view_changed");
        String manifest = "zip:" + UUID.randomUUID();
        File dir = folder(scope, manifest, "zip");
        ReplicaFiles.StagedOriginal input;
        List<ReplicaFiles.StagedOriginal> originals = new ArrayList<>();
        Set<File> privateZips = new HashSet<>();
        PathsInArchive paths = new PathsInArchive();
        PathsInArchive targets = new PathsInArchive();
        int count = 0;
        try {
            ReplicaFiles.mkdir(dir);
            try (InputStream in = pick.source().open()) {
                input = files.stageOriginal(scope, dir, in, pick.source().length(), "", "zip");
                originals.add(input);
            }
            try (ZipFile zip = new ZipFile(input.temporary(), StandardCharsets.UTF_8)) {
                if (restore) privateZips.add(input.original());
                boolean requiresRestore = false;
                int maxEntries = restore ? MAX_RESTORE_ENTRIES : MAX_IMPORT_ENTRIES;
                if (zip.size() > maxEntries) throw new IOException("too_many_archive_entries");
                long maxBytes = Math.min(byteLimit, restore ? MAX_RESTORE_BYTES : MAX_IMPORT_BYTES);
                long declared = 0;
                for (var headers = zip.entries(); headers.hasMoreElements(); ) {
                    files.require(scope);
                    ZipEntry entry = headers.nextElement();
                    long size = entry.getSize();
                    if (size < 0 || entry.getCrc() < 0 || (entry.isDirectory() && size != 0)) {
                        throw new IOException("invalid_archive_size");
                    }
                    if (size > maxBytes - declared) throw new IOException("archive_too_large");
                    declared += size;
                    if (!restore && !requiresRestore) {
                        String name = entry.getName();
                        int slash = name.indexOf('/');
                        String root = Normalizer.normalize(slash < 0 ? name : name.substring(0, slash),
                                Normalizer.Form.NFKC).toLowerCase(Locale.ROOT);
                        requiresRestore = root.equals("kozo-backup") || root.equals(".trash");
                    }
                }
                if (requiresRestore) throw new IOException("backup_restore_required");
                ZipEntry header = restore ? zip.getEntry(BACKUP_HEADER) : null;
                boolean identified = header != null;
                long remaining = maxBytes;
                if (identified) {
                    if (header.getSize() < 0 || header.getSize() > MAX_MANIFEST_BYTES) throw new IOException("invalid_backup");
                    try (CheckedInputStream in = new CheckedInputStream(zip.getInputStream(header), new CRC32())) {
                        Object contents = Json.parse(files.text(scope, in, header.getSize(), ""));
                        if (!Json.str(contents, "format").equals("kozo-local-backup") ||
                                Json.num(contents, "version", -1) != 1 || in.getChecksum().getValue() != header.getCrc()) {
                            throw new IOException("invalid_backup");
                        }
                    }
                }
                java.util.Enumeration<? extends ZipEntry> entries = zip.entries();
                while (entries.hasMoreElements()) {
                    files.require(scope);
                    ZipEntry entry = entries.nextElement();
                    long size = entry.getSize();
                    String name = entry.getName();
                    if (entry.isDirectory()) name = name.substring(0, name.length() - 1);
                    paths.add(name, entry.isDirectory());
                    if (entry.isDirectory()) {
                        targets.add(name, true);
                        continue;
                    }
                    String row;
                    String ext = extension(name);
                    boolean markdown = ext.equals("md") || ext.equals("markdown");
                    boolean trash = trashPath(name);
                    if (trash && !markdown) throw new IOException("unsupported_archive_entry");
                    String privateHash = backupOriginalHash(name);
                    if (!privateHash.isEmpty() && !identified) throw new IOException("invalid_backup");
                    boolean backup = privateHash.isEmpty() && (backupPath(name) || trash);
                    boolean doc = !backup && !mediaDirectory(name) && markdown;
                    String target = doc && ext.equals("markdown") ? name.substring(0, name.length() - ext.length()) + "md" : name;
                    targets.add(target, false);
                    if ((doc || backup) && size > MAX_TEXT_BYTES) throw new IOException("archive_text_too_large");
                    String mime = mediaType(ext);
                    if (!identified && !doc && !backup && mime == null) throw new IOException("unsupported_archive_entry");
                    try (ArchiveInput in = new ArchiveInput(zip.getInputStream(entry), remaining)) {
                        // Only regular files created by our own staging code are ever materialized.
                        ReplicaFiles.StagedOriginal staged = files.stageOriginal(scope, dir, in, size, privateHash, ext);
                        originals.add(staged);
                        remaining = in.remaining;
                        if (in.getChecksum().getValue() != entry.getCrc()) throw new IOException("invalid_archive_crc");
                        String nameOnDisk = staged.original().getName();
                        if (!privateHash.isEmpty()) {
                            if (staged.original().isFile()) {
                                try (InputStream existing = new FileInputStream(staged.original())) {
                                    files.stream(scope, existing, null, size, privateHash);
                                }
                            }
                            privateZips.add(staged.original());
                            row = Json.object("path", name, "kind", "original", "asset",
                                    new Json.Raw(Json.object("hash", privateHash, "ext", "zip", "size", size)));
                        } else if (doc || backup) {
                            try (InputStream text = new FileInputStream(staged.temporary())) {
                                files.validateUtf8(scope, text);
                            }
                            row = Json.object("path", name, "target_path", target, "kind", backup ? "backup" : "doc", "file", nameOnDisk, "size", size);
                        } else {
                            row = Json.object("path", name, "kind", "asset", "asset",
                                    ReplicaFiles.metadata(nameOnDisk, size, mime == null ? ReplicaFiles.mime(nameOnDisk) : mime));
                        }
                    }
                    replace(new File(dir, "row-" + count++), row);
                }
            }
            for (String path : new java.util.TreeSet<>(paths.directories.values())) {
                if (!protectedPath(path) && !mediaDirectory(path) && !trashPath(path)) {
                    files.require(scope);
                    replace(new File(dir, "row-" + count++), Json.object("path", path, "kind", "folder"));
                }
            }
            files.require(scope);
            replace(new File(dir, "import"), Json.object("workspace_version", version, "restore", restore));
            publish(q, scope, pick, originals, privateZips, dir, count);
        } catch (IOException | RuntimeException e) {
            try {
                removeStage(dir);
            } catch (IOException cleanup) {
                e.addSuppressed(cleanup);
            }
            throw e;
        }
        File source = input.original();
        String sha = source.getName().substring(0, 64);
        return ReplicaFiles.success(q, "manifest", manifest, "remaining", count, "workspace_version", version, "restore", restore, "source",
                new Json.Raw(Json.object("sha256", sha, "size", source.length(), "ext", "zip")));
    }

    private static final class ArchiveInput extends CheckedInputStream {
        long remaining;

        ArchiveInput(InputStream in, long remaining) {
            super(in, new CRC32());
            this.remaining = remaining;
        }

        @Override public int read(byte[] bytes, int offset, int length) throws IOException {
            int count = super.read(bytes, offset, length);
            if (count > remaining) throw new IOException("archive_too_large");
            if (count > 0) remaining -= count;
            return count;
        }
    }

    private void publish(Object q, ReplicaFiles.Scope scope, ReplicaFiles.Pick pick,
                         List<ReplicaFiles.StagedOriginal> originals, Set<File> privateZips, File dir, int count) throws IOException {
        // Keep new names private until validation finishes. Hold the publication lock through rollback so a
        // concurrent copy cannot finish deduplicating an original that is about to be removed.
        synchronized (files.originalPublication) {
            List<File> created = new ArrayList<>();
            try {
                for (File zip : privateZips) {
                    File marker = privateZipMarker(zip);
                    if (!marker.exists()) created.add(marker);
                    markPrivateZip(zip);
                }
                for (ReplicaFiles.StagedOriginal staged : originals) {
                    files.require(scope);
                    if (!staged.original().exists()) created.add(staged.original());
                    ReplicaFiles.publishOriginal(staged);
                }
                ReplicaFiles.forceDirectory(originals.get(0).original().getParentFile());
                files.require(scope);
                replace(new File(dir, "ready"), Integer.toString(count));
                files.consumed(q, pick);
            } catch (IOException | RuntimeException e) {
                // Reverse order deletes private originals before their guards.
                for (int i = created.size() - 1; i >= 0; i--) {
                    try {
                        Files.deleteIfExists(created.get(i).toPath());
                    } catch (IOException cleanup) {
                        e.addSuppressed(cleanup);
                    }
                }
                throw e;
            }
        }
    }

    String page(Object q, ReplicaFiles.Scope scope) throws IOException {
        File dir = folder(scope, Json.str(q, "manifest"), "zip");
        int count = Integer.parseInt(read(new File(dir, "ready")));
        String cursor = Json.str(q, "after");
        int index = cursor.isEmpty() ? 0 : Integer.parseInt(cursor);
        if (index < 0 || index > count) throw new IOException("invalid_archive_page");
        long version = Json.num(Json.parse(read(new File(dir, "import"))), "workspace_version", -1);
        long limit = pageBound(q, "limit");
        long maxBytes = pageBound(q, "max_bytes");
        if (limit == 0 || maxBytes == 0) {
            limit = 1;
            maxBytes = Long.MAX_VALUE;
        }

        StringBuilder items = new StringBuilder("[");
        boolean metadata = Json.bool(q, "metadata");
        String opId = Json.str(q, "op_id");
        for (long added = 0; index < count && added < limit; added++) {
            files.require(scope);
            Object row = Json.parse(read(new File(dir, "row-" + index)));
            String kind = Json.str(row, "kind");
            boolean includeContent = (kind.equals("doc") || kind.equals("backup")) &&
                    (!metadata || Json.str(row, "path").equals(BACKUP_HEADER));
            long size = includeContent ? Json.num(row, "size", -1) : 0;
            if (size < 0) throw new IOException("invalid_archive_size");
            if (size > MAX_TEXT_BYTES) throw new IOException("archive_text_too_large");
            if (added > 0 && size > maxBytes) break;
            if (added > 0) items.append(',');
            items.append(pageItem(scope, row, opId, includeContent));
            index++;
            if (size > maxBytes) break;
            maxBytes -= size;
        }
        files.require(scope);
        return ReplicaFiles.success(q, "items", new Json.Raw(items.append(']').toString()),
                "next", index < count ? Integer.toString(index) : "", "workspace_version", version);
    }

    private static long pageBound(Object q, String key) throws IOException {
        Map<?, ?> fields = (Map<?, ?>) q;
        if (!fields.containsKey(key)) return 0;
        if (fields.get(key) instanceof Number number) {
            long bound = number.longValue();
            if (bound > 0 && (!(number instanceof Double || number instanceof Float) ||
                    (number.doubleValue() < 0x1.0p63 && number.doubleValue() == bound))) return bound;
        }
        throw new IOException("invalid_archive_page");
    }

    private String pageItem(ReplicaFiles.Scope scope, Object row, String opId, boolean includeContent) throws IOException {
        String kind = Json.str(row, "kind");
        String name = Json.str(row, "path");
        String target = Json.str(row, "target_path").isEmpty() ? name : Json.str(row, "target_path");
        String item = switch (kind) {
            case "folder" -> Json.object("path", name, "kind", kind);
            case "asset", "original" -> Json.encode(row);
            case "doc", "backup" -> {
                if (!includeContent) yield Json.object("path", name, "target_path", target, "kind", kind);
                String file = Json.str(row, "file");
                if (!file.matches("[0-9a-f]{64}\\.[a-z0-9]{1,10}")) throw new IOException("invalid_archive_entry");
                try (InputStream in = new FileInputStream(files.original(scope, file.substring(0, 64), file.substring(65)))) {
                    String body = files.text(scope, in, Json.num(row, "size", -1), file.substring(0, 64));
                    yield Json.object("path", name, "target_path", target, "kind", kind, "content", body);
                }
            }
            default -> throw new IOException("invalid_archive_entry");
        };
        if (!opId.isEmpty() && !kind.equals("original")) {
            List<Object> parents = new ArrayList<>();
            for (int end = target.indexOf('/'); !mediaDirectory(target) && end >= 0; end = target.indexOf('/', end + 1)) {
                String parent = target.substring(0, end);
                parents.add(new Json.Raw(Json.object("path", parent, "object_id", objectId(opId, "folder", parent))));
            }
            if (parents.size() > 0 || kind.equals("doc") || kind.equals("folder")) {
                item = item.substring(0, item.length() - 1) + ",\"parents\":" + Json.encode(parents);
                if (kind.equals("doc") || kind.equals("folder")) {
                    item += ",\"object_id\":" + Json.quote(objectId(opId, kind.equals("doc") ? "document" : kind, target));
                }
                item += "}";
            }
        }
        return item;
    }

    String begin(Object q, ReplicaFiles.Scope scope) throws IOException {
        String manifest = "export:" + UUID.randomUUID();
        File dir = create(scope, manifest);
        String name = Json.str(q, "name");
        replace(new File(dir, "name"), name.isEmpty() ? "Kozo.zip" : name);
        if (Json.bool(q, "backup")) replace(new File(dir, "backup"), "true");
        return ReplicaFiles.success(q, "manifest", manifest);
    }

    String beginRecords(Object q, ReplicaFiles.Scope scope, long version) throws IOException {
        files.require(scope);
        String manifest = "zip:" + UUID.randomUUID();
        File dir = create(scope, manifest);
        try {
            File[] otherArchives = dir.getParentFile().listFiles();
            if (otherArchives != null) {
                for (File other : otherArchives) {
                    if (!other.getName().matches("zip-[0-9a-f-]{36}")) continue;
                    try {
                        Object frozen = frozenImport(other);
                        if (Json.bool(frozen, "records") && !withinGeneration(frozen, scope.generation)) removeStage(other);
                    } catch (IOException | RuntimeException ignored) {
                        // An orphan cannot prevent a new stage.
                    }
                }
            }
            replace(new File(dir, "import"), Json.object("workspace_version", version, "records", true, "generation", scope.generation));
            replace(new File(dir, "ready"), "0");
            files.require(scope);
            return ReplicaFiles.success(q, "manifest", manifest, "workspace_version", version);
        } catch (IOException | RuntimeException e) {
            try {
                removeStage(dir);
            } catch (IOException cleanup) {
                e.addSuppressed(cleanup);
            }
            throw e;
        }
    }

    String discard(Object q, ReplicaFiles.Scope scope) throws IOException {
        File dir = folder(scope, Json.str(q, "manifest"), "zip");
        if (!dir.exists()) return ReplicaFiles.success(q);
        Object frozen = frozenImport(dir);
        if (!Json.bool(frozen, "records") || !scope.generation.equals(Json.str(frozen, "generation"))) {
            throw new IOException("invalid_archive");
        }
        files.require(scope);
        discardRecords(dir);
        return ReplicaFiles.success(q);
    }

    String add(Object q, ReplicaFiles.Scope scope) throws IOException {
        String manifest = Json.str(q, "manifest");
        boolean importing = manifest.startsWith("zip:");
        File dir = folder(scope, manifest, importing ? "zip" : "export");
        if (importing && !withinGeneration(frozenImport(dir), scope.generation)) throw new IOException("locked");
        if (!new File(dir, importing ? "ready" : "name").isFile()) throw new IOException("missing_archive");
        long part = Json.num(q, "part", -1);
        Object records = q instanceof Map ? ((Map<?, ?>) q).get(importing ? "records" : "entries") : null;
        if (part < 0 || part >= Integer.MAX_VALUE || !(records instanceof List)) throw new IOException("invalid_archive_part");
        if (part > 0 && !new File(dir, "part-" + (part - 1)).isFile()) throw new IOException("invalid_archive_part");
        if (!importing && !new File(dir, "backup").isFile()) {
            for (Object item : (List<?>) records) {
                if (protectedPath(Json.str(item, "path"))) throw new IOException("reserved_archive_path");
            }
        }
        String page = Json.encode(records);
        File partFile = new File(dir, "part-" + part);
        if (partFile.isFile()) {
            if (!read(partFile).equals(page)) throw new IOException("archive_part_conflict");
        } else {
            files.require(scope);
            replace(partFile, page, importing);
        }
        files.require(scope);
        return ReplicaFiles.success(q, "next_part", part + 1);
    }

    Export zip(Object q, ReplicaFiles.Scope scope) throws IOException, Missing {
        File dir = folder(scope, Json.str(q, "manifest"), "export");
        String name = read(new File(dir, "name"));
        boolean backup = new File(dir, "backup").isFile() && Json.bool(q, "backup");
        long parts = Json.num(q, "parts", -1);
        if (parts < 0 || parts >= Integer.MAX_VALUE || new File(dir, "part-" + parts).exists()) throw new IOException("invalid_archive_parts");
        List<String> missing = new ArrayList<>();
        PathsInArchive paths = new PathsInArchive();
        for (long p = 0; p < parts; p++) {
            for (Object item : entries(dir, p)) {
                String path = Json.str(item, "path");
                boolean directory = Json.str(item, "kind").equals("folder");
                paths.add(path, directory);
                if (protectedPath(path) && !backup) throw new IOException("reserved_archive_path");
                Object reference = asset(item);
                if (!directory) backupPath(path);
                String privateHash = directory ? "" : backupOriginalHash(path);
                if (!privateHash.isEmpty() && (!privateHash.equals(Json.str(reference, "hash")) ||
                        !"zip".equals(Json.str(reference, "ext")) || Json.num(reference, "size", -1) < 0)) {
                    throw new IOException("invalid_archive_entry");
                }
                if (reference != null) {
                    File raw = local(scope, reference);
                    if (!raw.isFile()) missing.add(path);
                    else if (!privateHash.isEmpty() && raw.length() != Json.num(reference, "size", -1)) {
                        throw new IOException("size_mismatch");
                    }
                    if (privateZipMarker(raw).isFile() && privateHash.isEmpty()) throw new IOException("reserved_archive_path");
                }
            }
        }
        if (!missing.isEmpty()) throw new Missing(missing);
        File out = File.createTempFile(".export-", ".zip", dir);
        try {
            try (FileOutputStream stream = new FileOutputStream(out);
                 ZipOutputStream zip = new ZipOutputStream(new BufferedOutputStream(stream), StandardCharsets.UTF_8)) {
                for (long p = 0; p < parts; p++) {
                    for (Object item : entries(dir, p)) {
                        files.require(scope);
                        String path = Json.str(item, "path");
                        boolean directory = Json.str(item, "kind").equals("folder");
                        zip.putNextEntry(new ZipEntry(directory ? path + "/" : path));
                        if (directory) {
                            zip.closeEntry();
                            continue;
                        }
                        Object asset = asset(item);
                        if (asset != null) {
                            try (InputStream from = new FileInputStream(local(scope, asset))) {
                                long size = backupOriginalHash(path).isEmpty() ? -1 : Json.num(asset, "size", -1);
                                files.stream(scope, from, zip, size, Json.str(asset, "hash"));
                            }
                        } else {
                            zip.write(Json.str(item, "text").getBytes(StandardCharsets.UTF_8));
                        }
                        zip.closeEntry();
                    }
                }
                zip.finish();
                zip.flush();
                stream.getFD().sync();
            }
            files.require(scope);
            return new Export(out, name, "application/zip");
        } catch (IOException | RuntimeException e) {
            Files.deleteIfExists(out.toPath());
            throw e;
        }
    }

    Export text(Object q, ReplicaFiles.Scope scope) throws IOException {
        File dir = create(scope, "export:" + UUID.randomUUID());
        File file = new File(dir, "text");
        replace(file, Json.str(q, "text"));
        String name = Json.str(q, "name");
        return new Export(file, name.isEmpty() ? "Kozo.md" : name, "text/markdown");
    }

    Export assetExport(Object q, ReplicaFiles.Scope scope) throws IOException {
        String hash = ReplicaFiles.hash(q, "hash");
        String ext = ReplicaFiles.ext(q, "ext");
        if (ext.equals("zip")) throw new IOException("reserved_archive_path");
        File src = files.original(scope, hash, ext);
        if (!src.isFile()) throw new IOException("missing_original");
        if (privateZipMarker(src).isFile()) throw new IOException("reserved_archive_path");
        File dir = create(scope, "export:" + UUID.randomUUID());
        File dst = new File(dir, hash + "." + ext);
        Files.copy(src.toPath(), dst.toPath(), StandardCopyOption.REPLACE_EXISTING);
        String rawName = Json.str(q, "name").replace('/', '-').replace('\\', '-').replace(':', '-').trim();
        String name = rawName.isEmpty() ? ("image-" + hash.substring(0, 8) + "." + ext) : rawName;
        return new Export(dst, name, ReplicaFiles.mime(src.getName()));
    }

    private File local(ReplicaFiles.Scope scope, Object asset) throws IOException {
        return files.original(scope, ReplicaFiles.hash(asset, "hash"), ReplicaFiles.ext(asset, "ext"));
    }

    private static Object asset(Object item) {
        return item instanceof Map ? ((Map<?, ?>) item).get("asset") : null;
    }

    private static List<?> entries(File dir, long p) throws IOException {
        Object parsed = Json.parse(read(new File(dir, "part-" + p)));
        if (!(parsed instanceof List)) throw new IOException("invalid_archive_part");
        return (List<?>) parsed;
    }

    private static String objectId(String op, String kind, String path) {
        String identity = op + '\0' + kind + '\0' + path;
        return "obj_" + LegacyStore.hex(ReplicaFiles.digest().digest(identity.getBytes(StandardCharsets.UTF_8)));
    }

    public static File importDirectory(File root, String owner, String ws, String manifest) throws IOException {
        if (!manifest.matches("zip:[0-9a-f-]{36}")) throw new IOException("invalid_manifest");
        return new File(new File(ReplicaFiles.partition(root, owner, ws), "archives"), manifest.replace(':', '-'));
    }

    public static List<?> importRecords(File directory, long part) throws IOException {
        return entries(directory, part);
    }

    public static String directDigest(List<?> puts, List<?> deletes) {
        MessageDigest digest = ReplicaFiles.digest();
        for (Object put : puts) {
            digest.update((byte)'P');
            digest.update(Json.encode(java.util.Arrays.asList(Json.str(put, "key"), Json.num(put, "seq", -1),
                    Json.bool(put, "dirty"), Json.num(put, "updated", 0), Json.str(put, "head"),
                    Json.str(put, "body"))).getBytes(StandardCharsets.UTF_8));
        }
        for (Object delete : deletes) {
            digest.update((byte)'D');
            digest.update(Json.encode(java.util.Arrays.asList(Json.str(delete, "key"), Json.num(delete, "seq", -1),
                    Json.str(delete, "to"))).getBytes(StandardCharsets.UTF_8));
        }
        return LegacyStore.hex(digest.digest());
    }

    public static Object frozenImport(File directory) throws IOException {
        File metadata = new File(directory, "import");
        return metadata.isFile() ? Json.parse(read(metadata)) : null;
    }

    public static boolean withinGeneration(Object frozen, String generation) {
        return !Json.bool(frozen, "records") || (!generation.isEmpty() && generation.equals(Json.str(frozen, "generation")));
    }

    public static void discardRecords(File directory) throws IOException {
        if (Json.bool(frozenImport(directory), "records")) removeStage(directory);
    }

    private static void removeStage(File dir) throws IOException {
        File[] files = dir.listFiles();
        if (files == null) return;
        for (File file : files) {
            if (!file.getName().equals("import")) Files.deleteIfExists(file.toPath());
        }
        Files.deleteIfExists(new File(dir, "import").toPath());
        Files.deleteIfExists(dir.toPath());
    }

    private File create(ReplicaFiles.Scope scope, String manifest) throws IOException {
        File dir = folder(scope, manifest, manifest.substring(0, manifest.indexOf(':')));
        if (manifest.startsWith("export:")) {
            // Other exports in this process may be saving. Only the first export in this scope reaps old work.
            File parent = dir.getParentFile();
            synchronized (cleanedExports) {
                if (cleanedExports.add(parent)) {
                    File[] stale = parent.listFiles(f -> f.isDirectory() && f.getName().matches("export-[0-9a-f-]{36}"));
                    if (stale != null) {
                        for (File entry : stale) {
                            try {
                                removeStage(entry);
                            } catch (IOException ignored) {
                                // The old export is not needed to create a new one.
                            }
                        }
                    }
                }
            }
        }
        ReplicaFiles.mkdir(dir);
        return dir;
    }

    private File folder(ReplicaFiles.Scope scope, String manifest, String type) throws IOException {
        if (type.equals("zip")) return importDirectory(files.root(), scope.owner, scope.ws, manifest);
        if (!manifest.matches(type + ":[0-9a-f-]{36}")) throw new IOException("invalid_manifest");
        File originals = files.original(scope, "", "").getParentFile();
        return new File(new File(originals, "archives"), manifest.replace(':', '-'));
    }

    private static void replace(File file, String value) throws IOException {
        replace(file, value, true);
    }

    private static void replace(File file, String value, boolean durable) throws IOException {
        File dir = file.getParentFile();
        File temp = File.createTempFile(".archive-", ".part", dir);
        try {
            try (FileOutputStream out = new FileOutputStream(temp)) {
                out.write(value.getBytes(StandardCharsets.UTF_8));
                if (durable) out.getFD().sync();
            }
            Files.move(temp.toPath(), file.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            if (durable) ReplicaFiles.forceDirectory(dir);
        } finally {
            Files.deleteIfExists(temp.toPath());
        }
    }

    private static String read(File file) throws IOException {
        return new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8);
    }

    private static boolean mediaDirectory(String path) {
        String lower = path.toLowerCase(Locale.ROOT);
        return lower.equals("assets") || lower.startsWith("assets/");
    }

    private static boolean trashPath(String path) {
        String lower = path.toLowerCase(Locale.ROOT);
        return lower.equals(".trash") || lower.startsWith(".trash/");
    }

    private static boolean protectedPath(String path) {
        String lower = path.toLowerCase(Locale.ROOT);
        return lower.equals("kozo-backup") || lower.startsWith("kozo-backup/");
    }

    private static String backupOriginalHash(String path) {
        return path.matches(BACKUP_ORIGINALS + "[0-9a-f]{64}[.]zip")
                ? path.substring(BACKUP_ORIGINALS.length(), path.length() - 4) : "";
    }

    private static boolean backupPath(String path) throws IOException {
        if (!protectedPath(path)) return false;
        if (path.equals(BACKUP_HEADER) || path.matches("kozo-backup/records/[0-9]+[.]json") ||
                !backupOriginalHash(path).isEmpty()) return true;
        throw new IOException("reserved_archive_path");
    }

    static File privateZipMarker(File original) {
        return new File(original.getParentFile(), ".backup-" + original.getName());
    }

    static void markPrivateZip(File original) throws IOException {
        ReplicaFiles.mkdir(original.getParentFile());
        File marker = privateZipMarker(original);
        if (!marker.isFile()) replace(marker, "private");
    }

    private static String mediaType(String ext) {
        return switch (ext) {
            case "png" -> "image/png";
            case "jpg", "jpeg" -> "image/jpeg";
            case "gif" -> "image/gif";
            case "webp" -> "image/webp";
            case "avif" -> "image/avif";
            case "svg" -> "image/svg+xml";
            case "mp4", "m4v" -> "video/mp4";
            case "mov" -> "video/quicktime";
            case "webm" -> "video/webm";
            case "mp3" -> "audio/mpeg";
            case "m4a" -> "audio/mp4";
            default -> null;
        };
    }

    private static String extension(String name) throws IOException {
        String ext = name.substring(name.lastIndexOf('.') + 1).toLowerCase(Locale.ROOT);
        if (!ext.matches("[a-z0-9]{1,10}") || !name.contains(".")) throw new IOException("unsupported_archive_entry");
        return ext;
    }

    static final class Missing extends IOException {
        final List<String> paths;
        Missing(List<String> paths) {
            super("missing_entries");
            this.paths = paths;
        }
    }

    private static final class PathsInArchive {
        private final Set<String> entries = new HashSet<>();
        private final Set<String> files = new HashSet<>();
        private final Map<String, String> directories = new LinkedHashMap<>();

        void add(String path, boolean directory) throws IOException {
            if (path.isEmpty() || path.indexOf('\\') >= 0 || path.indexOf(':') >= 0 || path.chars().anyMatch(Character::isISOControl)) {
                throw new IOException("invalid_archive_path");
            }
            String[] pieces = path.split("/", -1);
            StringBuilder parent = new StringBuilder();
            for (int i = 0; i < pieces.length; i++) {
                String part = pieces[i];
                if (part.isEmpty() || part.equals(".") || part.equals("..")) throw new IOException("invalid_archive_path");
                if (i > 0) parent.append('/');
                parent.append(part);
                String at = parent.toString();
                String key = Normalizer.normalize(at, Normalizer.Form.NFC).toLowerCase(Locale.ROOT);
                boolean leaf = i == pieces.length - 1;
                if (leaf && !entries.add(key)) throw new IOException("duplicate_archive_path");
                if (leaf && !directory) {
                    if (directories.containsKey(key)) throw new IOException("duplicate_archive_path");
                    files.add(key);
                } else {
                    String old = directories.putIfAbsent(key, at);
                    if (files.contains(key) || (old != null && !old.equals(at))) throw new IOException("duplicate_archive_path");
                }
            }
        }
    }
}
