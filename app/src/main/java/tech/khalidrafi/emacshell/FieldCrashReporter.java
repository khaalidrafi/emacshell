package tech.khalidrafi.emacshell;

import android.content.Context;
import android.os.Build;

import com.termux.shared.logger.Logger;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.PrintWriter;
import java.io.StringWriter;

/**
 * FieldCrashReporter -- crash reports the Owner can read without the
 * app running.
 *
 * WHY (Owner report 2026-11-30, "Khalidmacs crashes at launch"): the
 * CI emulator installs and launches every produced APK and stays
 * green, while the app dies on the real device -- and NOTHING could
 * say WHY, because Termux's own crash report lands in the app's
 * PRIVATE files dir (files/crash/crash.log), which nobody can read
 * when the app refuses to start.  Chicken and egg.
 *
 * This reporter writes the SAME uncaught-exception report to the
 * app-scoped EXTERNAL files dir
 *
 *   /sdcard/Android/data/&lt;package&gt;/files/crash/crash-&lt;timestamp&gt;.log
 *
 * which any file manager (MIUI's own included) can open and share,
 * with no permission and no running app.  It is installed in
 * EmacshellApplication.onCreate AFTER Termux's CrashHandler and wraps
 * it: FIRST write the field report (Termux's handler chains straight
 * into the SYSTEM handler, whose KillApplicationHandler terminates
 * the process -- anything after that call never runs), THEN delegate
 * so Termux's private report, logcat entry and the system crash dialog
 * all behave exactly as before.
 *
 * Scope: Java-level crashes only.  A native crash (SIGSEGV in
 * libemacs.so and friends) never reaches any Java handler; those need
 * adb logcat on the device.
 */
public final class FieldCrashReporter {

    private static final String LOG_TAG = "FieldCrashReporter";

    /** Never instantiate; static install only. */
    private FieldCrashReporter() { }

    /**
     * Install the field reporter around whatever handler is current
     * (expected: Termux's CrashHandler from
     * TermuxCrashUtils.setCrashHandler).  Idempotent -- a second call
     * is a no-op.
     */
    public static void install(final Context context) {
        final Context app = context.getApplicationContext();
        final Thread.UncaughtExceptionHandler inner =
                Thread.getDefaultUncaughtExceptionHandler();
        if (inner instanceof Handler)
            return; /* already installed */
        Thread.setDefaultUncaughtExceptionHandler(new Handler(app, inner));
    }

    private static final class Handler
            implements Thread.UncaughtExceptionHandler {
        private final Context app;
        private final Thread.UncaughtExceptionHandler inner;

        Handler(Context app, Thread.UncaughtExceptionHandler inner) {
            this.app = app;
            this.inner = inner;
        }

        @Override
        public void uncaughtException(Thread thread, Throwable throwable) {
            /* Write the readable copy FIRST: inner (Termux) chains
             * into the system handler, which kills the process before
             * returning. */
            writeFieldReport(app, thread, throwable);
            inner.uncaughtException(thread, throwable);
        }
    }

    /** Write one report to the app-scoped external crash dir. */
    private static void writeFieldReport(Context app, Thread thread,
                                         Throwable throwable) {
        try {
            File dir = app.getExternalFilesDir("crash");
            if (dir == null)
                return; /* external storage unavailable; nothing to do */
            if (!dir.isDirectory() && !dir.mkdirs())
                return;
            String name = "crash-" + System.currentTimeMillis() + ".log";
            File out = new File(dir, name);
            try (FileOutputStream os = new FileOutputStream(out);
                 PrintWriter w = new PrintWriter(os)) {
                w.println("## Field crash report (readable without the app)");
                w.println();
                w.println("Package: " + app.getPackageName());
                w.println("Version: " + app.getPackageManager()
                        .getPackageInfo(app.getPackageName(), 0).versionName);
                w.println("Android: " + Build.VERSION.RELEASE
                        + " (SDK " + Build.VERSION.SDK_INT + ")");
                w.println("Device: " + Build.MANUFACTURER + " "
                        + Build.MODEL);
                w.println("Thread: " + thread);
                w.println();
                w.println("## Stacktrace");
                StringWriter sw = new StringWriter();
                throwable.printStackTrace(new PrintWriter(sw));
                w.print(sw.toString());
            }
            /* Also log the location loudly: logcat is the fallback for
             * anyone WITH adb. */
            Logger.logErrorExtended(LOG_TAG,
                    "Field crash report written to " + out
                            + " -- readable with any file manager");
        } catch (Exception e) {
            /* The crash handler must never throw; a failed report
             * write loses evidence, not the process. */
            Logger.logErrorExtended(LOG_TAG,
                    "Field crash report could not be written: "
                            + e.getMessage());
        }
    }
}
