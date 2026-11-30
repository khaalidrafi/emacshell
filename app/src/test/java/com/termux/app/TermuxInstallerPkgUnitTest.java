package com.termux.app;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * JVM unit tests for Emacshell's custom-prefix APT/pkg configuration logic
 * in {@link TermuxInstaller}.
 */
public class TermuxInstallerPkgUnitTest {

    @Rule
    public TemporaryFolder tmp = new TemporaryFolder();

    private static String readUtf8(File file) throws Exception {
        return new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8);
    }

    private static void writeUtf8(File file, String content) throws Exception {
        File parent = file.getParentFile();
        if (parent != null && !parent.isDirectory()) {
            assertTrue(parent.mkdirs());
        }
        Files.write(file.toPath(), content.getBytes(StandardCharsets.UTF_8));
    }

    @Test
    public void getEmacshellRepoTagMapsBothFlavors() {
        assertEquals("emacshell-packages-v1",
                TermuxInstaller.getEmacshellRepoTag("tech.khalidrafi.emacshell.termux"));
        assertEquals("emacshell-packages-distro-v1",
                TermuxInstaller.getEmacshellRepoTag("tech.khalidrafi.emacshell.distro"));
        assertEquals("emacshell-packages-v1",
                TermuxInstaller.getEmacshellRepoTag(null));
    }

    /**
     * The repo tag follows the appIdBase (the .debs hardcode the
     * prefix): a personalized app must never be pointed at the
     * emacshell-base repository -- the 2026-11-30 launch bug was
     * exactly this class of mismatch, but for the bootstrap zip.
     * A personalized base owns "<base>-packages" tags on ITS OWN repo
     * (khaalidrafi/<base>-android), not emacshell's.
     */
    @Test
    public void getEmacshellRepoTagFollowsTheAppIdBase() {
        assertEquals("personal-packages-v1",
                TermuxInstaller.getEmacshellRepoTag("tech.khalidrafi.personal.termux"));
        assertEquals("personal-packages-distro-v1",
                TermuxInstaller.getEmacshellRepoTag("tech.khalidrafi.personal.distro"));
        // Unknown shapes fall back to the emacshell defaults, never to
        // a wrong-base tag.
        assertEquals("emacshell-packages-v1",
                TermuxInstaller.getEmacshellRepoTag("com.termux"));
        assertEquals("emacshell-packages-v1",
                TermuxInstaller.getEmacshellRepoTag(""));
    }

    /**
     * The repo BASE URL follows the appIdBase too: emacshell serves
     * itself; a personalized base's repository is published by its
     * own repo (khaalidrafi/<base>-android), never by emacshell
     * (Owner order 2026-11-30: nothing personalized belongs to
     * emacshell).
     */
    @Test
    public void getEmacshellRepoBaseFollowsTheAppIdBase() {
        assertEquals("https://github.com/khaalidrafi/emacshell/releases/download",
                TermuxInstaller.getEmacshellRepoBase("tech.khalidrafi.emacshell.termux"));
        assertEquals("https://github.com/khaalidrafi/personal-android/releases/download",
                TermuxInstaller.getEmacshellRepoBase("tech.khalidrafi.personal.distro"));
        assertEquals("https://github.com/khaalidrafi/emacshell/releases/download",
                TermuxInstaller.getEmacshellRepoBase("com.termux"));
        assertEquals("https://github.com/khaalidrafi/emacshell/releases/download",
                TermuxInstaller.getEmacshellRepoBase(null));
    }

    /**
     * A sources.list line pointing at ANOTHER base's repository (a
     * personalized install still carrying the old emacshell-base
     * line) is stale and must be disabled, like upstream com.termux
     * lines.
     */
    @Test
    public void fixAptSourcesListDisablesOtherBasesRepo() throws Exception {
        File prefix = tmp.newFolder("prefix-other-base");
        File sources = new File(prefix, "etc/apt/sources.list");
        writeUtf8(sources,
                "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-v1 ./\n");

        boolean replaced = TermuxInstaller.fixAptSourcesListInPrefix(
                prefix,
                "https://github.com/khaalidrafi/personal-android/releases/download",
                "personal-packages-v1");
        assertTrue(replaced);

        String content = readUtf8(sources);
        assertTrue(content.contains(
                "# deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-v1 ./"));
        assertTrue(content.contains(
                "deb [trusted=yes] https://github.com/khaalidrafi/personal-android/releases/download/personal-packages-v1 ./"));
    }

    @Test
    public void fixAptSourcesListCreatesMissingSourcesList() throws Exception {
        File prefix = tmp.newFolder("prefix-missing");
        boolean staleReplaced = TermuxInstaller.fixAptSourcesListInPrefix(
                prefix,
                "https://github.com/khaalidrafi/emacshell/releases/download",
                "emacshell-packages-v1");
        assertFalse(staleReplaced);

        File sources = new File(prefix, "etc/apt/sources.list");
        assertTrue(sources.isFile());
        String content = readUtf8(sources);
        assertTrue(content.contains(
                "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-v1 ./"));
    }

    @Test
    public void fixAptSourcesListDisablesUpstreamMirrorsAndIsIdempotent() throws Exception {
        File prefix = tmp.newFolder("prefix-upstream");
        File sources = new File(prefix, "etc/apt/sources.list");
        writeUtf8(sources,
                "# upstream termux main\n"
                + "deb https://packages-cf.termux.dev/apt/termux-main stable main\n"
                + "deb-src https://packages.termux.org/apt/termux-main stable main\n"
                + "deb https://example.com/custom ./ # emacshell-keep\n");

        File extraUpstream = new File(prefix, "etc/apt/sources.list.d/science.list");
        writeUtf8(extraUpstream, "deb https://packages.termux.dev/apt/termux-science science stable\n");
        File extraEmacshell = new File(prefix, "etc/apt/sources.list.d/emacshell-extra.list");
        writeUtf8(extraEmacshell,
                "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-v1 ./\n");

        boolean firstPass = TermuxInstaller.fixAptSourcesListInPrefix(prefix,
                "https://github.com/khaalidrafi/emacshell/releases/download",
                "emacshell-packages-v1");
        assertTrue(firstPass);

        String fixed = readUtf8(sources);
        assertTrue(fixed.contains("# deb https://packages-cf.termux.dev/apt/termux-main stable main"));
        assertTrue(fixed.contains("# deb-src https://packages.termux.org/apt/termux-main stable main"));
        assertTrue(fixed.contains("deb https://example.com/custom ./ # emacshell-keep"));
        assertTrue(fixed.contains(
                "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-v1 ./"));
        assertFalse("upstream sources.list.d entry must be deleted", extraUpstream.exists());
        assertTrue("emacshell sources.list.d entry must be preserved", extraEmacshell.isFile());

        boolean secondPass = TermuxInstaller.fixAptSourcesListInPrefix(prefix,
                "https://github.com/khaalidrafi/emacshell/releases/download",
                "emacshell-packages-v1");
        assertFalse("second pass must be a no-op", secondPass);
        assertEquals(fixed, readUtf8(sources));
    }

    @Test
    public void fixAptSourcesListUsesDistroTagForDistroFlavor() throws Exception {
        File prefix = tmp.newFolder("prefix-distro");
        File sources = new File(prefix, "etc/apt/sources.list");
        writeUtf8(sources,
                "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/apt-distro-v1 ./\n");

        boolean replaced = TermuxInstaller.fixAptSourcesListInPrefix(
                prefix,
                "https://github.com/khaalidrafi/emacshell/releases/download",
                "emacshell-packages-distro-v1");
        assertTrue(replaced);

        String content = readUtf8(sources);
        assertTrue(content.contains(
                "# deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/apt-distro-v1 ./"));
        assertTrue(content.contains(
                "deb [trusted=yes] https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-distro-v1 ./"));
    }

    @Test
    public void buildEmacshellPkgScriptMatchesNoBundleAndReleaseCheckContract() {
        String prefix = "/data/data/tech.khalidrafi.emacshell.termux/files/usr";
        String pkgName = "tech.khalidrafi.emacshell.termux";
        String repoTag = "emacshell-packages-v1";
        String repoUrl = "https://github.com/khaalidrafi/emacshell/releases/download/" + repoTag;
        String cacheDir = "/data/data/tech.khalidrafi.emacshell.termux/cache";

        String script = TermuxInstaller.buildEmacshellPkgScript(
                prefix, pkgName, repoTag, repoUrl, cacheDir);

        assertTrue(script.startsWith("#!" + prefix + "/bin/bash\n"));
        assertTrue(script.contains("# emacshell: custom-prefix pkg wrapper v2"));
        assertTrue(script.contains("REPO_TAG=\"" + repoTag + "\""));
        assertTrue(script.contains("REPO_URL=\"" + repoUrl + "\""));
        // LIST_PREFIX is derived from the repo URL (apt names its list
        // files after it), so a personalized base's lists are keyed by
        // its OWN repo, not emacshell's.
        assertTrue(script.contains(
                "LIST_PREFIX=\"github.com_khaalidrafi_emacshell_releases_download_" + repoTag + "_._\""));
        assertTrue(script.contains("Emacshell (" + pkgName + ")"));
        assertTrue(script.contains("check_remote_release_status()"));
        assertTrue(script.contains("run_smart_update()"));
        assertTrue(script.contains("select_mirror; run_smart_update true; apt full-upgrade \"$@\""));
        assertFalse("pkg script must not claim a bundled repo exists after bundle removal",
                script.contains("bundled/"));
    }

    @Test
    public void buildEmacshellChangeRepoScriptIncludesRepoTagAndCheckMirror() {
        String prefix = "/data/data/tech.khalidrafi.emacshell.distro/files/usr";
        String script = TermuxInstaller.buildEmacshellChangeRepoScript(
                prefix, "emacshell-packages-distro-v1");

        assertTrue(script.startsWith("#!" + prefix + "/bin/bash\n"));
        assertTrue(script.contains("# emacshell: custom-prefix termux-change-repo"));
        assertTrue(script.contains("emacshell-packages-distro-v1"));
        assertTrue(script.contains("pkg --check-mirror update"));
    }

    @Test
    public void findPoisonedDpkgSubpackagesFiltersByInstalledStatus() throws Exception {
        File status = tmp.newFile("dpkg-status");
        writeUtf8(status,
                "Package: bash\n"
                + "Status: install ok installed\n\n"
                + "Package: dpkg-perl\n"
                + "Status: install ok installed\n\n"
                + "Package: dpkg-scanpackages\n"
                + "Status: deinstall ok not-installed\n\n");

        List<String> onlyPerl = TermuxInstaller.findPoisonedDpkgSubpackages(status);
        assertEquals(Collections.singletonList("dpkg-perl"), onlyPerl);

        writeUtf8(status,
                "Package: dpkg-perl\n"
                + "Status: unknown ok not-installed\n\n"
                + "Package: dpkg-scanpackages\n"
                + "Status: deinstall ok config-files\n\n"
                + "Package: dpkg-perl\n"
                + "Status: install ok half-configured\n\n");

        List<String> both = TermuxInstaller.findPoisonedDpkgSubpackages(status);
        assertEquals(Arrays.asList("dpkg-scanpackages", "dpkg-perl"), both);

        assertTrue(TermuxInstaller.findPoisonedDpkgSubpackages(
                new File(tmp.getRoot(), "does-not-exist")).isEmpty());
    }
}
