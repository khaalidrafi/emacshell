package com.termux.app;

import android.app.Activity;
import android.app.AlertDialog;
import android.app.ProgressDialog;
import android.content.Context;
import android.os.Environment;
import android.system.Os;
import android.util.Pair;
import android.view.WindowManager;

import com.termux.R;
import com.termux.app.utils.CrashUtils;
import com.termux.shared.file.FileUtils;
import com.termux.shared.file.TermuxFileUtils;
import com.termux.shared.interact.MessageDialogUtils;
import com.termux.shared.logger.Logger;
import com.termux.shared.markdown.MarkdownUtils;
import com.termux.shared.models.ExecutionCommand;
import com.termux.shared.models.errors.Error;
import com.termux.shared.packages.PackageUtils;
import com.termux.shared.shell.TermuxShellEnvironmentClient;
import com.termux.shared.shell.TermuxTask;
import com.termux.shared.termux.TermuxConstants;
import com.termux.shared.termux.TermuxUtils;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.nio.ByteBuffer;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

import static com.termux.shared.termux.TermuxConstants.TERMUX_PREFIX_DIR;
import static com.termux.shared.termux.TermuxConstants.TERMUX_PREFIX_DIR_PATH;
import static com.termux.shared.termux.TermuxConstants.TERMUX_STAGING_PREFIX_DIR;
import static com.termux.shared.termux.TermuxConstants.TERMUX_STAGING_PREFIX_DIR_PATH;

/**
 * Install the Termux bootstrap packages if necessary by following the below steps:
 * <p/>
 * (1) If $PREFIX already exist, assume that it is correct and be done. Note that this relies on that we do not create a
 * broken $PREFIX directory below.
 * <p/>
 * (2) A progress dialog is shown with "Installing..." message and a spinner.
 * <p/>
 * (3) A staging directory, $STAGING_PREFIX, is cleared if left over from broken installation below.
 * <p/>
 * (4) The zip file is loaded from a shared library.
 * <p/>
 * (5) The zip, containing entries relative to the $PREFIX, is is downloaded and extracted by a zip input stream
 * continuously encountering zip file entries:
 * <p/>
 * (5.1) If the zip entry encountered is SYMLINKS.txt, go through it and remember all symlinks to setup.
 * <p/>
 * (5.2) For every other zip entry, extract it into $STAGING_PREFIX and set execute permissions if necessary.
 */
/* Emacshell: opened up from package-private so that
   tech.khalidrafi.emacshell.EmacshellApplication can start the
   bootstrap installation when the first EmacsActivity resumes. */
public final class TermuxInstaller {

    private static final String LOG_TAG = "TermuxInstaller";
    private static final AtomicBoolean sPrefixHealthChecked = new AtomicBoolean(false);
    private static final Object sPrefixHealthLock = new Object();

    /** Performs bootstrap setup if necessary. */
    public static void setupBootstrapIfNeeded(final Activity activity, final Runnable whenDone) {
        String bootstrapErrorMessage;
        Error filesDirectoryAccessibleError;

        // This will also call Context.getFilesDir(), which should ensure that termux files directory
        // is created if it does not already exist
        filesDirectoryAccessibleError = TermuxFileUtils.isTermuxFilesDirectoryAccessible(activity, true, true);
        boolean isFilesDirectoryAccessible = filesDirectoryAccessibleError == null;

        // Termux can only be run as the primary user (device owner) since only that
        // account has the expected file system paths. Verify that:
        if (!PackageUtils.isCurrentUserThePrimaryUser(activity)) {
            bootstrapErrorMessage = activity.getString(R.string.bootstrap_error_not_primary_user_message, MarkdownUtils.getMarkdownCodeForString(TERMUX_PREFIX_DIR_PATH, false));
            Logger.logError(LOG_TAG, "isFilesDirectoryAccessible: " + isFilesDirectoryAccessible);
            Logger.logError(LOG_TAG, bootstrapErrorMessage);
            sendBootstrapCrashReportNotification(activity, bootstrapErrorMessage);
            MessageDialogUtils.exitAppWithErrorMessage(activity,
                activity.getString(R.string.bootstrap_error_title),
                bootstrapErrorMessage);
            return;
        }

        if (!isFilesDirectoryAccessible) {
            bootstrapErrorMessage = Error.getMinimalErrorString(filesDirectoryAccessibleError) + "\nTERMUX_FILES_DIR: " + MarkdownUtils.getMarkdownCodeForString(TermuxConstants.TERMUX_FILES_DIR_PATH, false);
            Logger.logError(LOG_TAG, bootstrapErrorMessage);
            sendBootstrapCrashReportNotification(activity, bootstrapErrorMessage);
            MessageDialogUtils.showMessage(activity,
                activity.getString(R.string.bootstrap_error_title),
                bootstrapErrorMessage, null);
            return;
        }

        // If prefix directory exists, even if its a symlink to a valid directory and symlink is not broken/dangling
        if (FileUtils.directoryFileExists(TERMUX_PREFIX_DIR_PATH, true)) {
            File[] PREFIX_FILE_LIST =  TERMUX_PREFIX_DIR.listFiles();
            // If prefix directory is empty or only contains the tmp directory
            if(PREFIX_FILE_LIST == null || PREFIX_FILE_LIST.length == 0 || (PREFIX_FILE_LIST.length == 1 && TermuxConstants.TERMUX_TMP_PREFIX_DIR_PATH.equals(PREFIX_FILE_LIST[0].getAbsolutePath()))) {
                Logger.logInfo(LOG_TAG, "The termux prefix directory \"" + TERMUX_PREFIX_DIR_PATH + "\" exists but is empty or only contains the tmp directory.");
            } else {
                ensureExistingPrefixHealthyAsync(activity.getApplicationContext());
                whenDone.run();
                return;
            }
        } else if (FileUtils.fileExists(TERMUX_PREFIX_DIR_PATH, false)) {
            Logger.logInfo(LOG_TAG, "The termux prefix directory \"" + TERMUX_PREFIX_DIR_PATH + "\" does not exist but another file exists at its destination.");
        }

        final ProgressDialog progress = ProgressDialog.show(activity, null, activity.getString(R.string.bootstrap_installer_body), true, false);
        new Thread() {
            @Override
            public void run() {
                try {
                    Logger.logInfo(LOG_TAG, "Installing " + TermuxConstants.TERMUX_APP_NAME + " bootstrap packages.");

                    Error error;

                    // Delete prefix staging directory or any file at its destination
                    error = FileUtils.deleteFile("termux prefix staging directory", TERMUX_STAGING_PREFIX_DIR_PATH, true);
                    if (error != null) {
                        showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(error));
                        return;
                    }

                    // Delete prefix directory or any file at its destination
                    error = FileUtils.deleteFile("termux prefix directory", TERMUX_PREFIX_DIR_PATH, true);
                    if (error != null) {
                        showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(error));
                        return;
                    }

                    // Create prefix staging directory if it does not already exist and set required permissions
                    error = TermuxFileUtils.isTermuxPrefixStagingDirectoryAccessible(true, true);
                    if (error != null) {
                        showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(error));
                        return;
                    }

                    // Create prefix directory if it does not already exist and set required permissions
                    error = TermuxFileUtils.isTermuxPrefixDirectoryAccessible(true, true);
                    if (error != null) {
                        showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(error));
                        return;
                    }

                    Logger.logInfo(LOG_TAG, "Extracting bootstrap zip to prefix staging directory \"" + TERMUX_STAGING_PREFIX_DIR_PATH + "\".");

                    final byte[] buffer = new byte[8096];
                    final List<Pair<String, String>> symlinks = new ArrayList<>(50);

