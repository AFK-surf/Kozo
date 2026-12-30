package surf.afk.kozo.net;

/** The store port used by the pure-Java bridge. */
@FunctionalInterface
public interface LocalStore {
    String answer(String question);

    static String unavailable(String question) {
        long id = 0;
        try {
            id = Json.num(Json.parse(question), "id", 0);
        } catch (IllegalArgumentException ignored) {
            // A malformed request has no ID to return.
        }
        return Json.object("store", id, "ok", false, "error", "no store");
    }
}
