package tech.khalidrafi.emacshell;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertTrue;

import android.app.Activity;
import android.app.ActivityManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.json.JSONObject;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.TimeUnit;

/**
 * Emulator/device smoke tests for emacshell ("running and using the
 * app via emulation").
 *
 * The tests run INSIDE the application's own process (am instrument
 * with no target override), so they exercise exactly the SELinux
 * domain, UID and file layout the real app has: if the app cannot
 * exec() a binary from its data directory, or Emacs dies on boot, or
 * the usage bridge refuses the shared secret, these tests fail on the
 * emulator -- the same failure an end user would see as a crash or a
 * dead feature.
 *
 * Coverage (one test per user-visible capability):
 *
 *   emacsServiceComesUpAndStaysUp   EmacsActivity resumes and the
 *                                   process stays out of crash state;
 *                                   EmacsService (the native Emacs
 *                                   thread host) comes up.
 *   bootstrapInstallsBash           first-boot Termux bootstrap
 *                                   unpacks and files/usr/bin/bash
 *                                   appears.
 *   execBashFromAppData             exec() of a bootstrap binary FROM
 *                                   THE APP PROCESS works -- the
 *                                   "can Emacshell run binaries"
 *                                   question, answered by the OS.
 *   coreutilsAreExecutableFrom...   uname -m through the same exec
 *                                   path returns aarch64.
 *   initFilesInstalledWithExec...   early-init.el/init.el landed with
 *                                   the exec-path wiring.
 *   usageBridgeAnswersPing          the token-gated loopback bridge
 *                                   accepts PING with the
 *                                   boot-generated secret.
 *
 * Ordering: JUnit4 method order is not guaranteed, so every test
 * calls the launchMainActivity()/ensureBootstrap() helpers, which are
 * idempotent and process-wide.
 */
@RunWith(AndroidJUnit4.class)
public class EmacshellSmokeTest {

    /** Hard cap on the first-boot bootstrap extraction (emulator-safe:
        generous because CI may run under ARM ABI translation). */
    private static final long BOOTSTRAP_TIMEOUT_MS = TimeUnit.MINUTES.toMillis(15);

    /** How long to wait for the Emacs native thread host to appear
        (generous under ABI translation). */
    private static final long EMACS_UP_TIMEOUT_MS = TimeUnit.MINUTES.toMillis(6);

    private static boolean sLaunched;
    private static boolean sBootstrapDone;

    private Context target() {
        return InstrumentationRegistry.getInstrumentation().getTargetContext();
    }

    /** Prefix bin dir: files/usr (the app data dir IS HOME/files). */
    private File prefixBin() {
        return new File(target().getFilesDir(), "usr/bin");
    }

    private File emacsD() {
        return new File(target().getFilesDir(), ".emacs.d");
    }

    /**
     * Launch EmacsActivity (the single launcher of both flavors).
     * The first resume also triggers the first-boot bootstrap
     * extraction via EmacshellApplication.onActivityResumed().
     *
     * Deliberately NOT Instrumentation.startActivitySync: androidx's
     * MonitoringInstrumentation FINISHES activities it started that
     * way when a test ends ("MonitoringInstr: Finishing activity"),
     * and GNU Emacs kills the whole process when its last frame
     * closes -- which took the instrumentation process down with it
     * between tests (run 45269604538: clean exit 0 right after
     * "Finishing activity: org.gnu.emacs.EmacsActivity").  A plain
     * context.startActivity keeps the activity untracked, so it
     * survives for the whole suite like it does for a real user.
     */
    @Before
    public void launchMainActivity() throws Exception {
        if (sLaunched)
            return;
        Context ctx = target();
        PackageManager pm = ctx.getPackageManager();
        Intent launcher = pm.getLaunchIntentForPackage(ctx.getPackageName());
        assertNotNull("launcher intent for own package must resolve", launcher);
        launcher.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        ctx.startActivity(launcher);
        // Give the activity a moment to come up; the assertions below
        // all wait on real signals (files, services), not on this.
        Thread.sleep(2000);
        sLaunched = true;
    }

