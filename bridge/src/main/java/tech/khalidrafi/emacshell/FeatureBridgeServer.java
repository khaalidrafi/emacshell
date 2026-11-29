package tech.khalidrafi.emacshell;

import android.content.Context;

import com.termux.shared.logger.Logger;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * FeatureBridgeServer -- Elisp-to-Android loopback channel.
 *
 * Same shape as the usage bridge (EmacshellUsageServer; "No Emacs C
 * rebuild, ever" -- DESIGN.org): loopback only, token-gated, port and
 * secret live in the app's private files dir, which IS HOME for the
 * Emacs Android port -- so Elisp reads them as
 * ~/emacshell-bridge-port and ~/emacshell-bridge-secret with zero
 * configuration.  The secret is regenerated on every boot: a stale
 * Emacs holding an old secret is simply refused.
 *
 * Protocol (one request per connection, both ASCII):
 *
 *   PING SECRET                     -> {"ok":true,"features":[...]}
 *   CALL SECRET FEATURE METHOD [JSON-ARGS]
 *                                   -> one JSON value, or
 *                                      {"error":"..."} on failure
 *
 * One line of JSON back, then the server closes.  The server thread
 * never crashes the app: every failure answers and closes.
 */
public final class FeatureBridgeServer {

    private static final String LOG_TAG = "FeatureBridgeServer";
    public static final String PORT_FILE = "emacshell-bridge-port";
    public static final String SECRET_FILE = "emacshell-bridge-secret";

    private final Context context;
    private final Map<String, FeatureBridge> features =
            new LinkedHashMap<String, FeatureBridge>();
    private ServerSocket server;

    public FeatureBridgeServer(Context context) {
        this.context = context.getApplicationContext();
    }

    /** Register a feature handler (idempotent per name). */
    public void register(FeatureBridge feature) {
        synchronized (features) {
            features.put(feature.name(), feature);
        }
    }

    /** Whether any feature is registered. */
    public boolean hasFeatures() {
        synchronized (features) {
            return !features.isEmpty();
        }
    }

    /** Start serving on a fresh loopback port; idempotent. */
    public void start() {
        if (server != null)
            return;
        try {
            final ServerSocket s = new ServerSocket();
            s.bind(new InetSocketAddress(
                    InetAddress.getByName("127.0.0.1"), 0), 4);
            String secret = newSecret();
            if (!writeFile(new File(context.getFilesDir(), PORT_FILE),
                    String.valueOf(s.getLocalPort()))
                    || !writeFile(new File(context.getFilesDir(), SECRET_FILE),
                            secret))
                throw new IOException("cannot write port/secret files");
            server = s;
            Thread t = new Thread(new Runnable() {
                public void run() {
                    serve(s, secret);
                }
            }, "FeatureBridgeServer");
            t.setDaemon(true);
            t.start();
        } catch (IOException e) {
            Logger.logError(LOG_TAG, "cannot start: " + e.getMessage());
        }
    }

    private void serve(ServerSocket s, String secret) {
        while (!s.isClosed()) {
            Socket sock = null;
            try {
                sock = s.accept();
                serveOne(sock, secret);
            } catch (Exception e) {
                /* accept() throws on close; per-connection errors are
                 * handled in serveOne; never crash the app here. */
            } finally {
                try {
                    if (sock != null)
                        sock.close();
                } catch (IOException e) { /* ignore */ }
            }
        }
    }

    private void serveOne(Socket sock, String secret) {
        try {
            sock.setSoTimeout(5000);
            BufferedReader in = new BufferedReader(
                    new InputStreamReader(sock.getInputStream(),
                            StandardCharsets.UTF_8));
            String line = in.readLine();
            if (line == null)
                return;
            String[] parts = line.trim().split(" ", 5);
            String body;
            if (parts.length >= 2 && "PING".equals(parts[0])
                    && secret.equals(parts[1])) {
                JSONArray names = new JSONArray();
                synchronized (features) {
                    for (String name : features.keySet())
                        names.put(name);
                }
                JSONObject pong = new JSONObject();
                pong.put("ok", true);
                pong.put("features", names);
                body = pong.toString();
            } else if (parts.length >= 4 && "CALL".equals(parts[0])
                    && secret.equals(parts[1])) {
                body = dispatch(parts[2], parts[3],
                        parts.length == 5 ? parts[4] : "{}");
            } else {
                JSONObject err = new JSONObject();
                err.put("error", "unauthorized or malformed request");
                body = err.toString();
            }
            OutputStream out = sock.getOutputStream();
            out.write((body + "\n").getBytes(StandardCharsets.UTF_8));
            out.flush();
        } catch (Exception e) {
            /* never propagate: the server must survive any caller */
        }
    }

    private String dispatch(String feature, String method, String argsJson) {
        try {
            FeatureBridge f;
            synchronized (features) {
                f = features.get(feature);
            }
            JSONObject args;
            try {
                args = new JSONObject(argsJson);
            } catch (Exception e) {
                args = new JSONObject();
            }
            Object result = (f == null) ? null : f.call(method, args);
            if (result == null) {
                JSONObject err = new JSONObject();
                err.put("error", f == null
                        ? "unknown feature: " + feature
                        : "unknown method: " + method);
                return err.toString();
            }
            if (result instanceof JSONObject || result instanceof JSONArray
                    || result instanceof String || result instanceof Boolean
                    || result instanceof Integer || result instanceof Long
                    || result instanceof Double)
                return result.toString();
            return JSONObject.wrap(result).toString();
        } catch (Exception e) {
            JSONObject err = new JSONObject();
            try {
                err.put("error", String.valueOf(e.getMessage()));
            } catch (Exception e2) { /* ignore */ }
            return err.toString();
        }
    }

    private static String newSecret() {
        SecureRandom rnd = new SecureRandom();
        byte[] b = new byte[24];
        rnd.nextBytes(b);
        StringBuilder s = new StringBuilder();
        for (byte x : b)
            s.append(String.format("%02x", x));
        return s.toString();
    }

    private boolean writeFile(File f, String text) {
        File tmp = new File(f.getParentFile(), f.getName() + ".new");
        try (FileOutputStream os = new FileOutputStream(tmp)) {
            os.write(text.getBytes(StandardCharsets.UTF_8));
            os.flush();
            return tmp.renameTo(f) || (f.delete() && tmp.renameTo(f));
        } catch (IOException e) {
            tmp.delete();
            return false;
        }
    }
}
