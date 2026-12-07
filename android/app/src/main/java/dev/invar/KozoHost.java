package dev.invar;

/**
 * What Kozo's bridge (surf.afk.kozo.Bridge) needs of Invar's host that is not public there: a frame asked for as an
 * answer arrives (as kozo.js's H.requestFrame), on the main thread, where the host asks for its frames.
 */
public final class KozoHost {
    private KozoHost() {}

    public static void requestFrame() {
        Host.main.post(Host::requestFrame);
    }
}