    /**
     * Wait for the bootstrap extraction to complete, as signaled by
     * files/usr/bin/bash existing.  Idempotent across tests.
     */
    private void ensureBootstrap() throws Exception {
        if (sBootstrapDone)
            return;
        File bash = new File(prefixBin(), "bash");
        long deadline = System.currentTimeMillis() + BOOTSTRAP_TIMEOUT_MS;
        while (!bash.exists() && System.currentTimeMillis() < deadline) {
            assertFalse("process crashed while waiting for the bootstrap",
                    inCrashState());
            Thread.sleep(3000);
        }
        assertTrue("bootstrap did not install " + bash + " within "
                        + BOOTSTRAP_TIMEOUT_MS + " ms; first-boot extraction failed "
                        + "(see the logcat artifact for the progress/error dialog)",
                bash.exists());
        sBootstrapDone = true;
    }

    /** True when one of OUR processes is in crash/error state. */
    private boolean inCrashState() {
        ActivityManager am = (ActivityManager)
                target().getSystemService(Context.ACTIVITY_SERVICE);
        if (am == null)
            return false;
        List<ActivityManager.ProcessErrorStateInfo> bad =
                am.getProcessesInErrorState();
        if (bad == null)
            return false;
        for (ActivityManager.ProcessErrorStateInfo info : bad) {
            if (target().getPackageName().equals(info.processName))
                return true;
        }
        return false;
    }

    /** Non-null when a service with the given class name is running. */
    private String findRunningService(String className) {
        ActivityManager am = (ActivityManager)
                target().getSystemService(Context.ACTIVITY_SERVICE);
        if (am == null)
            return null;
        // getRunningServices() is deprecated but -- since Android O --
        // still returns the CALLER's own services, which is exactly
        // what this check needs (and all it ever gets).
        List<ActivityManager.RunningServiceInfo> services =
                am.getRunningServices(100);
        if (services == null)
            return null;
        for (ActivityManager.RunningServiceInfo info : services) {
            if (className.equals(info.service.getClassName()))
                return info.service.getClassName();
        }
        return null;
    }

    /* ------------------------------------------------------------------ */
    /* The whole suite is ONE test.                                        */
    /* ------------------------------------------------------------------ */

    /**
     * The full first-boot smoke suite, in order.  Deliberately a
     * single @Test: androidx's MonitoringInstrumentation finishes
     * every activity it saw at each test boundary
     * ("MonitoringInstr: Finishing activity"), and GNU Emacs kills
     * the whole process when its last frame closes -- which took the
     * instrumentation process down between tests (runs 45269604538,
     * 45274670927: clean exit 0 / SIGABRT in android_debug).  With
     * one test the teardown only happens after every check passed.
     */
    @Test
    public void fullFirstBootSmokeSuite() throws Exception {
        checkEmacsServiceComesUpAndStaysUp();
        checkBootstrapInstallsBash();
        checkExecBashFromAppData();
        checkCoreutilsAreExecutableFromThePrefix();
        checkInitFilesInstalledWithExecPathWiring();
        checkUsageBridgeAnswersPing();
        checkPrefixHealth();
    }

    /* ------------------------------------------------------------------ */
    /* 1. The app runs                                                     */
    /* ------------------------------------------------------------------ */

    private void checkEmacsServiceComesUpAndStaysUp() throws Exception {
        launchMainActivity();
        long deadline = System.currentTimeMillis() + EMACS_UP_TIMEOUT_MS;
        String svc = null;
        while (svc == null && System.currentTimeMillis() < deadline) {
            assertFalse("app process entered crash state while Emacs booted",
                    inCrashState());
            svc = findRunningService("org.gnu.emacs.EmacsService");
            if (svc == null)
                Thread.sleep(5000);
        }
        assertNotNull("org.gnu.emacs.EmacsService did not come up within "
                        + EMACS_UP_TIMEOUT_MS + " ms; the native Emacs thread "
                        + "never started (check the logcat artifact)",
                svc);
        // And it survives: 30 quiet seconds without entering crash state.
        Thread.sleep(30000);
        assertFalse("app process entered crash state after Emacs booted",
                inCrashState());
        assertNotNull("EmacsService died within 30 s of starting",
                findRunningService("org.gnu.emacs.EmacsService"));
    }

