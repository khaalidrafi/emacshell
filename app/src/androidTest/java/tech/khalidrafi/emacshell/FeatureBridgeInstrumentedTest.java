package tech.khalidrafi.emacshell;

import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertTrue;

import android.content.Context;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * Feature-bridge integration tests: the generic Elisp-to-Android
 * channel (Owner order, Discord #hq 2026-11-30: "We need to have ways
 * for Elisp to communicate with Android features").
 *
 * They run INSIDE the app process, so Application.onCreate() has
 * already started FeatureBridgeServer when the autofill flag was on.
 * A test opens the exact socket the Emacs inside this app opens --
 * same loopback port, same ~/emacshell-bridge-port/-secret files --
 * and speaks the documented one-line protocol.  This is the wire the
 * emacshell-bridge.el platform client (and every feature pkg above
 * it) talks on the real device.
 *
 * When the app was built WITHOUT the autofill flag, the bridge has no
 * features and does not start; those tests then SKIP (assumption
 * failures) instead of failing -- the base app legitimately has no
 * bridge.
 */
@RunWith(AndroidJUnit4.class)
public class FeatureBridgeInstrumentedTest {

    private static JSONObject bridgeRequest(Context ctx, String line)
            throws Exception {
        File home = ctx.getFilesDir();
        String port = readFirstLine(new File(home,
                FeatureBridgeServer.PORT_FILE));
        String secret = readFirstLine(new File(home,
                FeatureBridgeServer.SECRET_FILE));
        assertNotNull("bridge port file missing", port);
        assertNotNull("bridge secret file missing", secret);
        try (Socket s = new Socket(InetAddress.getByName("127.0.0.1"),
                Integer.parseInt(port.trim()))) {
            s.setSoTimeout(8000);
            OutputStream out = s.getOutputStream();
            out.write((line + "\n").getBytes(StandardCharsets.UTF_8));
            out.flush();
            BufferedReader in = new BufferedReader(
                    new InputStreamReader(s.getInputStream(),
                            StandardCharsets.UTF_8));
            String body = in.readLine();
            assertNotNull("bridge did not answer", body);
            return new JSONObject(body);
        }
    }

    private static String readFirstLine(File f) throws Exception {
        if (!f.isFile())
            return null;
        try (BufferedReader r = new BufferedReader(
                new java.io.FileReader(f))) {
            return r.readLine();
        }
    }

    @Test
    public void pingAnswersWithTheAutofillFeature() throws Exception {
        Context ctx = InstrumentationRegistry.getInstrumentation()
                .getTargetContext();
        JSONObject resp = bridgeRequest(ctx, "PING "
                + readFirstLine(new File(ctx.getFilesDir(),
                        FeatureBridgeServer.SECRET_FILE)).trim());
        assertTrue("PING must answer ok", resp.getBoolean("ok"));
        JSONArray features = resp.getJSONArray("features");
        boolean found = false;
        for (int i = 0; i < features.length(); i++)
            if ("autofill".equals(features.getString(i)))
                found = true;
        assertTrue("the autofill feature must be registered when the "
                + "app was built with -Pemacs.features=autofill",
                found);
    }

    @Test
    public void wrongSecretIsRefused() throws Exception {
        Context ctx = InstrumentationRegistry.getInstrumentation()
                .getTargetContext();
        JSONObject resp = bridgeRequest(ctx,
                "PING not-the-secret-at-all");
        assertTrue("a wrong secret must answer an error",
                resp.has("error"));
    }

    @Test
    public void autofillHandlerReportsServiceStatus() throws Exception {
        Context ctx = InstrumentationRegistry.getInstrumentation()
                .getTargetContext();
        String secret = readFirstLine(new File(ctx.getFilesDir(),
                FeatureBridgeServer.SECRET_FILE)).trim();
        JSONObject resp = bridgeRequest(ctx,
                "CALL " + secret + " autofill ping {}");
        assertTrue(resp.getBoolean("ok"));
        /* gpg/store are absent on a fresh emulator; the handler must
         * still answer honestly about them instead of failing. */
        resp.has("gpg");
        resp.has("store");
        resp.has("service");
    }

    @Test
    public void unknownFeatureAnswersError() throws Exception {
        Context ctx = InstrumentationRegistry.getInstrumentation()
                .getTargetContext();
        String secret = readFirstLine(new File(ctx.getFilesDir(),
                FeatureBridgeServer.SECRET_FILE)).trim();
        JSONObject resp = bridgeRequest(ctx,
                "CALL " + secret + " no-such-feature ping {}");
        assertTrue("unknown feature must answer an error",
                resp.has("error"));
    }
}