                    // Stream the bootstrap zip straight off the shared
                    // library's .rodata via a direct ByteBuffer.  The
                    // v0.1.5 heap-copy of the whole zip (~100 MB byte[])
                    // is what exhausted the heap on low-RAM devices
                    // (Redmi 8A class) during first-boot extraction.
                    final ByteBuffer zipBytes = loadZipBytes();
                    try (ZipInputStream zipInput = new ZipInputStream(new ByteBufferInputStream(zipBytes))) {
                        ZipEntry zipEntry;
                        while ((zipEntry = zipInput.getNextEntry()) != null) {
                            if (zipEntry.getName().equals("SYMLINKS.txt")) {
                                BufferedReader symlinksReader = new BufferedReader(new InputStreamReader(zipInput));
                                String line;
                                while ((line = symlinksReader.readLine()) != null) {
                                    String[] parts = line.split("←");
                                    if (parts.length != 2)
                                        throw new RuntimeException("Malformed symlink line: " + line);
                                    String oldPath = parts[0];
                                    String newPath = TERMUX_STAGING_PREFIX_DIR_PATH + "/" + parts[1];
                                    symlinks.add(Pair.create(oldPath, newPath));

                                    error = ensureDirectoryExists(new File(newPath).getParentFile());
                                    if (error != null) {
                                        showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(error));
                                        return;
                                    }
                                }
                            } else {
                                String zipEntryName = zipEntry.getName();
                                File targetFile = new File(TERMUX_STAGING_PREFIX_DIR_PATH, zipEntryName);
                                boolean isDirectory = zipEntry.isDirectory();

                                error = ensureDirectoryExists(isDirectory ? targetFile : targetFile.getParentFile());
                                if (error != null) {
                                    showBootstrapErrorDialog(activity, whenDone, Error.getErrorMarkdownString(error));
                                    return;
                                }

                                if (!isDirectory) {
                                    try (FileOutputStream outStream = new FileOutputStream(targetFile)) {
                                        int readBytes;
                                        while ((readBytes = zipInput.read(buffer)) != -1)
                                            outStream.write(buffer, 0, readBytes);
                                    }
                                    if (zipEntryName.startsWith("bin/") || zipEntryName.startsWith("libexec") ||
                                        zipEntryName.startsWith("lib/apt/apt-helper") || zipEntryName.startsWith("lib/apt/methods") ||
                                        zipEntryName.equals("etc/termux/bootstrap/termux-bootstrap-second-stage.sh")) {
                                        //noinspection OctalInteger
                                        Os.chmod(targetFile.getAbsolutePath(), 0700);
                                    }
                                }
                            }
                        }
                    }

                    if (symlinks.isEmpty())
                        throw new RuntimeException("No SYMLINKS.txt encountered");
                    for (Pair<String, String> symlink : symlinks) {
                        Os.symlink(symlink.first, symlink.second);
                    }

                    Logger.logInfo(LOG_TAG, "Moving termux prefix staging to prefix directory.");

                    if (!TERMUX_STAGING_PREFIX_DIR.renameTo(TERMUX_PREFIX_DIR)) {
                        throw new RuntimeException("Moving termux prefix staging to prefix directory failed");
                    }

                    // Emacshell: point apt at the app's own custom-prefix
                    // repository -- UNCONDITIONALLY, so a fresh install
                    // is ready to `pkg install' the moment the prefix
                    // lands (Owner order 2026-11-26).  The bootstrap's
                    // apt package ships a sources.list naming the
                    // UPSTREAM termux-main repo, whose packages are
                    // com.termux-prefixed and cannot be unpacked under
                    // this applicationId (dpkg dies with "error
                    // creating directory './data/data/com.termux':
                    // Permission denied").  packages.yml in the
                    // emacshell repo publishes the same packages
                    // rebuilt for this prefix under the
                    // emacshell-packages release tags (the
                    // apt-<flavor>-v1 tags were retired 2026-11-25).
                    fixAptSourcesList();

                    // Run Termux bootstrap second stage.
                    String termuxBootstrapSecondStageFile = TERMUX_PREFIX_DIR_PATH + "/etc/termux/bootstrap/termux-bootstrap-second-stage.sh";
                    if (!FileUtils.fileExists(termuxBootstrapSecondStageFile, false)) {
                        Logger.logInfo(LOG_TAG, "Not running Termux bootstrap second stage since script not found at \"" + termuxBootstrapSecondStageFile + "\" path.");
                    } else {
                        if (!FileUtils.fileExists(TermuxConstants.TERMUX_BIN_PREFIX_DIR_PATH + "/bash", true)) {
                            Logger.logInfo(LOG_TAG, "Not running Termux bootstrap second stage since bash not found.");
                        }
                        Logger.logInfo(LOG_TAG, "Running Termux bootstrap second stage.");

                        ExecutionCommand executionCommand = new ExecutionCommand(-1,
                            termuxBootstrapSecondStageFile, null, null,
                            null, true, false);
                        executionCommand.commandLabel = "Termux Bootstrap Second Stage Command";
                        executionCommand.backgroundCustomLogLevel = Logger.LOG_LEVEL_NORMAL;
                        TermuxTask termuxTask = TermuxTask.execute(activity, executionCommand, null, new TermuxShellEnvironmentClient(), true);
                        if (termuxTask == null || !executionCommand.isSuccessful() || executionCommand.resultData.exitCode != 0) {
                            // Generate debug report before deleting broken prefix directory to get `stat` info at time of failure.
                            showBootstrapErrorDialog(activity, whenDone, MarkdownUtils.getMarkdownCodeForString(executionCommand.toString(), true));

                            // Delete prefix directory as otherwise when app is restarted, the broken prefix directory would be used and logged into.
                            error = FileUtils.deleteFile("termux prefix directory", TERMUX_PREFIX_DIR_PATH, true);
                            if (error != null)
                                Logger.logErrorExtended(LOG_TAG, error.toString());
                            return;
                        }
                    }

                    // Ensure pkg / termux-change-repo / mirrors never rotate back
                    // onto upstream com.termux mirrors, clean up dpkg-scanpackages
                    // and dpkg-perl if an older bootstrap left them installed,
                    // and seed the bundled emacshell-packages index so pkg works
                    // without fetching when no newer repo release exists.
                    ensurePkgToolsAndMirrorsHealthy(activity.getApplicationContext());
                    purgePoisonedDpkgSubpackages(activity.getApplicationContext());
                    seedBundledAptRepoIndex(activity.getApplicationContext());

                    Logger.logInfo(LOG_TAG, "Bootstrap packages installed successfully.");
                    activity.runOnUiThread(whenDone);

                } catch (final Exception e) {
                    showBootstrapErrorDialog(activity, whenDone, Logger.getStackTracesMarkdownString(null, Logger.getStackTracesStringArray(e)));

                } finally {
                    activity.runOnUiThread(() -> {
                        try {
                            progress.dismiss();
                        } catch (RuntimeException e) {
                            // Activity already dismissed - ignore.
                        }
                    });
                }
            }
        }.start();
    }

    private static String getEmacshellRepoTag() {
        String flavor = TermuxConstants.TERMUX_PACKAGE_NAME.endsWith(".distro") ? "distro" : "termux";
        return "termux".equals(flavor)
            ? "emacshell-packages-v1"
            : "emacshell-packages-" + flavor + "-v1";
    }

    /**
     * Emacshell: make $PREFIX/etc/apt/sources.list point at the app's
     * own repository (the emacshell-packages release) at the moment
     * the prefix lands.  Upstream mirrors and any other non-emacshell
     * deb lines (including the 40+ community mirrors that upstream `pkg'
     * can write into sources.list) serve com.termux-prefixed packages
     * that fail to unpack under this applicationId.  Returns true if any
     * upstream/retired repository entry was disabled.
     */
    private static boolean fixAptSourcesList() {
        boolean staleReplaced = false;
        try {
            File sources = new File(TERMUX_PREFIX_DIR_PATH, "etc/apt/sources.list");
            String repoTag = getEmacshellRepoTag();
            String repoLine = "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/"
                + repoTag + " ./";
            StringBuilder out = new StringBuilder();
            boolean repoLinePresent = false;
            if (sources.isFile()) {
                // BufferedReader over an InputStreamReader (not
                // java.nio.file.Files.newBufferedReader, which is API 26+;
                // the api-21 variant floor is API 24 and the raised
                // NoSuchMethodError is an Error, so the try/catch below
                // would NOT stop it from killing the bootstrap thread).
                try (BufferedReader reader = new BufferedReader(
                        new InputStreamReader(new FileInputStream(sources), "UTF-8"))) {
                    String line;
                    while ((line = reader.readLine()) != null) {
                        String trimmed = line.trim();
                        boolean isActiveDeb = (trimmed.startsWith("deb ") || trimmed.startsWith("deb\t")
                            || trimmed.startsWith("deb-src ") || trimmed.startsWith("deb-src\t"));
                        if (isActiveDeb
                            && !trimmed.contains("emacshell-packages")
                            && !trimmed.contains("# emacshell-keep")) {
                            out.append("# emacshell: disabled incompatible repository line (com.termux-prefixed)\n");
                            out.append("# ").append(line).append('\n');
                            staleReplaced = true;
                        } else {
                            if (trimmed.equals(repoLine))
                                repoLinePresent = true;
                            out.append(line).append('\n');
                        }
                    }
                }
            }
            if (!repoLinePresent) {
                if (!staleReplaced)
                    out.append("# emacshell: this app's own repository, ready on install (upstream repos are com.termux-prefixed)\n");
                out.append(repoLine).append('\n');
            }
            if (staleReplaced || !repoLinePresent) {
                Error error = FileUtils.createDirectoryFile(sources.getParentFile().getAbsolutePath());
                if (error == null) {
                    try (FileOutputStream fos = new FileOutputStream(sources)) {
                        fos.write(out.toString().getBytes("UTF-8"));
                    }
                    Logger.logInfo(LOG_TAG, "Wrote apt sources.list pointing at the emacshell repository");
                }
            }

            File sourcesD = new File(TERMUX_PREFIX_DIR_PATH, "etc/apt/sources.list.d");
            File[] extraLists = sourcesD.listFiles();
            if (extraLists != null) {
                for (File listFile : extraLists) {
                    if (!listFile.isFile() || !listFile.getName().endsWith(".list"))
                        continue;
                    String content = readSmallUtf8File(listFile);
                    if (content != null && !content.contains("emacshell-packages")
                        && (content.contains("deb ") || content.contains("deb\t"))) {
                        if (listFile.delete()) {
                            Logger.logInfo(LOG_TAG, "Removed incompatible apt list file: " + listFile.getName());
                            staleReplaced = true;
                        }
                    }
                }
            }
        } catch (final Exception e) {
            // Never block the bootstrap over the repo fix.
            Logger.logWarnExtended(LOG_TAG, "Failed to fix apt sources.list: " + e.getMessage());
        }
        return staleReplaced;
    }

    /**
     * Emacshell: upstream `pkg' (termux-tools 1.45.0) runs `select_mirror'
     * checking `$mirror/dists/stable/Release' (404 on flat repos), rotates
     * through 40+ mirror files under `etc/termux/mirrors/{asia,europe,...}',
     * and overwrites `sources.list' with an upstream com.termux mirror.
     * Strip the upstream mirror pools and upgrade `bin/pkg` +
     * `bin/termux-change-repo' in place when missing our marker, purging any
     * poisoned `.deb' archives cached by the old `pkg'.
     */
    private static void ensurePkgToolsAndMirrorsHealthy(final Context context) {
        try {
            String repoTag = getEmacshellRepoTag();
            String repoUrl = "https://github.com/khaalidrafi/emacshell/releases/download/" + repoTag;
            File mirrorsDir = new File(TERMUX_PREFIX_DIR_PATH, "etc/termux/mirrors");
            String[] upstreamRegions = {
                "asia", "chinese_mainland", "europe", "north_america", "oceania", "russia"
            };
            for (String region : upstreamRegions) {
                File regionDir = new File(mirrorsDir, region);
                if (regionDir.exists()) {
                    deleteRecursively(regionDir);
                }
            }
            File chosenMirrors = new File(TERMUX_PREFIX_DIR_PATH, "etc/termux/chosen_mirrors");
            if (chosenMirrors.exists()) {
                chosenMirrors.delete();
            }
            if (mirrorsDir.isDirectory() || mirrorsDir.mkdirs()) {
                File defaultMirror = new File(mirrorsDir, "default");
                String currentMirror = defaultMirror.isFile() ? readSmallUtf8File(defaultMirror) : null;
                if (currentMirror == null || !currentMirror.contains(repoUrl)) {
                    String mirrorContent = "# emacshell: custom-prefix apt repository\n"
                        + "WEIGHT=1\n"
                        + "MAIN=\"" + repoUrl + "\"\n";
                    writeExecutableOrTextFile(defaultMirror, mirrorContent, false);
                }
            }

            boolean purgedCache = false;
            String pkgMarker = "# emacshell: custom-prefix pkg wrapper v2";
            File pkgFile = new File(TERMUX_PREFIX_DIR_PATH, "bin/pkg");
            String pkgContent = pkgFile.exists() ? readSmallUtf8File(pkgFile) : null;
            if (pkgContent == null || !pkgContent.contains(pkgMarker)) {
                String cacheDir = TermuxConstants.TERMUX_INTERNAL_PRIVATE_APP_DATA_DIR_PATH + "/cache";
                writeExecutableOrTextFile(pkgFile, buildEmacshellPkgScript(repoTag, repoUrl, cacheDir), true);
                Logger.logInfo(LOG_TAG, "Installed emacshell custom-prefix bin/pkg wrapper (v2)");
                if (pkgContent == null || !pkgContent.contains("emacshell-packages")) {
                    purgeAptArchiveCache(context);
                    purgedCache = true;
                }
            }

            String tcrMarker = "# emacshell: custom-prefix termux-change-repo";
            File tcrFile = new File(TERMUX_PREFIX_DIR_PATH, "bin/termux-change-repo");
            String tcrContent = tcrFile.exists() ? readSmallUtf8File(tcrFile) : null;
            if (tcrContent == null || !tcrContent.contains(tcrMarker)) {
                writeExecutableOrTextFile(tcrFile, buildEmacshellChangeRepoScript(repoTag), true);
                Logger.logInfo(LOG_TAG, "Installed emacshell custom-prefix bin/termux-change-repo");
                if (!purgedCache) {
                    purgeAptArchiveCache(context);
                }
            }
        } catch (final Exception e) {
            Logger.logWarnExtended(LOG_TAG, "Failed to repair pkg/mirrors: " + e.getMessage());
        }
    }

    private static String buildEmacshellPkgScript(String repoTag, String repoUrl, String cacheDir) {
        String p = TERMUX_PREFIX_DIR_PATH;
        return "#!" + p + "/bin/bash\n"
            + "# emacshell: custom-prefix pkg wrapper v2 (never rotates to upstream com.termux mirrors; skips apt update when no newer release exists)\n"
            + "set -eu\n\n"
            + "if [[ \"$(id -u)\" == \"0\" ]]; then\n"
            + "\techo \"Error: Cannot run 'pkg' command as root\"\n"
            + "\texit 1\n"
            + "fi\n\n"
            + "source \"" + p + "/bin/termux-setup-package-manager\" || exit 1\n"
            + "MIRROR_BASE_DIR=\"" + p + "/etc/termux/mirrors\"\n"
            + "REPO_TAG=\"" + repoTag + "\"\n"
            + "REPO_URL=\"" + repoUrl + "\"\n"
            + "REPO_LINE=\"deb [trusted=yes] ${REPO_URL} ./\"\n"
            + "LISTS_DIR=\"" + p + "/var/lib/apt/lists\"\n"
            + "LIST_PREFIX=\"github.com_khaalidrafi_emacshell_releases_download_${REPO_TAG}_._\"\n"
            + "RELEASE_FILE=\"${LISTS_DIR}/${LIST_PREFIX}Release\"\n"
            + "METADATA_FILE=\"${LISTS_DIR}/${LIST_PREFIX}Packages\"\n"
            + "ETAG_FILE=\"${LISTS_DIR}/.emacshell-${REPO_TAG}.etag\"\n"
            + "PENDING_ETAG_FILE=\"${LISTS_DIR}/.emacshell-${REPO_TAG}.etag.pending\"\n"
            + "PKGCACHE_FILE=\"" + cacheDir + "/apt/pkgcache.bin\"\n\n"
            + "show_help() {\n"
            + "\tlocal cache_size\n"
            + "\tlocal cache_dir=\"\"\n"
            + "\tif [ \"$TERMUX_APP_PACKAGE_MANAGER\" = \"apt\" ]; then\n"
            + "\t\tcache_dir=\"" + cacheDir + "/apt/archives\"\n"
            + "\telif [ \"$TERMUX_APP_PACKAGE_MANAGER\" = \"pacman\" ]; then\n"
            + "\t\tcache_dir=\"" + p + "/var/cache/pacman/pkg\"\n"
            + "\tfi\n"
            + "\tcache_size=$(du -sh \"$cache_dir\" 2>/dev/null | cut -f1)\n"
            + "\techo 'Usage: pkg [--check-mirror] command [arguments]'\n"
            + "\techo\n"
            + "\techo \"A tool for managing $TERMUX_APP_PACKAGE_MANAGER packages.\"\n"
            + "\techo '  --check-mirror forces a check of the emacshell repository'\n"
            + "\techo\n"
            + "\techo 'Commands:'\n"
            + "\techo\n"
            + "\techo \"  autoclean            - Remove all outdated packages from $TERMUX_APP_PACKAGE_MANAGER cache.\"\n"
            + "\techo \"  clean                - Remove all packages from $TERMUX_APP_PACKAGE_MANAGER cache.\"\n"
            + "\t[ -n \"$cache_size\" ] && echo \"                         Using $cache_size now.\"\n"
            + "\techo '  files <packages>     - Show all files installed by packages.'\n"
            + "\techo '  install <packages>   - Install specified packages.'\n"
            + "\techo '  list-all             - List all packages available in repositories.'\n"
            + "\techo '  list-installed       - List installed packages.'\n"
            + "\techo '  reinstall <packages> - Reinstall specified installed packages at the latest version.'\n"
            + "\techo '  search <query>       - Search package by query.'\n"
            + "\techo '  show <packages>      - Show basic metadata, such as dependencies.'\n"
            + "\techo '  uninstall <packages> - Uninstall specified packages. Configuration files will be left intact.'\n"
            + "\techo '  upgrade              - Upgrade all installed packages to the latest version.'\n"
            + "\techo \"  update               - Update $TERMUX_APP_PACKAGE_MANAGER databases from configured repositories.\"\n"
            + "\texit 1\n"
            + "}\n\n"
            + "check_mirror() {\n"
            + "\tlocal mirror=\"${1%/}\"\n"
            + "\tlocal timeout=\"${2-10}\"\n"
            + "\ttimeout \"$((timeout + 1))\" curl --head --fail --connect-timeout \"$timeout\" --location --user-agent \"Termux-PKG/2.0 mirror-checker (termux-tools) Emacshell (" + TermuxConstants.TERMUX_PACKAGE_NAME + ")\" \"$mirror/Release\" >/dev/null 2>&1\n"
            + "}\n\n"
            + "last_modified() {\n"
            + "\tlocal mtime now\n"
            + "\tmtime=$(date -r \"$1\" '+%s')\n"
            + "\tnow=$(date '+%s')\n"
            + "\techo $((now - mtime))\n"
            + "}\n\n"
            + "local_packages_file() {\n"
            + "\tif [ -s \"$METADATA_FILE\" ]; then\n"
            + "\t\techo \"$METADATA_FILE\"\n"
            + "\t\treturn 0\n"
            + "\tfi\n"
            + "\tlocal f\n"
            + "\tfor f in \"${METADATA_FILE}\".*; do\n"
            + "\t\tif [ -s \"$f\" ]; then\n"
            + "\t\t\techo \"$f\"\n"
            + "\t\t\treturn 0\n"
            + "\t\tfi\n"
            + "\tdone\n"
            + "\treturn 1\n"
            + "}\n\n"
            + "has_local_repo_index() {\n"
            + "\t[ -s \"$RELEASE_FILE\" ] && local_packages_file >/dev/null 2>&1\n"
            + "}\n\n"
            + "has_extra_apt_sources() {\n"
            + "\tlocal sources=\"" + p + "/etc/apt/sources.list\"\n"
            + "\tlocal sources_d=\"" + p + "/etc/apt/sources.list.d\"\n"
            + "\tif [ -f \"$sources\" ]; then\n"
            + "\t\twhile IFS= read -r line || [ -n \"$line\" ]; do\n"
            + "\t\t\tif [[ \"$line\" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && [ \"$line\" != \"$REPO_LINE\" ]; then\n"
            + "\t\t\t\treturn 0\n"
            + "\t\t\tfi\n"
            + "\t\tdone < \"$sources\"\n"
            + "\tfi\n"
            + "\tif [ -d \"$sources_d\" ]; then\n"
            + "\t\tlocal list_file\n"
            + "\t\tfor list_file in \"$sources_d\"/*.list; do\n"
            + "\t\t\t[ -f \"$list_file\" ] || continue\n"
            + "\t\t\tif grep -qE '^[[:space:]]*deb(-src)?[[:space:]]+' \"$list_file\"; then\n"
            + "\t\t\t\treturn 0\n"
            + "\t\t\tfi\n"
            + "\t\tdone\n"
            + "\tfi\n"
            + "\treturn 1\n"
            + "}\n\n"
            + "ensure_pkgcache() {\n"
            + "\thas_local_repo_index || return 0\n"
            + "\tmkdir -p \"" + cacheDir + "/apt/archives/partial\" \"${LISTS_DIR}/partial\"\n"
            + "\tlocal pkg_file\n"
            + "\tpkg_file=\"$(local_packages_file)\" || return 0\n"
            + "\tif [ ! -s \"$PKGCACHE_FILE\" ] || [ \"$RELEASE_FILE\" -nt \"$PKGCACHE_FILE\" ] || [ \"$pkg_file\" -nt \"$PKGCACHE_FILE\" ] || [ \"" + p + "/etc/apt/sources.list\" -nt \"$PKGCACHE_FILE\" ]; then\n"
            + "\t\tapt-cache gencaches >/dev/null 2>&1 || true\n"
            + "\tfi\n"
            + "}\n\n"
            + "check_remote_release_status() {\n"
            + "\trm -f \"$PENDING_ETAG_FILE\"\n"
            + "\tif ! has_local_repo_index; then\n"
            + "\t\techo \"changed\"\n"
            + "\t\treturn 0\n"
            + "\tfi\n"
            + "\tlocal ua=\"Termux-PKG/2.0 release-checker (termux-tools) Emacshell (" + TermuxConstants.TERMUX_PACKAGE_NAME + ")\"\n"
            + "\tif [ -s \"$ETAG_FILE\" ]; then\n"
            + "\t\tlocal saved_etag head_hdrs remote_etag\n"
            + "\t\tsaved_etag=\"$(cat \"$ETAG_FILE\" 2>/dev/null || true)\"\n"
            + "\t\thead_hdrs=\"$(timeout 12 curl -fsSLI --connect-timeout 8 --max-time 10 --user-agent \"$ua\" \"$REPO_URL/Release\" 2>/dev/null || true)\"\n"
            + "\t\tremote_etag=\"$(printf '%s\\n' \"$head_hdrs\" | tr -d '\\r' | awk 'tolower($1)==\"etag:\" {val=$0} END{sub(/^[^:]*:[[:space:]]*/, \"\", val); print val}')\"\n"
            + "\t\tif [ -n \"$saved_etag\" ] && [ -n \"$remote_etag\" ] && [ \"$saved_etag\" = \"$remote_etag\" ]; then\n"
            + "\t\t\techo \"unchanged\"\n"
            + "\t\t\treturn 0\n"
            + "\t\tfi\n"
            + "\tfi\n"
            + "\tlocal tmp_rel tmp_hdr new_etag\n"
            + "\ttmp_rel=\"$(mktemp)\"\n"
            + "\ttmp_hdr=\"$(mktemp)\"\n"
            + "\tif timeout 20 curl -fsSL --connect-timeout 10 --max-time 18 --user-agent \"$ua\" -D \"$tmp_hdr\" -o \"$tmp_rel\" \"$REPO_URL/Release\" 2>/dev/null; then\n"
            + "\t\tnew_etag=\"$(tr -d '\\r' < \"$tmp_hdr\" | awk 'tolower($1)==\"etag:\" {val=$0} END{sub(/^[^:]*:[[:space:]]*/, \"\", val); print val}')\"\n"
            + "\t\tif cmp -s \"$tmp_rel\" \"$RELEASE_FILE\"; then\n"
            + "\t\t\t[ -n \"$new_etag\" ] && printf '%s' \"$new_etag\" > \"$ETAG_FILE\" 2>/dev/null || true\n"
            + "\t\t\trm -f \"$tmp_rel\" \"$tmp_hdr\"\n"
            + "\t\t\techo \"unchanged\"\n"
            + "\t\t\treturn 0\n"
            + "\t\tfi\n"
            + "\t\t[ -n \"$new_etag\" ] && printf '%s' \"$new_etag\" > \"$PENDING_ETAG_FILE\" 2>/dev/null || true\n"
            + "\t\trm -f \"$tmp_rel\" \"$tmp_hdr\"\n"
            + "\t\techo \"changed\"\n"
            + "\t\treturn 0\n"
            + "\tfi\n"
            + "\trm -f \"$tmp_rel\" \"$tmp_hdr\"\n"
            + "\techo \"offline\"\n"
            + "}\n\n"
            + "run_apt_update_with_etag() {\n"
            + "\trm -f \"$ETAG_FILE\"\n"
            + "\tapt update\n"
            + "\tif [ -s \"$PENDING_ETAG_FILE\" ]; then\n"
            + "\t\tmv -f \"$PENDING_ETAG_FILE\" \"$ETAG_FILE\" 2>/dev/null || rm -f \"$PENDING_ETAG_FILE\"\n"
            + "\tfi\n"
            + "}\n\n"
            + "run_smart_update() {\n"
            + "\tlocal allow_offline=\"${1:-false}\"\n"
            + "\tif has_extra_apt_sources; then\n"
            + "\t\tapt update\n"
            + "\t\treturn\n"
            + "\tfi\n"
            + "\tlocal status\n"
            + "\tstatus=\"$(check_remote_release_status)\"\n"
            + "\tcase \"$status\" in\n"
            + "\t\tunchanged)\n"
            + "\t\t\tensure_pkgcache\n"
            + "\t\t\ttouch \"$PKGCACHE_FILE\" 2>/dev/null || true\n"
            + "\t\t\techo \"[*] emacshell-packages (${REPO_TAG}) is already at the latest release; skipping index fetch.\"\n"
            + "\t\t\t;;\n"
            + "\t\tchanged)\n"
            + "\t\t\trun_apt_update_with_etag\n"
            + "\t\t\t;;\n"
            + "\t\toffline)\n"
            + "\t\t\tif [ \"$allow_offline\" = \"true\" ] && has_local_repo_index; then\n"
            + "\t\t\t\tensure_pkgcache\n"
            + "\t\t\t\techo \"[!] Could not reach ${REPO_URL}; using bundled/cached package index.\"\n"
            + "\t\t\telse\n"
            + "\t\t\t\tapt update\n"
            + "\t\t\tfi\n"
            + "\t\t\t;;\n"
            + "\tesac\n"
            + "}\n\n"
            + "select_mirror() {\n"
            + "\tlocal sources=\"" + p + "/etc/apt/sources.list\"\n"
            + "\tlocal sources_d=\"" + p + "/etc/apt/sources.list.d\"\n"
            + "\tmkdir -p \"$(dirname \"$sources\")\"\n"
            + "\tlocal needs_rewrite=\"false\"\n"
            + "\tlocal has_repo_line=\"false\"\n"
            + "\tif [ ! -f \"$sources\" ]; then\n"
            + "\t\tneeds_rewrite=\"true\"\n"
            + "\telse\n"
            + "\t\twhile IFS= read -r line || [ -n \"$line\" ]; do\n"
            + "\t\t\tif [ \"$line\" = \"$REPO_LINE\" ]; then\n"
            + "\t\t\t\thas_repo_line=\"true\"\n"
            + "\t\t\telif [[ \"$line\" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && [[ \"$line\" != *\"emacshell-packages\"* ]] && [[ \"$line\" != *\"# emacshell-keep\"* ]]; then\n"
            + "\t\t\t\tneeds_rewrite=\"true\"\n"
            + "\t\t\tfi\n"
            + "\t\tdone < \"$sources\"\n"
            + "\t\t[ \"$has_repo_line\" = \"true\" ] || needs_rewrite=\"true\"\n"
            + "\tfi\n"
            + "\tif [ \"$needs_rewrite\" = \"true\" ]; then\n"
            + "\t\tlocal tmp\n"
            + "\t\ttmp=\"$(mktemp)\"\n"
            + "\t\t{\n"
            + "\t\t\tif [ -f \"$sources\" ]; then\n"
            + "\t\t\t\twhile IFS= read -r line || [ -n \"$line\" ]; do\n"
            + "\t\t\t\t\tif [[ \"$line\" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && [[ \"$line\" != *\"emacshell-packages\"* ]] && [[ \"$line\" != *\"# emacshell-keep\"* ]]; then\n"
            + "\t\t\t\t\t\techo \"# emacshell: disabled incompatible repo line (com.termux-prefixed)\"\n"
            + "\t\t\t\t\t\techo \"# $line\"\n"
            + "\t\t\t\t\telse\n"
            + "\t\t\t\t\t\techo \"$line\"\n"
            + "\t\t\t\t\tfi\n"
            + "\t\t\t\tdone < \"$sources\"\n"
            + "\t\t\tfi\n"
            + "\t\t\tif [ \"$has_repo_line\" != \"true\" ]; then\n"
            + "\t\t\t\techo \"# emacshell: custom-prefix apt repository\"\n"
            + "\t\t\t\techo \"$REPO_LINE\"\n"
            + "\t\t\tfi\n"
            + "\t\t} > \"$tmp\"\n"
            + "\t\tmv -f \"$tmp\" \"$sources\"\n"
            + "\tfi\n"
            + "\tif [ -d \"$sources_d\" ]; then\n"
            + "\t\tlocal list_file\n"
            + "\t\tfor list_file in \"$sources_d\"/*.list; do\n"
            + "\t\t\t[ -f \"$list_file\" ] || continue\n"
            + "\t\t\tif grep -qE '^[[:space:]]*deb(-src)?[[:space:]]+' \"$list_file\" && ! grep -q \"emacshell-packages\" \"$list_file\"; then\n"
            + "\t\t\t\trm -f \"$list_file\"\n"
            + "\t\t\tfi\n"
            + "\t\tdone\n"
            + "\tfi\n"
            + "\tif [ \"$force_check_mirror\" = \"true\" ]; then\n"
            + "\t\techo \"Checking availability of emacshell repository:\"\n"
            + "\t\techo -n \"[*] $REPO_URL: \"\n"
            + "\t\tif check_mirror \"$REPO_URL\"; then\n"
            + "\t\t\techo \"ok\"\n"
            + "\t\telse\n"
            + "\t\t\techo \"bad\"\n"
            + "\t\t\texit 1\n"
            + "\t\tfi\n"
            + "\tfi\n"
            + "}\n\n"
            + "update_apt_cache() {\n"
            + "\tif has_extra_apt_sources; then\n"
            + "\t\tif [ ! -e \"$PKGCACHE_FILE\" ] || ! has_local_repo_index; then\n"
            + "\t\t\tapt update\n"
            + "\t\t\treturn\n"
            + "\t\tfi\n"
            + "\t\tlocal cache_modified sources_modified\n"
            + "\t\tcache_modified=$(last_modified \"$PKGCACHE_FILE\")\n"
            + "\t\tsources_modified=$(last_modified \"" + p + "/etc/apt/sources.list\")\n"
            + "\t\tif (( sources_modified <= cache_modified )) || (( cache_modified > 1200 )); then\n"
            + "\t\t\tapt update\n"
            + "\t\tfi\n"
            + "\t\treturn\n"
            + "\tfi\n"
            + "\tif ! has_local_repo_index; then\n"
            + "\t\trun_apt_update_with_etag\n"
            + "\t\treturn\n"
            + "\tfi\n"
            + "\tensure_pkgcache\n"
            + "\tif [ ! -e \"$PKGCACHE_FILE\" ]; then\n"
            + "\t\trun_smart_update true\n"
            + "\t\treturn\n"
            + "\tfi\n"
            + "\tlocal cache_modified sources_modified\n"
            + "\tcache_modified=$(last_modified \"$PKGCACHE_FILE\")\n"
            + "\tsources_modified=$(last_modified \"" + p + "/etc/apt/sources.list\")\n"
            + "\tif (( sources_modified <= cache_modified )) || (( cache_modified > 1200 )); then\n"
            + "\t\tlocal status\n"
            + "\t\tstatus=\"$(check_remote_release_status)\"\n"
            + "\t\tcase \"$status\" in\n"
            + "\t\t\tunchanged)\n"
            + "\t\t\t\ttouch \"$PKGCACHE_FILE\" 2>/dev/null || true\n"
            + "\t\t\t\t;;\n"
            + "\t\t\tchanged)\n"
            + "\t\t\t\trun_apt_update_with_etag\n"
            + "\t\t\t\t;;\n"
            + "\t\t\toffline)\n"
            + "\t\t\t\t;;\n"
            + "\t\tesac\n"
            + "\tfi\n"
            + "}\n\n"
            + "force_check_mirror=false\n"
            + "if [ \"${1-}\" = \"--check-mirror\" ]; then\n"
            + "\tforce_check_mirror=true\n"
            + "\tshift 1\n"
            + "fi\n\n"
            + "if [[ $# = 0 || $(echo \"$1\" | grep \"^h\") ]]; then\n"
            + "\tshow_help\n"
            + "fi\n\n"
            + "CMD=\"$1\"\n"
            + "shift 1\n"
            + "ERROR=false\n\n"
            + "case \"$TERMUX_APP_PACKAGE_MANAGER\" in\n"
            + "\tapt)\n"
            + "\t\tcase \"$CMD\" in\n"
            + "\t\t\tf*) dpkg -L \"$@\";;\n"
            + "\t\t\tsh*|inf*) ensure_pkgcache; apt show \"$@\";;\n"
            + "\t\t\tadd|i*) select_mirror; update_apt_cache; apt install \"$@\";;\n"
            + "\t\t\tautoc*) apt autoclean;;\n"
            + "\t\t\tcl*) apt clean;;\n"
            + "\t\t\tlist-a*) ensure_pkgcache; apt list \"$@\";;\n"
            + "\t\t\tlist-i*) apt list --installed \"$@\";;\n"
            + "\t\t\trei*) apt install --reinstall \"$@\";;\n"
            + "\t\t\tse*) select_mirror; update_apt_cache; apt search \"$@\";;\n"
            + "\t\t\tun*|rem*|rm|del*) apt remove \"$@\";;\n"
            + "\t\t\tupd*) select_mirror; run_smart_update false;;\n"
            + "\t\t\tup|upg*) select_mirror; run_smart_update true; apt full-upgrade \"$@\";;\n"
            + "\t\t\t*) ERROR=true;;\n"
            + "\t\tesac;;\n"
            + "\tpacman)\n"
            + "\t\tcase \"$CMD\" in\n"
            + "\t\t\tf*) pacman -Ql \"$@\";;\n"
            + "\t\t\tsh*|inf*) pacman -Qi \"$@\";;\n"
            + "\t\t\tadd|i*) pacman -Sy --needed \"$@\";;\n"
            + "\t\t\tautoc*) pacman -Sc;;\n"
            + "\t\t\tcl*) pacman -Scc;;\n"
            + "\t\t\tlist-a*) pacman -Sl \"$@\";;\n"
            + "\t\t\tlist-i*) pacman -Q \"$@\";;\n"
            + "\t\t\trei*) pacman -S \"$@\";;\n"
            + "\t\t\tse*) pacman -Sys \"$@\";;\n"
            + "\t\t\tun*|rem*|rm|del*) pacman -Rcns \"$@\";;\n"
            + "\t\t\tupd*) pacman -Sy \"$@\";;\n"
            + "\t\t\tup|upg*) pacman -Syu \"$@\";;\n"
            + "\t\t\t*) ERROR=true;;\n"
            + "\t\tesac;;\n"
            + "esac\n\n"
            + "if $ERROR; then\n"
            + "\techo \"Unknown command: '$CMD' (run 'pkg help' for usage information)\"\n"
            + "\texit 1\n"
            + "fi\n";
    }

    private static String buildEmacshellChangeRepoScript(String repoTag) {
        String p = TERMUX_PREFIX_DIR_PATH;
        return "#!" + p + "/bin/bash\n"
            + "# emacshell: custom-prefix termux-change-repo\n"
            + "set -eu\n"
            + "if [ \"${1-}\" = \"--help\" ] || [ \"${1-}\" = \"-help\" ]; then\n"
            + "\techo \"Usage: termux-change-repo\"\n"
            + "\techo \"Configures apt to use the emacshell custom-prefix repository.\"\n"
            + "\texit 0\n"
            + "fi\n"
            + "echo \"[*] Emacshell uses its own custom-prefix repository (" + repoTag + ").\"\n"
            + "pkg --check-mirror update\n";
    }

    private static void purgeAptArchiveCache(final Context context) {
        List<File> archiveDirs = new ArrayList<>();
        archiveDirs.add(new File(TermuxConstants.TERMUX_INTERNAL_PRIVATE_APP_DATA_DIR_PATH, "cache/apt/archives"));
        if (context != null && context.getCacheDir() != null) {
            archiveDirs.add(new File(context.getCacheDir(), "apt/archives"));
        }
        archiveDirs.add(new File(TERMUX_PREFIX_DIR_PATH, "var/cache/apt/archives"));
        for (File dir : archiveDirs) {
            if (!dir.isDirectory())
                continue;
            File[] entries = dir.listFiles();
            if (entries == null)
                continue;
            for (File entry : entries) {
                if (entry.isFile() && entry.getName().endsWith(".deb")) {
                    if (entry.delete()) {
                        Logger.logInfo(LOG_TAG, "Purged cached archive: " + entry.getAbsolutePath());
                    }
                }
            }
        }
    }

    private static String readSmallUtf8File(File file) {
        if (!file.isFile() || file.length() > 262144)
            return null;
        try (BufferedReader reader = new BufferedReader(
                new InputStreamReader(new FileInputStream(file), "UTF-8"))) {
            StringBuilder sb = new StringBuilder();
            char[] buf = new char[4096];
            int n;
            while ((n = reader.read(buf)) != -1) {
                sb.append(buf, 0, n);
            }
            return sb.toString();
        } catch (final Exception e) {
            return null;
        }
    }

    private static void writeExecutableOrTextFile(File dst, String content, boolean executable) throws Exception {
        Error error = FileUtils.createDirectoryFile(dst.getParentFile().getAbsolutePath());
        if (error != null)
            throw new RuntimeException(error.toString());
        File tmp = new File(dst.getParentFile(), dst.getName() + ".emacshell.tmp");
        try (FileOutputStream fos = new FileOutputStream(tmp)) {
            fos.write(content.getBytes("UTF-8"));
        }
        //noinspection OctalInteger
        Os.chmod(tmp.getAbsolutePath(), executable ? 0700 : 0644);
        if (!tmp.renameTo(dst)) {
            tmp.delete();
            throw new RuntimeException("Failed to rename " + tmp + " to " + dst);
        }
    }

    private static void deleteRecursively(File file) {
        if (file.isDirectory()) {
            File[] children = file.listFiles();
            if (children != null) {
                for (File child : children) {
                    deleteRecursively(child);
                }
            }
        }
        file.delete();
    }

    /**
     * Emacshell: run prefix health checks (apt repository + mirrors/pkg
     * repair + poisoned cache/subpackages cleanup) once per process in the
     * background when a prefix already exists on disk (e.g. upgrades from
     * earlier APKs).
     */
    public static void ensureExistingPrefixHealthyAsync(final Context context) {
        if (!sPrefixHealthChecked.compareAndSet(false, true))
            return;
        final Context appContext = context.getApplicationContext();
        new Thread(() -> {
            if (!FileUtils.directoryFileExists(TERMUX_PREFIX_DIR_PATH, true))
                return;
            File[] files = TERMUX_PREFIX_DIR.listFiles();
            if (files == null || files.length == 0
                    || (files.length == 1 && TermuxConstants.TERMUX_TMP_PREFIX_DIR_PATH.equals(files[0].getAbsolutePath()))
                    || !new File(TERMUX_PREFIX_DIR_PATH, "bin").isDirectory())
                return;
            synchronized (sPrefixHealthLock) {
                if (fixAptSourcesList()) {
                    purgeAptArchiveCache(appContext);
                }
                ensurePkgToolsAndMirrorsHealthy(appContext);
                purgePoisonedDpkgSubpackages(appContext);
                seedBundledAptRepoIndex(appContext);
            }
        }, "emacshell-prefix-health").start();
    }

    /**
     * Emacshell: seed the bundled emacshell-packages apt index (Release
     * and Packages) into $PREFIX/var/lib/apt/lists/ on fresh installs and
     * app upgrades so `pkg search', `pkg show', `pkg list-all', and
     * `pkg upgrade' work immediately without fetching from GitHub when no
     * newer emacshell-packages release has been published.  Preserves any
     * same-date or newer index already cached on disk by `apt update'.
     */
    private static void seedBundledAptRepoIndex(final Context context) {
        if (context == null)
            return;
        try {
            String repoTag = getEmacshellRepoTag();
            String listPrefix = "github.com_khaalidrafi_emacshell_releases_download_"
                + repoTag + "_._";
            File listsDir = new File(TERMUX_PREFIX_DIR_PATH, "var/lib/apt/lists");
            File partialListsDir = new File(listsDir, "partial");
            if (!partialListsDir.isDirectory() && !partialListsDir.mkdirs()) {
                Logger.logWarn(LOG_TAG, "Cannot create apt lists partial dir: " + partialListsDir);
                return;
            }
            File archivePartialDir = new File(
                TermuxConstants.TERMUX_INTERNAL_PRIVATE_APP_DATA_DIR_PATH,
                "cache/apt/archives/partial");
            archivePartialDir.mkdirs();

            byte[] bundledRelease = readAssetBytes(context, "emacshell-packages/Release");
            if (bundledRelease == null || bundledRelease.length == 0) {
                Logger.logWarn(LOG_TAG, "Bundled emacshell-packages/Release asset missing");
                return;
            }

            File releaseDst = new File(listsDir, listPrefix + "Release");
            File packagesDst = new File(listsDir, listPrefix + "Packages");
            boolean hasPackagesOnDisk = hasAptPackagesIndex(listsDir, listPrefix);

            if (releaseDst.isFile() && hasPackagesOnDisk) {
                long bundledDate = parseAptReleaseDateMillis(
                    new String(bundledRelease, "UTF-8"));
                String diskReleaseText = readSmallUtf8File(releaseDst);
                long diskDate = diskReleaseText != null
                    ? parseAptReleaseDateMillis(diskReleaseText) : -1L;
                if (diskDate >= 0 && (bundledDate < 0 || diskDate >= bundledDate)) {
                    return;
                }
            }

            File[] existing = listsDir.listFiles();
            if (existing != null) {
                String pkgPrefix = listPrefix + "Packages.";
                for (File entry : existing) {
                    if (entry.isFile() && entry.getName().startsWith(pkgPrefix)) {
                        entry.delete();
                    }
                }
            }
            new File(listsDir, ".emacshell-" + repoTag + ".etag").delete();
            new File(listsDir, ".emacshell-" + repoTag + ".etag.pending").delete();

            copyAssetToFileAtomic(context, "emacshell-packages/Packages", packagesDst, 0644);
            writeBytesToFileAtomic(bundledRelease, releaseDst, 0644);

            File aptCacheDir = new File(
                TermuxConstants.TERMUX_INTERNAL_PRIVATE_APP_DATA_DIR_PATH, "cache/apt");
            new File(aptCacheDir, "pkgcache.bin").delete();
            new File(aptCacheDir, "srcpkgcache.bin").delete();
            Logger.logInfo(LOG_TAG, "Seeded bundled " + repoTag + " apt index into " + listsDir);
        } catch (final Exception e) {
            Logger.logWarnExtended(LOG_TAG, "Failed to seed bundled apt index: " + e.getMessage());
        }
    }

    private static boolean hasAptPackagesIndex(File listsDir, String listPrefix) {
        if (new File(listsDir, listPrefix + "Packages").isFile())
            return true;
        File[] entries = listsDir.listFiles();
        if (entries == null)
            return false;
        String pkgPrefix = listPrefix + "Packages.";
        for (File entry : entries) {
            if (entry.isFile() && entry.getName().startsWith(pkgPrefix) && entry.length() > 0)
                return true;
        }
        return false;
    }

    private static byte[] readAssetBytes(Context context, String assetPath) {
        try (InputStream in = context.getAssets().open(assetPath);
             ByteArrayOutputStream baos = new ByteArrayOutputStream()) {
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) > 0) {
                baos.write(buf, 0, n);
            }
            return baos.toByteArray();
        } catch (final Exception e) {
            return null;
        }
    }

    private static long parseAptReleaseDateMillis(String releaseText) {
        if (releaseText == null)
            return -1L;
        for (String line : releaseText.split("\n")) {
            if (line.startsWith("Date:")) {
                String raw = line.substring("Date:".length()).trim();
                try {
                    SimpleDateFormat fmt = new SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss Z", Locale.US);
                    Date parsed = fmt.parse(raw);
                    if (parsed != null)
                        return parsed.getTime();
                } catch (final Exception ignored) {
                    return -1L;
                }
            }
        }
        return -1L;
    }

    private static void copyAssetToFileAtomic(Context context, String assetPath, File dst, int mode) throws Exception {
        Error error = FileUtils.createDirectoryFile(dst.getParentFile().getAbsolutePath());
        if (error != null)
            throw new RuntimeException(error.toString());
        File tmp = new File(dst.getParentFile(), dst.getName() + ".emacshell.tmp");
        try (InputStream in = context.getAssets().open(assetPath);
             FileOutputStream fos = new FileOutputStream(tmp)) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) {
                fos.write(buf, 0, n);
            }
        }
        //noinspection OctalInteger
        Os.chmod(tmp.getAbsolutePath(), mode);
        if (!tmp.renameTo(dst)) {
            tmp.delete();
            throw new RuntimeException("Failed to rename " + tmp + " to " + dst);
        }
    }

    private static void writeBytesToFileAtomic(byte[] data, File dst, int mode) throws Exception {
        Error error = FileUtils.createDirectoryFile(dst.getParentFile().getAbsolutePath());
        if (error != null)
            throw new RuntimeException(error.toString());
        File tmp = new File(dst.getParentFile(), dst.getName() + ".emacshell.tmp");
        try (FileOutputStream fos = new FileOutputStream(tmp)) {
            fos.write(data);
        }
        //noinspection OctalInteger
        Os.chmod(tmp.getAbsolutePath(), mode);
        if (!tmp.renameTo(dst)) {
            tmp.delete();
            throw new RuntimeException("Failed to rename " + tmp + " to " + dst);
        }
    }

    /**
     * Emacshell: upstream termux-packages builds dpkg-perl with
     * Depends: perl, clang, make -- a toolchain not shipped in the
     * bootstrap -- and dpkg-scanpackages with Depends: dpkg-perl, dpkg.
     * Bootstraps built before patch 4 recorded both as installed,
     * breaking `pkg upgrade'.  Purge them once from the Android app
     * layer when present in var/lib/dpkg/status.
     */
    private static void purgePoisonedDpkgSubpackages(final Context context) {
        try {
            File statusFile = new File(TERMUX_PREFIX_DIR_PATH, "var/lib/dpkg/status");
            if (!statusFile.isFile())
                return;

            boolean dpkgPerlInstalled = false;
            boolean dpkgScanpackagesInstalled = false;
            String currentPackage = null;
            try (BufferedReader reader = new BufferedReader(
                    new InputStreamReader(new FileInputStream(statusFile), "UTF-8"))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    if (line.trim().isEmpty()) {
                        currentPackage = null;
                    } else if (line.startsWith("Package: ")) {
                        currentPackage = line.substring("Package: ".length()).trim();
                    } else if (line.startsWith("Status:") && currentPackage != null && !line.contains("not-installed")) {
                        if ("dpkg-perl".equals(currentPackage)) {
                            dpkgPerlInstalled = true;
                        } else if ("dpkg-scanpackages".equals(currentPackage)) {
                            dpkgScanpackagesInstalled = true;
                        }
                    }
                }
            }
            if (!dpkgPerlInstalled && !dpkgScanpackagesInstalled)
                return;

            File dpkg = new File(TERMUX_PREFIX_DIR_PATH, "bin/dpkg");
            if (!dpkg.canExecute()) {
                Logger.logWarn(LOG_TAG, "Cannot purge dpkg-perl/dpkg-scanpackages: " + dpkg + " is not executable");
                return;
            }

            List<String> args = new ArrayList<>();
            args.add("--purge");
            args.add("--force-depends");
            args.add("--force-remove-reinstreq");
            if (dpkgScanpackagesInstalled)
                args.add("dpkg-scanpackages");
            if (dpkgPerlInstalled)
                args.add("dpkg-perl");

            ExecutionCommand cmd = new ExecutionCommand(
                -1,
                dpkg.getAbsolutePath(),
                args.toArray(new String[0]),
                null,
                null,
                true,
                false);
            cmd.commandLabel = "Purge dpkg-scanpackages/dpkg-perl";
            cmd.backgroundCustomLogLevel = Logger.LOG_LEVEL_NORMAL;
            TermuxTask task = TermuxTask.execute(context, cmd, null, new TermuxShellEnvironmentClient(), true);
            if (task != null && cmd.isSuccessful() && cmd.resultData.exitCode == 0) {
                Logger.logInfo(LOG_TAG, "Purged poisoned dpkg-scanpackages/dpkg-perl from existing prefix");
            } else {
                Logger.logWarnExtended(LOG_TAG, "dpkg --purge dpkg-scanpackages/dpkg-perl did not succeed: " + cmd.toString());
            }
        } catch (final Exception e) {
            Logger.logWarnExtended(LOG_TAG, "Failed to check/purge dpkg-scanpackages/dpkg-perl: " + e.getMessage());
        }
    }

    public static void showBootstrapErrorDialog(Activity activity, Runnable whenDone, String message) {
        Logger.logErrorExtended(LOG_TAG, "Bootstrap Error:\n" + message);

        // Send a notification with the exception so that the user knows why bootstrap setup failed
        sendBootstrapCrashReportNotification(activity, message);

        activity.runOnUiThread(() -> {
            try {
                new AlertDialog.Builder(activity).setTitle(R.string.bootstrap_error_title).setMessage(R.string.bootstrap_error_body)
                    .setNegativeButton(R.string.bootstrap_error_abort, (dialog, which) -> {
                        dialog.dismiss();
                        activity.finish();
                    })
                    .setPositiveButton(R.string.bootstrap_error_try_again, (dialog, which) -> {
                        dialog.dismiss();
                        FileUtils.deleteFile("termux prefix directory", TERMUX_PREFIX_DIR_PATH, true);
                        TermuxInstaller.setupBootstrapIfNeeded(activity, whenDone);
                    }).show();
            } catch (WindowManager.BadTokenException e1) {
                // Activity already dismissed - ignore.
            }
        });
    }

    private static void sendBootstrapCrashReportNotification(Activity activity, String message) {
        CrashUtils.sendCrashReportNotification(activity, LOG_TAG,
            "## Bootstrap Error\n\n" + message + "\n\n" +
                TermuxUtils.getTermuxDebugMarkdownString(activity),
            true, true);
    }

    /* Emacshell: public (upstream: package-private).  The storage
       symlink setup must also be triggerable from outside
       com.termux.app: EmacshellApplication's process-lifetime receiver
       handles `termux-setup-storage' broadcasts when TermuxActivity is
       not running (the normal case in emacshell, where the user lives
       in Emacs and TermuxActivity may never have been opened). */
    public static void setupStorageSymlinks(final Context context) {
        final String LOG_TAG = "termux-storage";

        Logger.logInfo(LOG_TAG, "Setting up storage symlinks.");

        new Thread() {
            public void run() {
                try {
                    Error error;
                    File storageDir = TermuxConstants.TERMUX_STORAGE_HOME_DIR;

                    error = FileUtils.clearDirectory("~/storage", storageDir.getAbsolutePath());
                    if (error != null) {
                        Logger.logErrorAndShowToast(context, LOG_TAG, error.getMessage());
                        Logger.logErrorExtended(LOG_TAG, "Setup Storage Error\n" + error.toString());
                        CrashUtils.sendCrashReportNotification(context, LOG_TAG, "## Setup Storage Error\n\n" + Error.getErrorMarkdownString(error), true, true);
                        return;
                    }

                    Logger.logInfo(LOG_TAG, "Setting up storage symlinks at ~/storage/shared, ~/storage/downloads, ~/storage/dcim, ~/storage/pictures, ~/storage/music and ~/storage/movies for directories in \"" + Environment.getExternalStorageDirectory().getAbsolutePath() + "\".");

                    File sharedDir = Environment.getExternalStorageDirectory();
                    Os.symlink(sharedDir.getAbsolutePath(), new File(storageDir, "shared").getAbsolutePath());

                    File downloadsDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS);
                    Os.symlink(downloadsDir.getAbsolutePath(), new File(storageDir, "downloads").getAbsolutePath());

                    File dcimDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DCIM);
                    Os.symlink(dcimDir.getAbsolutePath(), new File(storageDir, "dcim").getAbsolutePath());

                    File picturesDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES);
                    Os.symlink(picturesDir.getAbsolutePath(), new File(storageDir, "pictures").getAbsolutePath());

                    File musicDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC);
                    Os.symlink(musicDir.getAbsolutePath(), new File(storageDir, "music").getAbsolutePath());

                    File moviesDir = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MOVIES);
                    Os.symlink(moviesDir.getAbsolutePath(), new File(storageDir, "movies").getAbsolutePath());

                    final File[] dirs = context.getExternalFilesDirs(null);
                    if (dirs != null && dirs.length > 1) {
                        for (int i = 1; i < dirs.length; i++) {
                            File dir = dirs[i];
                            if (dir == null) continue;
                            String symlinkName = "external-" + i;
                            Logger.logInfo(LOG_TAG, "Setting up storage symlinks at ~/storage/" + symlinkName + " for \"" + dir.getAbsolutePath() + "\".");
                            Os.symlink(dir.getAbsolutePath(), new File(storageDir, symlinkName).getAbsolutePath());
                        }
                    }

                    Logger.logInfo(LOG_TAG, "Storage symlinks created successfully.");
                } catch (Exception e) {
                    Logger.logErrorAndShowToast(context, LOG_TAG, e.getMessage());
                    Logger.logStackTraceWithMessage(LOG_TAG, "Setup Storage Error: Error setting up link", e);
                    CrashUtils.sendCrashReportNotification(context, LOG_TAG, "## Setup Storage Error\n\n" + Logger.getStackTracesMarkdownString(null, Logger.getStackTracesStringArray(e)), true, true);
                }
            }
        }.start();
    }

    private static Error ensureDirectoryExists(File directory) {
        return FileUtils.createDirectoryFile(directory.getAbsolutePath());
    }

    public static ByteBuffer loadZipBytes() {
        // Only load the shared library when necessary to save memory usage.
        System.loadLibrary("termux-bootstrap");
        return getZip();
    }

    public static native ByteBuffer getZip();

    /**
     * Streams a read-only direct ByteBuffer (the .rodata bootstrap zip)
     * without ever copying it onto the Java heap.  ZipInputStream only
     * reads, never writes, the buffer.
     */
    private static class ByteBufferInputStream extends InputStream {
        private final ByteBuffer byteBuffer;

        ByteBufferInputStream(ByteBuffer byteBuffer) {
            this.byteBuffer = byteBuffer;
        }

        @Override
        public int read() {
            if (!byteBuffer.hasRemaining())
                return -1;
            return byteBuffer.get() & 0xFF;
        }

        @Override
        public int read(byte[] buffer, int offset, int length) {
            if (!byteBuffer.hasRemaining())
                return -1;
            int readLength = Math.min(length, byteBuffer.remaining());
            byteBuffer.get(buffer, offset, readLength);
            return readLength;
        }
    }

}