    /* ------------------------------------------------------------------ */
    /* 2. The environment installs itself                                  */
    /* ------------------------------------------------------------------ */

    private void checkBootstrapInstallsBash() throws Exception {
        launchMainActivity();
        ensureBootstrap();
        File bash = new File(prefixBin(), "bash");
        assertTrue("bash must be executable after extraction",
                bash.canExecute());
        assertTrue("the prefix etc dir is missing; extraction was partial",
                new File(target().getFilesDir(), "usr/etc").isDirectory());
    }

    /* ------------------------------------------------------------------ */
    /* 3. Executing binaries (the report that motivated these tests)       */
    /* ------------------------------------------------------------------ */

    private void checkExecBashFromAppData() throws Exception {
        launchMainActivity();
        ensureBootstrap();

        File bash = new File(prefixBin(), "bash");
        // Run from THIS process -- the app's own SELinux domain, the
        // same one Emacs's fork/exec runs under.  Android 10+ denies
        // exec of app-data files to apps TARGETING API 29+; emacshell
        // targets 28, so this must work on every Android version.
        ProcessBuilder pb = new ProcessBuilder(
                bash.getAbsolutePath(), "-c",
                "printf exec-ok-%s $((40 + 2))");
        Process proc = pb.start();

        StringBuilder out = new StringBuilder();
        try (BufferedReader r = new BufferedReader(new InputStreamReader(
                proc.getInputStream(), StandardCharsets.UTF_8))) {
            int c;
            while ((c = r.read()) != -1)
                out.append((char) c);
        }
        int rc = proc.waitFor();
        assertEquals("bash exited non-zero; exec() of a bootstrap binary "
                        + "was refused (W^X/SELinux?) -- stdout: " + out,
                0, rc);
        assertEquals("bootstrap bash produced wrong output",
                "exec-ok-42", out.toString().trim());
    }

    private void checkCoreutilsAreExecutableFromThePrefix() throws Exception {
        launchMainActivity();
        ensureBootstrap();

        File uname = new File(prefixBin(), "uname");
        assertTrue("uname missing from the bootstrap", uname.exists());
        Process proc = new ProcessBuilder(
                uname.getAbsolutePath(), "-m").start();
        StringBuilder out = new StringBuilder();
        try (BufferedReader r = new BufferedReader(new InputStreamReader(
                proc.getInputStream(), StandardCharsets.UTF_8))) {
            int c;
            while ((c = r.read()) != -1)
                out.append((char) c);
        }
        int rc = proc.waitFor();
        assertEquals("uname exited non-zero", 0, rc);
        // aarch64 on real arm64 devices; x86_64 when the CI emulator
        // runs the arm64 binaries through kernel-level ABI
        // translation (uname reports the emulated KERNEL's machine).
        String machine = out.toString().trim();
        assertTrue("uname -m must report aarch64 (arm64 device) or "
                        + "x86_64 (translated emulator), got: " + machine,
                machine.equals("aarch64") || machine.equals("x86_64"));
    }

    /* ------------------------------------------------------------------ */
    /* 4. The init files Emacs actually loads                              */
    /* ------------------------------------------------------------------ */

    private void checkInitFilesInstalledWithExecPathWiring() throws Exception {
        launchMainActivity();
        File earlyInit = new File(emacsD(), "early-init.el");
        File initEl = new File(emacsD(), "init.el");
        assertTrue("early-init.el was not installed on first boot",
                earlyInit.isFile());
        assertTrue("init.el was not installed on first boot",
                initEl.isFile());

        String early = readAll(earlyInit);
        assertTrue("early-init.el must wire exec-path to the prefix",
                early.contains("exec-path"));
        assertTrue("early-init.el must export PREFIX",
                early.contains("PREFIX"));
    }

    private static String readAll(File f) {
        try (BufferedReader r = new BufferedReader(new FileReader(f))) {
            StringBuilder sb = new StringBuilder();
            String line;
            while ((line = r.readLine()) != null)
                sb.append(line).append('\n');
            return sb.toString();
        } catch (Exception e) {
            throw new AssertionError("cannot read " + f, e);
        }
    }

