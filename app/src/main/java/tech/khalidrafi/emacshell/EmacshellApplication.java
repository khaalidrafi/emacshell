package tech.khalidrafi.emacshell;

import android.app.Activity;
import android.app.Application;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.Manifest;
import android.os.Build;
import android.os.Environment;
import android.util.Log;

import com.termux.app.TermuxActivity;
import com.termux.app.TermuxInstaller;
import com.termux.shared.crash.TermuxCrashUtils;
import com.termux.shared.logger.Logger;
import com.termux.shared.packages.PermissionUtils;
import com.termux.shared.settings.preferences.TermuxAppSharedPreferences;
import com.termux.shared.termux.TermuxConstants;

import org.gnu.emacs.EmacsApplication;
import org.gnu.emacs.EmacsNative;

import tech.khalidrafi.emacshell.EmacshellUsageServer;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;

/**
 * Emacshell's merged Application class.
 *
 * One APK hosts two formerly separate apps: GNU Emacs (upstream
 * org.gnu.emacs.EmacsApplication) and Termux (upstream
 * com.termux.app.TermuxApplication).  Android allows exactly one
 * android:name per application, and neither upstream class can be
 * extended (EmacsApplication is final, and TermuxApplication's duties
 * alone would leave Emacs unstarted), so this class replicates both
 * onCreate() bodies verbatim in the order documented below.
 *
 * Ordering contract (mirrors both upstream classes):
 *
 *   1. Termux crash handler FIRST, so that any later failure produces a
 *      Termux-style crash report instead of a bare logcat line.
 *   2. Termux log level (from shared preferences).
 *   3. Emacs native thread setup, APK file name and dump file location,
 *      exactly as EmacsApplication.onCreate() does them; EmacsActivity
 *      relies on all three being done before it starts Emacs.
 *   4. First-boot init files, before any activity exists (Emacs loads
 *      ~/.emacs.d/init.el during startup and must not race us).
 *   5. Bootstrap + (distro flavor) Alpine rootfs staging, deferred until
 *      the first activity resumes; see onActivityResumed.
 *   6. The usage bridge (EmacshellUsageServer): a token-gated loopback
 *      server through which the Emacs inside this app reads Android
 *      Usage Access natively (org-activity's StayFree-parity path).
 */
