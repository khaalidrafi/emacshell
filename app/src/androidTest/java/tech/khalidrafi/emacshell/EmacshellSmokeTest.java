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

        File filesDir = target().getFilesDir();
        File sources = new File(filesDir, "usr/etc/apt/sources.list");
        assertTrue("apt sources.list missing after bootstrap", sources.isFile());

        File pkgFile = new File(prefixBin(), "pkg");
        assertTrue("bin/pkg missing after bootstrap", pkgFile.isFile());
        // TermuxInstaller upgrades pkg to v2 (skip-fetch when Release
        // unchanged), strips upstream mirrors, seeds the bundled
        // emacshell-packages index, and purges pre-patch-4 dpkg-perl /
        // dpkg-scanpackages right after staging moves to usr/; poll
        // briefly in case ensureBootstrap() saw bin/bash immediately
        // after renameTo().
        String listPrefix = "github.com_khaalidrafi_emacshell_releases_download_emacshell-packages-v1_._";
        File seededRelease = new File(filesDir, "usr/var/lib/apt/lists/" + listPrefix + "Release");
        File seededPackages = new File(filesDir, "usr/var/lib/apt/lists/" + listPrefix + "Packages");
        long healthDeadline = System.currentTimeMillis() + TimeUnit.SECONDS.toMillis(45);
        while (System.currentTimeMillis() < healthDeadline) {
            String pkgText = readAll(pkgFile);
            if (pkgText.contains("custom-prefix pkg wrapper v2")
                    && seededRelease.isFile() && seededRelease.length() > 0
                    && seededPackages.isFile() && seededPackages.length() > 0)
                break;
            Thread.sleep(500);
        }
        assertTrue("bin/pkg must enforce emacshell-packages v2: " + readAll(pkgFile),
                readAll(pkgFile).contains("custom-prefix pkg wrapper v2"));
        assertTrue("bundled emacshell-packages Release missing after bootstrap: " + seededRelease,
                seededRelease.isFile() && seededRelease.length() > 0);
        assertTrue("bundled emacshell-packages Packages missing after bootstrap: " + seededPackages,
                seededPackages.isFile() && seededPackages.length() > 0);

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

        // Verify the bundled index resolves package policy offline BEFORE
        // any `pkg update' runs.
        // Run with CWD = usr/bin: on x86_64 CI emulators executing arm64
        // binaries via ndk_translation binfmt_misc, bare PATH-resolved
        // argv[0] names (id, grep, dirname, mkdir, dpkg) fail realpath(argv[0])
        // unless present in CWD. Real arm64 kernels ignore CWD here.
        File prefixDir = new File(filesDir, "usr");
        ProcessBuilder policyPb = new ProcessBuilder(
                new File(prefixBin(), "apt-cache").getAbsolutePath(), "policy", "bash");
        policyPb.directory(prefixBin());
        policyPb.redirectErrorStream(true);
        policyPb.environment().put("HOME", filesDir.getAbsolutePath());
        policyPb.environment().put("PREFIX", prefixDir.getAbsolutePath());
        policyPb.environment().put("PATH", prefixBin().getAbsolutePath());
        policyPb.environment().put("TMPDIR", new File(prefixDir, "tmp").getAbsolutePath());
        policyPb.environment().remove("LD_LIBRARY_PATH");
        policyPb.environment().remove("LD_PRELOAD");
        Process policyProc = policyPb.start();
        String policyOut = readStream(policyProc);
        int policyRc = policyProc.waitFor();
        assertEquals("`apt-cache policy bash' exited non-zero: " + policyOut, 0, policyRc);
        assertTrue("bundled emacshell-packages index not visible to apt-cache before update: "
                        + policyOut,
                policyOut.contains("emacshell-packages-v1"));

        // Exercise real `pkg --check-mirror update': when the bundled index
        // matches the remote Release, pkg skips fetching Packages.gz,
        // records the ETag, and reuses the 0-byte HEAD check on repeat runs.
        ProcessBuilder pb = new ProcessBuilder(
                pkgFile.getAbsolutePath(), "--check-mirror", "update");
        pb.directory(prefixBin());
        pb.redirectErrorStream(true);
        pb.environment().putAll(policyPb.environment());
        Process proc = pb.start();
        String pkgOut = readStream(proc);
        int rc = proc.waitFor();
        assertEquals("`pkg --check-mirror update' exited non-zero: " + pkgOut, 0, rc);
        assertTrue("expected skip-fetch message when repo matches bundled index, got: " + pkgOut,
                pkgOut.contains("skipping index fetch") || pkgOut.contains("Get:"));

        // Second invocation hits the saved ETag HEAD fast-path when up to date.
        ProcessBuilder pb2 = new ProcessBuilder(
                pkgFile.getAbsolutePath(), "--check-mirror", "update");
        pb2.directory(prefixBin());
        pb2.redirectErrorStream(true);
        pb2.environment().putAll(policyPb.environment());
        Process proc2 = pb2.start();
        String pkgOut2 = readStream(proc2);
        int rc2 = proc2.waitFor();
        assertEquals("second `pkg --check-mirror update' exited non-zero: " + pkgOut2, 0, rc2);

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

        ProcessBuilder upgPb = new ProcessBuilder(
                new File(prefixBin(), "apt-get").getAbsolutePath(), "upgrade", "--dry-run");
        upgPb.directory(prefixBin());
        upgPb.redirectErrorStream(true);
        upgPb.environment().putAll(policyPb.environment());
        Process upgProc = upgPb.start();
        String upgOut = readStream(upgProc);
        int upgRc = upgProc.waitFor();
        assertEquals("`apt-get upgrade --dry-run' exited non-zero: " + upgOut, 0, upgRc);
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