    /* ------------------------------------------------------------------ */
    /* 5. The usage bridge (org-activity's Android wire)                   */
    /* ------------------------------------------------------------------ */

    private void checkUsageBridgeAnswersPing() throws Exception {
        launchMainActivity();

        File portFile = new File(target().getFilesDir(),
                "emacshell-usage-port");
        File secretFile = new File(target().getFilesDir(),
                "emacshell-usage-secret");
        assertTrue("bridge port file missing; EmacshellUsageServer never "
                        + "started", portFile.isFile());
        assertTrue("bridge secret file missing", secretFile.isFile());

        int port = Integer.parseInt(readAll(portFile).trim());
        String secret = readAll(secretFile).trim();
        assertTrue("port file holds a bogus port: " + port,
                port > 1024 && port < 65536);

        try (Socket sock = new Socket()) {
            sock.connect(new InetSocketAddress(
                    InetAddress.getByName("127.0.0.1"), port), 5000);
            sock.setSoTimeout(10000);
            OutputStream out = sock.getOutputStream();
            out.write(("PING " + secret + "\n")
                    .getBytes(StandardCharsets.US_ASCII));
            out.flush();
            BufferedReader in = new BufferedReader(new InputStreamReader(
                    sock.getInputStream(), StandardCharsets.US_ASCII));
            String line = in.readLine();
            assertNotNull("bridge closed the connection without answering",
                    line);
            JSONObject json = new JSONObject(line);
            assertEquals("PING with the boot secret must be accepted",
                    true, json.optBoolean("ok", false));
        }
    }

    /* ------------------------------------------------------------------ */
    /* 6. Prefix health (sources.list and no poisoned dpkg-perl)           */
    /* ------------------------------------------------------------------ */