public final class EmacshellApplication extends Application
        implements Application.ActivityLifecycleCallbacks {

    private static final String LOG_TAG = "EmacshellApplication";

    /** The one build-generated loose asset under assets/emacshell/
     * that installs as a site-lisp control file (see
     * installSiteLispAssets).  The COMPLETE-branding flag
     * (-Papp.brandName, Owner order, Discord 2026-12-05) ships the
     * brand string to the Elisp layer the same way: the site-lisp
     * commands (emacshell.el: `emacshell-brand-name') read it at
     * load time, so every user-visible in-Emacs name carries the
     * build's brand.  Absent without the property, like the pack
     * list. */
    private static final String PACK_LIST_CONTROL_FILE = "auto-load-packs";

    /** The brand-name control file (see PACK_LIST_CONTROL_FILE). */
    private static final String BRAND_CONTROL_FILE = "brand-name";

    /** Set once the bootstrap kick-off happened for this process. */
    private boolean mBootstrapStarted;

    /** True while TermuxActivity is between onResume/onPause. */
    private boolean mTermuxActivityResumed;

    @Override
    public void onCreate() {
        super.onCreate();

        /* --- Termux half (mirrors com.termux.app.TermuxApplication) --- */
        TermuxCrashUtils.setCrashHandler(this);
        /* Field-crash copy (see FieldCrashReporter): Termux's report
           lands in the private files dir, unreadable when the app
           cannot start; this one goes to the app-scoped EXTERNAL
           files dir where any file manager can read it.  Installed
           immediately after Termux's handler, before anything below
           can crash. */
        FieldCrashReporter.install(this);
        setLogLevel();

        /* --- Emacshell storage-setup receiver ---

           Upstream termux-setup-storage broadcasts
           <pkg>.app.reload_style and relies on TermuxActivity's
           context-registered receiver, which only exists while the
           terminal is VISIBLE.  In emacshell the user normally lives in
           Emacs, so that broadcast silently died and no ~/storage
           symlinks were ever created.  This process-lifetime receiver
           (registered from the Application, so alive whenever Emacs or
           any terminal is) closes that gap.  Dynamic receivers are not
           subject to the Android 8+ implicit-broadcast ban that would
           block a manifest-declared one. */
        registerStorageSetupReceiver();

        /* --- Emacs half (mirrors org.gnu.emacs.EmacsApplication, which
              is final and cannot be extended; see the class comment) --- */
        EmacsNative.setupSystemThread();
        EmacsApplication.apkFileName = findApkFile();
        EmacsApplication.findDumpFile(this);

        /* --- Emacshell glue --- */
        installUserInitFiles();
        installVendoredPackages();

        /* --- org-activity usage bridge (loopback, token-gated; see
               EmacshellUsageServer) --- */
        EmacshellUsageServer.start(this);

        /* --- feature bridge: the generic Elisp-to-Android channel
               (Owner order 2026-11-30).  Feature modules contribute
               handlers by shipping a one-line asset
               feature-bridge/<name> with their handler class name;
               the app starts the loopback server (HOME files
               emacshell-bridge-port/-secret) whenever any feature
               did.  See FeatureBridgeServer + FEATURES.md. */
        startFeatureBridge();

        /* If a prefix already exists (upgrade from an earlier APK), ensure
           its apt sources.list and dpkg status are healthy in the
           background without waiting for an interactive shell/Emacs hook. */
        TermuxInstaller.ensureExistingPrefixHealthyAsync(this);

        /* TermuxInstaller.setupBootstrapIfNeeded needs an Activity for
           its progress and error dialogs, so the bootstrap is started
           when the first activity resumes.  That is always EmacsActivity,
           the single launcher of both flavors. */
        registerActivityLifecycleCallbacks(this);
    }

    /**
     * Load the log level from shared preferences and apply it to the
     * Termux Logger, exactly as TermuxApplication.setLogLevel() does.
     */
    private void setLogLevel() {
        TermuxAppSharedPreferences preferences =
                TermuxAppSharedPreferences.build(getApplicationContext());
        if (preferences == null)
            return;
        preferences.setLogLevel(null, preferences.getLogLevel());
        Logger.logDebug("Starting Application");
    }

    /**
     * Replication of the private EmacsApplication.getApkFile(): the name
     * of the APK file backing this installation, or "" if it could not
     * be ascertained.  Uses getPackageName() rather than the upstream
     * hard-coded "org.gnu.emacs"; see scripts/patch-emacs-java.py for
     * the same change inside the Emacs sources themselves.
     */
    @SuppressWarnings("deprecation")
    private String findApkFile() {
        PackageManager manager;
        ApplicationInfo info;

        manager = getPackageManager();

        try {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU)
                info = manager.getApplicationInfo(getPackageName(), 0);
            else
                info = manager.getApplicationInfo(getPackageName(),
                        PackageManager.ApplicationInfoFlags.of(0));

            /* Return an empty string upon failure, as upstream does. */
            if (info.sourceDir != null)
                return info.sourceDir;
        } catch (Exception e) {
            /* Fall through. */
        }
        return "";
    }

    /**
     * Write files/.emacs.d/{early-init,init}.el from the bundled assets
     * if (and only if) they are not present.  After the first boot these
     * files belong to the user and are never touched again, so upgrading
     * emacshell never clobbers user configuration.
     *
     * This runs synchronously in onCreate(): the files are a few KiB and
     * EmacsActivity would otherwise be able to start Emacs before the
     * init files land (it reads them during startup).
     */
    private void installUserInitFiles() {
        /* HOME on the Android port of Emacs is the app's files dir. */
        File emacsD = new File(getFilesDir(), ".emacs.d");
        if (!emacsD.isDirectory() && !emacsD.mkdirs()) {
            Logger.logError(LOG_TAG, "Cannot create " + emacsD
                    + "; first-boot init files not installed");
            return;
        }
        installAssetIfAbsent("emacshell/early-init.el",
                new File(emacsD, "early-init.el"));
        installAssetIfAbsent("emacshell/init.el",
                new File(emacsD, "init.el"));
    }

    /** Copy one asset to dst unless dst already exists (atomic rename). */
    private void installAssetIfAbsent(String asset, File dst) {
        if (dst.exists())
            return;
        File tmp = new File(dst.getParentFile(), dst.getName() + ".new");
        try (InputStream in = getAssets().open(asset);
             OutputStream out = new FileOutputStream(tmp)) {
            byte[] buffer = new byte[8192];
            int n;
            while ((n = in.read(buffer)) > 0)
                out.write(buffer, 0, n);
            out.flush();
            if (!tmp.renameTo(dst))
                throw new IOException("rename of " + tmp + " failed");
            Logger.logInfo(LOG_TAG, "Installed " + dst);
        } catch (IOException e) {
            tmp.delete();
            Logger.logErrorExtended(LOG_TAG,
                    "Failed to install " + dst + ": " + e.getMessage());
        }
    }

    /**
     * Copy one asset to dst, REPLACING any previous version (atomic
     * rename).  Used for build-generated control files that must
     * upgrade with the app (auto-load-packs) -- unlike the
     * user-owned early-init.el/init.el, which are installed only if
     * absent.
     */
    /** Delete dir and everything under it, best effort. */
    private static void deleteRecursively(File dir) {
        File[] entries = dir.listFiles();
        if (entries != null)
            for (File entry : entries) {
                if (entry.isDirectory())
                    deleteRecursively(entry);
                else
                    entry.delete();
            }
        dir.delete();
    }

    private void installAssetControlFile(String asset, File dst) {
        File tmp = new File(dst.getParentFile(), dst.getName() + ".new");
        try (InputStream in = getAssets().open(asset);
             OutputStream out = new FileOutputStream(tmp)) {
            byte[] buffer = new byte[8192];
            int n;
            while ((n = in.read(buffer)) > 0)
                out.write(buffer, 0, n);
            out.flush();
            if (!tmp.renameTo(dst))
                throw new IOException("rename of " + tmp + " failed");
            Logger.logInfo(LOG_TAG, "Installed " + dst);
        } catch (IOException e) {
            tmp.delete();
            Logger.logErrorExtended(LOG_TAG,
                    "Failed to install " + dst + ": " + e.getMessage());
        }
    }

    /* ------------------------------------------------------------------ */
    /* Vendored Elisp packages (site-lisp).                                */
    /* ------------------------------------------------------------------ */

    /**
     * Site-lisp packages shipped as app code (never user config).
     *
     * DISCOVERY IS DYNAMIC (Owner order 2026-11-29): every DIRECTORY
     * directly under the merged assets/emacshell/ tree becomes a
     * site-lisp package.  The base app therefore bundles only its own
     * glue (emacshell: M-x termux, apt repair); feature modules (see
     * FEATURES.md) and personalized downstream builders contribute
     * additional packages purely by shipping asset directories -- no
     * Java change needed.  Plain FILES at that level (currently
     * early-init.el, init.el) are not site-lisp packages and are
     * skipped.
     *
     * THE PORT'S OWN SITE-LISP CONTRACT (Owner order 2026-12-01): the
     * app installs every package's files FLAT into files/site-lisp/,
     * the Android port's site-lisp directory, which the port itself
     * puts on load-path (android.c android_site_load_path; it was
     * visible on load-path in emulator run 46686465335 while the
     * app-installed .emacs.d/site-lisp dirs never loaded).  The old
     * EMACSLOADPATH mechanism NEVER WORKED: the variable set here in
     * onCreate never reached the native Emacs's elisp-visible
     * environment, so site-start.el never loaded and no marker ever
     * printed (the 0.1.4 trains' red launch gates).  Flat file names
     * across all packages must stay unique.
     *
     * These files are re-installed on every boot: upgrading the app
     * upgrades them.  User edits to these files have no promise of
     * survival; local customization goes into the user-owned init.el
     * instead (see README).
     */
    private void installVendoredPackages() {
        /* The port's site-lisp directory, on load-path by the port's
           own contract -- no environment variable needed. */
        File siteLisp = new File(getFilesDir(), "site-lisp");
        /* Legacy layout from versions before 2026-12-01
           (files/.emacs.d/site-lisp/<name>/): only ever held
           app-installed packages that never loaded.  Remove it so no
           stale copy shadows the real one. */
        File legacy = new File(
                new File(getFilesDir(), ".emacs.d"), "site-lisp");
        if (legacy.isDirectory())
            deleteRecursively(legacy);
        if (!siteLisp.isDirectory() && !siteLisp.mkdirs()) {
            Logger.logError(LOG_TAG, "Cannot create " + siteLisp);
            return;
        }
        String[] assetEntries;
        try {
            assetEntries = getAssets().list("emacshell");
        } catch (IOException e) {
            Logger.logErrorExtended(LOG_TAG,
                    "Cannot list assets/emacshell: " + e.getMessage());
            return;
        }
        if (assetEntries == null || assetEntries.length == 0)
            return;
        for (String name : assetEntries) {
            String assetDir = "emacshell/" + name;
            /* Classify the entry: a loose FILE at this level is a
               control file, not a package.  AssetManager.list()
               returns an empty array both for plain files and for
               empty directories; only a plain file can be opened. */
            String[] entries = null;
            boolean looseFile = false;
            try {
                entries = getAssets().list(assetDir);
                if (entries.length == 0) {
                    try {
                        getAssets().open(assetDir).close();
                        looseFile = true;
                    } catch (IOException notAPlainFile) {
                        /* An empty directory: installs nothing. */
                    }
                }
            } catch (IOException e) {
                continue;
            }
            if (looseFile) {
                /* Build-generated CONTROL FILES (re-installed on
                   every boot so they upgrade with the app, unlike
                   the user-owned early-init.el/init.el).  They
                   land in the port's site-lisp directory next to
                   the package files, where the Elisp layer reads
                   them: the auto-load pack list (-Papp.autoLoadPacks,
                   read by emacshell-personalize.el) and the brand
                   name (-Papp.brandName, read by emacshell.el).  Any
                   other loose file at this level is handled
                   elsewhere (early-init.el, init.el) or not at
                   all. */
                if (PACK_LIST_CONTROL_FILE.equals(name)
                    || BRAND_CONTROL_FILE.equals(name)) {
                    installAssetControlFile(assetDir,
                            new File(siteLisp, name));
                }
                continue;
            }
            /* Only directories are site-lisp packages, installed
               FLAT: every file in the package lands directly in
               files/site-lisp/ so the port's load-path entry finds
               them all. */
            if (entries == null)
                continue;
            installAssetDirFlat(assetDir, siteLisp);
        }
    }

    /** Install every file under assetDir directly into dst (flat). */
    private void installAssetDirFlat(String assetDir, File dst) {
        String[] entries;
        try {
            entries = getAssets().list(assetDir);
        } catch (IOException e) {
            Logger.logErrorExtended(LOG_TAG,
                    "Cannot list " + assetDir + ": " + e.getMessage());
            return;
        }
        if (entries == null)
            return;
        for (String entry : entries) {
            String childAsset = assetDir + "/" + entry;
            String[] children = null;
            try {
                children = getAssets().list(childAsset);
            } catch (IOException e) {
                continue;
            }
            if (children != null && children.length > 0)
                /* A subdirectory: recurse (also flat). */
                installAssetDirFlat(childAsset, dst);
            else
                installAssetControlFile(childAsset,
                        new File(dst, entry));
        }
    }

    /** Recursively copy an asset directory to dst (plain overwrite). */
    private void installAssetDirRecursive(String assetDir, File dst) {
        try {
            String[] entries = getAssets().list(assetDir);
            if (entries == null)
                return;
            for (String entry : entries) {
                String childAsset = assetDir + "/" + entry;
                File childDst = new File(dst, entry);
                if (getAssets().list(childAsset).length == 0) {
                    /* Leaf file: copy verbatim (overwrite, app-owned). */
                    try (InputStream in = getAssets().open(childAsset);
                         OutputStream out = new FileOutputStream(childDst)) {
                        byte[] buffer = new byte[8192];
                        int n;
                        while ((n = in.read(buffer)) > 0)
                            out.write(buffer, 0, n);
                    }
                } else {
                    if (!childDst.isDirectory() && !childDst.mkdirs()) {
                        Logger.logError(LOG_TAG,
                                "Cannot create " + childDst);
                        continue;
                    }
                    installAssetDirRecursive(childAsset, childDst);
                }
            }
        } catch (IOException e) {
            Logger.logErrorExtended(LOG_TAG,
                    "Failed to install vendored package assets: "
                            + e.getMessage());
        }
    }

    /**
     * Instantiate every registered feature-bridge handler from the
     * merged assets (feature-bridge/<name> files, one FQCN per
     * file) and start the loopback server when at least one exists.
     * A feature built without its flag contributes no asset, so no
     * handler and no bridge port on the base app -- degradation by
     * construction, like every feature mechanism here.
     */
    private void startFeatureBridge() {
        FeatureBridgeServer bridge = new FeatureBridgeServer(this);
        try {
            String[] names = getAssets().list("feature-bridge");
            if (names != null) {
                for (String name : names) {
                    String fqcn = readAssetOneLine("feature-bridge/" + name);
                    if (fqcn == null)
                        continue;
                    Class<?> cls = Class.forName(fqcn);
                    FeatureBridge handler = (FeatureBridge)
                            cls.getConstructor(Context.class)
                                    .newInstance(this);
                    bridge.register(handler);
                    Logger.logInfo(LOG_TAG,
                            "feature bridge: " + handler.name()
                                    + " (" + fqcn + ")");
                }
            }
        } catch (Exception e) {
            Logger.logErrorExtended(LOG_TAG,
                    "feature bridge discovery failed: " + e.getMessage());
        }
        if (bridge.hasFeatures())
            bridge.start();
    }

    /** Read an asset and return its first non-empty line, or null. */
    private String readAssetOneLine(String asset) {
        try (java.io.BufferedReader in = new java.io.BufferedReader(
                new java.io.InputStreamReader(getAssets().open(asset),
                        java.nio.charset.StandardCharsets.UTF_8))) {
            String line;
            while ((line = in.readLine()) != null) {
                line = line.trim();
                if (!line.isEmpty() && !line.startsWith("#"))
                    return line;
            }
            return null;
        } catch (java.io.IOException e) {
            return null;
        }
    }

    /* ------------------------------------------------------------------ */
    /* Storage setup (termux-setup-storage).                               */
    /* ------------------------------------------------------------------ */

    private void registerStorageSetupReceiver() {
        IntentFilter filter = new IntentFilter();
        filter.addAction(TermuxConstants.TERMUX_APP.TERMUX_ACTIVITY.ACTION_RELOAD_STYLE);
        registerReceiver(new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null)
                    return;
                if (!"storage".equals(intent.getStringExtra(
                        TermuxConstants.TERMUX_APP.TERMUX_ACTIVITY.EXTRA_RELOAD_STYLE)))
                    return;

                /* TermuxActivity handles the broadcast itself (permission
                   dialog + symlinks) whenever its own receiver is
                   registered; never do the work twice. */
                if (mTermuxActivityResumed)
                    return;

                Logger.logInfo(LOG_TAG,
                        "termux-setup-storage request received (TermuxActivity not visible)");
                if (hasStoragePermission()) {
                    /* Permission already there: finish the job right here,
                       no UI needed.  Symlinks land in the shared ~ (the
                       files dir), so Emacs sees ~/storage immediately. */
                    TermuxInstaller.setupStorageSymlinks(EmacshellApplication.this);
                } else {
                    /* Runtime permission dialog needs an Activity.  Launch
                       TermuxActivity with the storage action; its
                       onResume sees the action, requests the permission,
                       and onRequestPermissionsResult creates the
                       symlinks (see TermuxActivity's launch-intent
                       handling). */
                    Intent activity = new Intent(EmacshellApplication.this,
                            TermuxActivity.class);
                    activity.setAction(
                            TermuxConstants.TERMUX_APP.TERMUX_ACTIVITY.ACTION_REQUEST_PERMISSIONS);
                    activity.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    startActivity(activity);
                }
            }
        }, filter);
    }

    private boolean hasStoragePermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                && Environment.isExternalStorageManager()) {
            return true;
        }
        return PermissionUtils.checkPermission(this,
                Manifest.permission.WRITE_EXTERNAL_STORAGE);
    }

    /* ------------------------------------------------------------------ */
    /* Bootstrap and distro rootfs staging.                                */
    /* ------------------------------------------------------------------ */

    @Override
    public synchronized void onActivityResumed(Activity activity) {
        mTermuxActivityResumed = activity instanceof TermuxActivity;

        if (mBootstrapStarted)
            return;
        mBootstrapStarted = true;

        /* setupBootstrapIfNeeded itself spawns the worker thread that
           does the heavy extraction; the ProgressDialog it shows and the
           error dialogs run on this (UI) thread, which is why an
           Activity was required in the first place. */
        Logger.logInfo(LOG_TAG, "First activity resumed; starting bootstrap setup");
        TermuxInstaller.setupBootstrapIfNeeded(activity,
                this::onBootstrapInstalled);
    }

    /**
     * Runs on the UI thread once the Termux prefix is usable.  For the
     * distro flavor this is where the bundled Alpine rootfs gets staged
     * into the prefix for proot-distro; the termux flavor is done.
     */
    private void onBootstrapInstalled() {
        /* Flavor detection by applicationId suffix rather than
           BuildConfig: the id is the single source of truth that the
           bootstrap binaries themselves are compiled against, and it is
           what the distro/termux flavor split keys on everywhere else
           (manifest placeholders, TermuxConstants). */
        if (!getPackageName().endsWith(".distro"))
            return;

        new Thread(() -> {
            try {
                DistroRootfsStager.stage(EmacshellApplication.this);
            } catch (Exception e) {
                Logger.logErrorExtended(LOG_TAG,
                        "Failed to stage Alpine rootfs: " + Log.getStackTraceString(e));
            }
        }, "emacshell-rootfs").start();
    }

    /* Remaining ActivityLifecycleCallbacks: mostly unused; onPause
       clears the TermuxActivity-visibility flag kept for the storage
       receiver above. */
    @Override public void onActivityCreated(Activity activity,
                                            android.os.Bundle savedInstanceState) { }
    @Override public void onActivityStarted(Activity activity) { }
    @Override public void onActivityPaused(Activity activity) {
        if (activity instanceof TermuxActivity)
            mTermuxActivityResumed = false;
    }
    @Override public void onActivityStopped(Activity activity) { }
    @Override public void onActivitySaveInstanceState(Activity activity,
                                                      android.os.Bundle outState) { }
    @Override public void onActivityDestroyed(Activity activity) { }
}
