package surf.afk.kozo.net;

import java.io.UnsupportedEncodingException;
import java.net.URLDecoder;
import java.util.Collections;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

/** One app window's authority to read local account data and use its file handles. */
final class ReplicaAccess {
    private String person = "";
    private String owner = "";
    private String generation = "";
    private boolean restore = true;
    private boolean wholeLocked;
    private long epoch;
    private final Set<String> blocked = new HashSet<>();

    private final Runnable onRevoke;

    ReplicaAccess() {
        this(() -> {});
    }

    ReplicaAccess(Runnable onRevoke) {
        this.onRevoke = onRevoke;
    }

    synchronized long epoch() {
        return epoch;
    }

    synchronized void changed() {
        epoch++;
        person = "";
        owner = "";
        generation = "";
        blocked.clear();
        restore = false;
        wholeLocked = true;
        onRevoke.run();
    }

    synchronized void verified(String origin, String user) {
        if (user.isEmpty()) return;
        String next = Paths.encode(origin) + "/" + Paths.encode(user);
        if (!person.isEmpty() && !person.equals(next)) changed();
        person = next;
        wholeLocked = false;
        restore = false;
    }

    synchronized void restore(String origin, Object session) {
        if (restore && !Json.bool(session, "ended") && session instanceof Map) {
            verified(origin, Json.str(((Map<?, ?>) session).get("user"), "id"));
        }
    }

    synchronized String unlock(String origin, String want, String workspace) {
        if (want.isEmpty() || !(want.equals(person) || want.equals(Paths.encode(origin) + "/local"))) return "";
        if (!workspace.isEmpty()) {
            if (!want.equals(owner) || generation.isEmpty()) return "";
            blocked.remove(workspace);
            return generation;
        }
        wholeLocked = false;
        if (!want.equals(owner) || generation.isEmpty()) {
            if (!owner.isEmpty()) onRevoke.run();
            blocked.clear();
            owner = want;
            generation = UUID.randomUUID().toString();
        }
        return generation;
    }

    synchronized void lock(String want, String workspace) {
        if (!owner.equals(want)) return;
        onRevoke.run();
        if (!workspace.isEmpty()) {
            blocked.add(workspace);
            return;
        }
        owner = "";
        generation = "";
        wholeLocked = true;
        blocked.clear();
    }

    synchronized boolean allows(String want, String workspace, String givenGeneration) {
        return !generation.isEmpty() && owner.equals(want) && generation.equals(givenGeneration) && !blocked.contains(workspace);
    }

    synchronized boolean allowsRecord(String key, String scope, String givenGeneration, String workspace) {
        String keyOwner = LegacyStore.ownerOf(key);
        int end = key.indexOf('/', keyOwner.length() + 1);
        if (end < 0) return false;
        String ws = key.substring(keyOwner.length() + 1, end);
        boolean sync = key.startsWith("%00sync%2F", end + 1);
        if (!scope.isEmpty() && (!keyOwner.equals(scope) || (!workspace.isEmpty() && !ws.equals(Paths.encode(workspace))))) return false;
        String localWs = decode(ws);
        if (!givenGeneration.isEmpty()) return allows(keyOwner, localWs, givenGeneration);
        if (sync) return allows(keyOwner, localWs, generation);
        return !wholeLocked && keyOwner.equals(person) && !blocked.contains(localWs);
    }

    private static String decode(String value) {
        try {
            return URLDecoder.decode(value, "UTF-8");
        } catch (UnsupportedEncodingException e) {
            throw new IllegalStateException(e);
        }
    }

    static Map<String, String> expectedUser(String owner) {
        int slash = owner.indexOf('/');
        String user = slash < 0 ? "" : decode(owner.substring(slash + 1));
        if (!user.matches("[A-Za-z0-9_-]+")) throw new IllegalArgumentException("invalid owner");
        return Collections.singletonMap("X-Kozo-Expected-User", user);
    }

    synchronized Set<String> blockedWorkspaces() {
        Set<String> encoded = new HashSet<>();
        for (String ws : blocked) encoded.add(Paths.encode(ws));
        return encoded;
    }

    synchronized boolean allowsBook(String want, String givenGeneration) {
        return givenGeneration.isEmpty() ? !wholeLocked && (person.equals(want) || owner.equals(want)) && !want.isEmpty()
                : allows(want, "", givenGeneration);
    }
}