    private void checkPrefixHealth() throws Exception {
        launchMainActivity();
        ensureBootstrap();

        // Verify the APK no longer bundles an offline emacshell-packages
        // repository (removed to keep APK size small).
        String[] bundledRepo = target().getAssets().list("emacshell-packages");
        assertTrue("APK must not bundle assets/emacshell-packages",
                bundledRepo == null || bundledRepo.length == 0);

        File filesDir = target().getFilesDir();

        // The port's OWN site-lisp contract (2026-12-01): the old
        // EMACSLOADPATH mechanism never reached the native Emacs (its
        // elisp-visible environment is snapshotted at startup; the
        // probe runs saw the var unset and the app dirs absent from
        // load-path), so site-start.el NEVER loaded and no readiness
        // marker ever printed.  The app now installs every package
        // file FLAT into files/site-lisp, which the port itself puts
        // on load-path -- assert that contract here so a regression
        // fails loudly instead of silently dead-config'ing the app.
        File portSiteLisp = new File(filesDir, "site-lisp");
        assertTrue("the port's site-lisp directory must exist: "
                + portSiteLisp, portSiteLisp.isDirectory());
        assertTrue("site-start.el must sit in the port's site-lisp",
                new File(portSiteLisp, "site-start.el").isFile());
        assertTrue("emacshell.el must sit in the port's site-lisp",
                new File(portSiteLisp, "emacshell.el").isFile());
        // Live evidence for the env-mechanism post-mortem: what does
        // the process environment say NOW (null expected -- nothing
        // sets it anymore; logged, not asserted).
        try {
            android.util.Log.i("EmacshellSmokeTest", "live EMACSLOADPATH: "
                    + android.system.Os.getenv("EMACSLOADPATH"));
        } catch (Throwable t) {
            android.util.Log.i("EmacshellSmokeTest",
                    "live EMACSLOADPATH lookup failed: " + t);
        }

        File sources = new File(filesDir, "usr/etc/apt/sources.list");
        assertTrue("apt sources.list missing after bootstrap", sources.isFile());

        File pkgFile = new File(prefixBin(), "pkg");
        assertTrue("bin/pkg missing after bootstrap", pkgFile.isFile());
        // TermuxInstaller upgrades pkg to v2 (skip-fetch when Release
        // unchanged), strips upstream mirrors, and purges pre-patch-4
        // dpkg-perl / dpkg-scanpackages right after staging moves to usr/;
        // poll briefly in case ensureBootstrap() saw bin/bash immediately
        // after renameTo().
        long healthDeadline = System.currentTimeMillis() + TimeUnit.SECONDS.toMillis(45);
        while (System.currentTimeMillis() < healthDeadline) {
            String pkgText = readAll(pkgFile);
            if (pkgText.contains("custom-prefix pkg wrapper v3"))
                break;
            Thread.sleep(500);
        }
        String pkgScript = readAll(pkgFile);
        assertTrue("bin/pkg must enforce emacshell-packages v2: " + pkgScript,
                pkgScript.contains("custom-prefix pkg wrapper v3"));
        assertFalse("bin/pkg must not reference removed repo bundle: " + pkgScript,
                pkgScript.contains("bundled/"));

        File mirrorsDir = new File(filesDir, "usr/etc/termux/mirrors");
        for (String region : new String[] {
                "asia", "chinese_mainland", "europe", "north_america", "oceania", "russia" }) {
            assertFalse("upstream mirror directory must not exist: " + region,
                    new File(mirrorsDir, region).exists());
        }
        File defaultMirror = new File(mirrorsDir, "default");
        assertTrue("mirrors/default missing", defaultMirror.isFile());
        assertTrue("mirrors/default must point to emacshell-packages-v1",
                readAll(defaultMirror).contains("emacshell-packages-v1"));

        File status = new File(filesDir, "usr/var/lib/dpkg/status");
        assertTrue("dpkg status file missing after bootstrap", status.isFile());
        long deadline = System.currentTimeMillis() + TimeUnit.SECONDS.toMillis(45);
        boolean dpkgPerlInstalled = true;
        boolean dpkgScanpackagesInstalled = true;
        while (System.currentTimeMillis() < deadline) {
            dpkgPerlInstalled = isPackageInstalled(status, "dpkg-perl");
            dpkgScanpackagesInstalled = isPackageInstalled(status, "dpkg-scanpackages");
            if (!dpkgPerlInstalled && !dpkgScanpackagesInstalled)
                break;
            Thread.sleep(500);
        }
        assertFalse("dpkg-perl must not be installed in var/lib/dpkg/status",
                dpkgPerlInstalled);
        assertFalse("dpkg-scanpackages must not be installed in var/lib/dpkg/status",
                dpkgScanpackagesInstalled);

        // Run with CWD = usr/bin: on x86_64 CI emulators executing arm64
        // binaries via ndk_translation binfmt_misc, bare PATH-resolved
        // argv[0] names (id, grep, dirname, mkdir, dpkg) fail realpath(argv[0])
        // unless present in CWD. Real arm64 kernels ignore CWD here.
        File prefixDir = new File(filesDir, "usr");
        java.util.Map<String, String> env = new java.util.HashMap<>();
        env.put("HOME", filesDir.getAbsolutePath());
        env.put("PREFIX", prefixDir.getAbsolutePath());
        env.put("PATH", prefixBin().getAbsolutePath());
        env.put("TMPDIR", new File(prefixDir, "tmp").getAbsolutePath());
        env.put("DEBIAN_FRONTEND", "noninteractive");

        String listPrefix = "github.com_khaalidrafi_emacshell_releases_download_emacshell-packages-v1_._";
        File listsDir = new File(filesDir, "usr/var/lib/apt/lists");
        File fetchedRelease = new File(listsDir, listPrefix + "Release");
        File etagFile = new File(listsDir, ".emacshell-emacshell-packages-v1.etag");

        // Exercise real `pkg --check-mirror update': fetches Release +
        // Packages.* from GitHub Releases and saves ETag.  Run the
        // wrapper through its interpreter EXPLICITLY (runPkgCmd): on
        // translated x86_64 emulators the API 35 image's script-shebang
        // exec drifted (2026-12-01: the script ran under /system/bin/sh
        // and died at pkg[93] on bash's `=~`), while the same translated
        // bash runs fine as a direct exec.  Emulator artifact, not an
        // app bug: real arm64 devices exec the shebang.
        String pkgOut = runPkgCmd(env, pkgFile.getAbsolutePath(), "--check-mirror", "update");
        assertTrue("fetched Release missing after pkg update: " + fetchedRelease,
                fetchedRelease.isFile() && fetchedRelease.length() > 0);
        assertTrue("saved ETag file missing after pkg update: " + etagFile,
                etagFile.isFile() && etagFile.length() > 0);
        File[] listFiles = listsDir.listFiles();
        boolean hasPackagesIndex = false;
        if (listFiles != null) {
            for (File f : listFiles) {
                if (f.getName().startsWith(listPrefix + "Packages") && f.length() > 0) {
                    hasPackagesIndex = true;
                    break;
                }
            }
        }
        assertTrue("fetched Packages index missing after pkg update (" + pkgOut + ")",
                hasPackagesIndex);

        // Second invocation hits the saved ETag HEAD fast-path and skips fetch.
        String pkgOut2 = runPkgCmd(env, pkgFile.getAbsolutePath(), "--check-mirror", "update");
        assertTrue("expected repeat pkg update to skip index fetch, got: " + pkgOut2,
                pkgOut2.contains("skipping index fetch"));

        String sourcesAfterPkg = readAll(sources);
        assertTrue("sources.list must still point at emacshell-packages-v1 after pkg update: "
                        + sourcesAfterPkg,
                sourcesAfterPkg.contains("emacshell-packages-v1"));
        for (String line : sourcesAfterPkg.split("\n")) {
            String t = line.trim();
            if (t.startsWith("deb ") || t.startsWith("deb\t")) {
                assertTrue("active deb line after pkg update is not emacshell-packages: " + line,
                        t.contains("emacshell-packages"));
            }
        }

        // Verify every Filename: entry in the fetched APT index is a bare
        // relative .deb name (never a full https:// URL or colon-epoch name).
        String dumpAvail = runPrefixCmd(env,
                new File(prefixBin(), "apt-cache").getAbsolutePath(), "dumpavail");
        int filenameCount = 0;
        for (String line : dumpAvail.split("\n")) {
            if (line.startsWith("Filename:")) {
                filenameCount++;
                String val = line.substring("Filename:".length()).trim();
                assertFalse("Packages Filename must be relative, got: " + val,
                        val.startsWith("http://") || val.startsWith("https://")
                                || val.startsWith("/") || val.startsWith("./"));
                assertFalse("Packages Filename must not contain ':' epoch: " + val,
                        val.contains(":"));
            }
        }
        assertTrue("apt-cache dumpavail produced no Filename entries", filenameCount > 0);

        // Verify resolved download URIs contain NO doubled repo URLs and NO /./.
        String expectedBase = "https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-v1/";
        String[] uriChecks = {
            runPrefixCmd(env, new File(prefixBin(), "apt-get").getAbsolutePath(),
                    "install", "-y", "--reinstall", "--print-uris",
                    "libcurl", "termux-tools", "ncurses"),
            runPrefixCmd(env, new File(prefixBin(), "apt-get").getAbsolutePath(),
                    "full-upgrade", "-y", "--print-uris")
        };
        for (String uriOut : uriChecks) {
            for (String line : uriOut.split("\n")) {
                String t = line.trim();
                if (!t.startsWith("'"))
                    continue;
                String url = t.split("\\s+")[0].replace("'", "");
                assertTrue("URI must start with " + expectedBase + ", got: " + url,
                        url.startsWith(expectedBase));
                assertFalse("Doubled URL detected in apt-get URI: " + url,
                        url.indexOf("https://", 8) >= 0);
                assertFalse("Dirty /./ segment detected in apt-get URI: " + url,
                        url.contains("/./"));
            }
        }

        // Real pkg upgrade + real reinstall of libcurl/ncurses over HTTPS:
        // exercises actual archive download (catches 404s) AND custom-prefix
        // dpkg unpack (catches ./data/data/com.termux Permission denied).
        //
        // TRANSLATION BOUNDARY (run 46281436646, red on every push since
        // 25fbb7d): on the CI emulator the arm64 binaries run through
        // ndk_translation (binfmt_misc), and dpkg's internal helper execs
        // (dpkg-split, bare argv[0], dpkg having chdir'd away from usr/bin)
        // die with the translator's "Unable to get realpath of dpkg-split"
        // -- the exact failure class Termux's own
        // termux-bootstrap-second-stage.sh documents ("some will fail ...
        // if only the basename of commands is used to rely on $PATH").
        // That is an EMULATOR ARTIFACT, not an app bug: real arm64
        // kernels exec the same unpack fine.  So on translated emulators
        // the lane asserts the full upgrade PLAN plus the archive
        // DOWNLOADS (still real HTTPS fetches catching 404s); the dpkg
        // UNPACK itself runs only on real arm64 hardware (uname aarch64).
        String machine = runPrefixCmd(env,
                new File(prefixBin(), "bash").getAbsolutePath(), "-c", "uname -m").trim();
        if (machine.equals("x86_64")) {
            // Translated emulator: upgrades only reach the download
            // stage; the dpkg UNPACK (dpkg-split exec) cannot run
            // here -- see the comment above.  The still-working parts
            // of the post-upgrade check stay: a real binary must
            // still run from the (unmodified) prefix.
            runPkgCmd(env, pkgFile.getAbsolutePath(),
                    "upgrade", "-y", "--download-only",
                    "-o", "Dpkg::Options::=--force-confdef",
                    "-o", "Dpkg::Options::=--force-confold");
            runPrefixCmd(env,
                    new File(prefixBin(), "bash").getAbsolutePath(), "-c",
                    "curl --version | head -n1");
            return;
        }
        runPkgCmd(env, pkgFile.getAbsolutePath(),
                "upgrade", "-y",
                "-o", "Dpkg::Options::=--force-confdef",
                "-o", "Dpkg::Options::=--force-confold");
        runPrefixCmd(env, new File(prefixBin(), "apt-get").getAbsolutePath(),
                "install", "-y", "--reinstall",
                "-o", "Dpkg::Options::=--force-confdef",
                "-o", "Dpkg::Options::=--force-confold",
                "libcurl", "ncurses");

        String postUpgradeOut = runPrefixCmd(env,
                new File(prefixBin(), "bash").getAbsolutePath(), "-c",
                "curl --version | head -n1");
        assertTrue("curl --version failed after upgrade/reinstall: " + postUpgradeOut,
                postUpgradeOut.contains("curl "));
    }

