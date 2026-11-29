package tech.khalidrafi.emacshell;

import org.json.JSONObject;

/**
 * FeatureBridge -- the generic Elisp-to-Android channel (Owner order,
 * Discord #hq 2026-11-30: "We need to have ways for Elisp to
 * communicate with Android features.  In fact, all the Emacshell
 * feature patches should work like this.")
 *
 * A FEATURE MODULE (see FEATURES.md; gradle flag modules like
 * feature-autofill) may implement this interface and register a
 * one-line asset <code>assets/feature-bridge/&lt;name&gt;</code>
 * containing its fully-qualified class name.  At boot the app
 * reflectively instantiates every such handler and serves them on
 * the loopback FeatureBridgeServer; the platform Elisp client
 * (site-lisp pkg `emacshell-bridge') calls them with
 *
 *   (emacshell-bridge-call "autofill" "list" nil)
 *
 * The bridge carries no policy: it only routes.  Permissions, data
 * formats and failure semantics belong to the feature.  Keep every
 * handler total: an unknown method or bad argument answers a JSON
 * error object, never an exception (the server must survive every
 * caller).
 */
public interface FeatureBridge {
    /** The feature's short name, as used in the wire protocol. */
    String name();

    /**
     * One request.  ARGS is the parsed JSON object from the wire
     * (never null; may be empty).  Return the JSON value to send
     * back (object/array/string/number/boolean), or null for
     * {"ok":false} semantics handled by the caller.
     */
    Object call(String method, JSONObject args);
}
