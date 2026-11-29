package tech.khalidrafi.emacshell.autofill;

import android.content.Context;
import android.provider.Settings;

import org.json.JSONArray;
import org.json.JSONObject;

import tech.khalidrafi.emacshell.FeatureBridge;

/**
 * AutofillBridge -- the autofill feature's FeatureBridge handler:
 * the Elisp side of the Android autofill feature (Owner order,
 * Discord #hq 2026-11-30: "ways for Elisp to communicate with
 * Android features").
 *
 * The OWNER'S PURPOSE this serves: passwords from the password-store
 * pkg's store (~/.password-store) autofill in OTHER apps, outside
 * Emacs.  The Android AutofillService does that system-wide; THIS
 * handler is the Elisp door to the same feature from Emacs: manage
 * the store (via the app's gpg environment), check the service
 * status, and read matching entries -- so the password-store pkgs
 * and any Elisp can drive Android autofill over Elisp.
 *
 * Wire (site-lisp pkg `emacshell-bridge'):
 *   (emacshell-bridge-call "autofill" "ping")
 *   (emacshell-bridge-call "autofill" "list")
 *   (emacshell-bridge-call "autofill" "get"   '(("label" . "github.com/khalid")))
 *   (emacshell-bridge-call "autofill" "match" '(("domain" . "github.com")))
 *   (emacshell-bridge-call "autofill" "put"   '(("label" . "...") (user . "...")
 *                                                (password . "...") (uris "a.com" "b.com")))
 *   (emacshell-bridge-call "autofill" "rm"    '(("label" . "...")))
 *   (emacshell-bridge-call "autofill" "service")
 */
public final class AutofillBridge implements FeatureBridge {

    private final Context context;

    public AutofillBridge(Context context) {
        this.context = context.getApplicationContext();
    }

    @Override
    public String name() {
        return "autofill";
    }

    @Override
    public Object call(String method, JSONObject args) {
        try {
            if ("ping".equals(method))
                return ping();
            if ("list".equals(method))
                return store().available() ? names() : error("store unavailable");
            if ("get".equals(method))
                return entry(store().get(args.optString("label")));
            if ("match".equals(method))
                return entries(store().match(args.optString("domain", null)));
            if ("put".equals(method)) {
                JSONArray uris = args.optJSONArray("uris");
                java.util.ArrayList<String> list = new java.util.ArrayList<String>();
                if (uris != null)
                    for (int i = 0; i < uris.length(); i++)
                        list.add(uris.getString(i));
                return ok(store().put(args.optString("label"),
                        args.optString("user", ""),
                        args.optString("password", ""),
                        list));
            }
            if ("rm".equals(method))
                return ok(store().delete(args.optString("label")));
            if ("service".equals(method))
                return serviceStatus();
        } catch (Exception e) {
            return error(String.valueOf(e.getMessage()));
        }
        return null; /* unknown method -> {"error":...} by the server */
    }

    private PassStore store() {
        return PassStore.open(context);
    }

    private JSONObject ping() {
        JSONObject o = new JSONObject();
        PassStore s = store();
        try {
            o.put("ok", true);
            o.put("gpg", s.gpg() != null);
            o.put("store", s.available());
            o.put("service", serviceComponent());
        } catch (Exception e) {
            return error(String.valueOf(e.getMessage()));
        }
        return o;
    }

    private JSONArray names() {
        JSONArray a = new JSONArray();
        for (String n : store().listNames())
            a.put(n);
        return a;
    }

    private JSONObject entry(PassStore.Entry e) {
        if (e == null)
            return null;
        JSONObject o = new JSONObject();
        try {
            o.put("label", e.label);
            o.put("user", e.user);
            o.put("password", e.password);
            JSONArray uris = new JSONArray();
            for (String u : e.uris)
                uris.put(u);
            o.put("uris", uris);
        } catch (Exception ex) {
            return error(String.valueOf(ex.getMessage()));
        }
        return o;
    }

    private JSONArray entries(java.util.List<PassStore.Entry> es) {
        JSONArray a = new JSONArray();
        for (PassStore.Entry e : es) {
            JSONObject o = entry(e);
            if (o != null)
                a.put(o);
        }
        return a;
    }

    private JSONObject serviceStatus() {
        JSONObject o = new JSONObject();
        try {
            String component = serviceComponent();
            o.put("enabled", component != null);
            o.put("component", component == null ? "" : component);
            o.put("ours", component != null && component.startsWith(
                    context.getPackageName() + "/"));
        } catch (Exception e) {
            return error(String.valueOf(e.getMessage()));
        }
        return o;
    }

    /** The user's current autofill service component, or null. */
    private String serviceComponent() {
        String v = Settings.Secure.getString(
                context.getContentResolver(), "autofill_service");
        return (v == null || v.isEmpty()) ? null : v;
    }

    private static JSONObject ok(boolean b) {
        JSONObject o = new JSONObject();
        try {
            o.put("ok", b);
        } catch (Exception e) { /* unreachable */ }
        return o;
    }

    private static JSONObject error(String message) {
        JSONObject o = new JSONObject();
        try {
            o.put("error", message == null ? "unknown error" : message);
        } catch (Exception e) { /* unreachable */ }
        return o;
    }
}