    private String runPkgCmd(java.util.Map<String, String> env, String... args) throws Exception {
        // The pkg wrapper's shebang points at the prefix's own bash;
        // exec the interpreter explicitly (see checkPrefixHealth).
        String[] cmd = new String[args.length + 1];
        cmd[0] = new File(prefixBin(), "bash").getAbsolutePath();
        System.arraycopy(args, 0, cmd, 1, args.length);
        return runPrefixCmd(env, cmd);
    }

    private String runPrefixCmd(java.util.Map<String, String> env, String... cmd) throws Exception {
        ProcessBuilder pb = new ProcessBuilder(cmd);
        pb.directory(prefixBin());
        pb.redirectErrorStream(true);
        pb.environment().putAll(env);
        pb.environment().remove("LD_LIBRARY_PATH");
        pb.environment().remove("LD_PRELOAD");
        Process proc = pb.start();
        String out = readStream(proc);
        int rc = proc.waitFor();
        assertEquals("command `" + String.join(" ", cmd) + "' exited " + rc + ":\n" + out, 0, rc);
        return out;
    }

    private static String readStream(Process proc) throws Exception {
        StringBuilder out = new StringBuilder();
        try (BufferedReader r = new BufferedReader(new InputStreamReader(
                proc.getInputStream(), StandardCharsets.UTF_8))) {
            int c;
            while ((c = r.read()) != -1)
                out.append((char) c);
        }
        return out.toString();
    }

    private static boolean isPackageInstalled(File statusFile, String pkgName) {
        String text = readAll(statusFile);
        boolean inPkg = false;
        for (String line : text.split("\n")) {
            if (line.trim().isEmpty()) {
                inPkg = false;
            } else if (("Package: " + pkgName).equals(line.trim())) {
                inPkg = true;
            } else if (inPkg && line.startsWith("Status:")) {
                if (!line.contains("not-installed"))
                    return true;
            }
        }
        return false;
    }
}
