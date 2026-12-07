#!/bin/bash
# build-bootstrap.sh -- build a CUSTOM-PREFIX Termux bootstrap for one
# emacshell flavor, using the official termux-packages Docker builder.
#
# WHY this script must exist at all:
#
#   Every Termux package hardcodes the prefix
#   /data/data/com.termux/files/usr at build time.  emacshell installs
#   under tech.khalidrafi.emacshell.{termux,distro}, so the OFFICIAL
#   bootstrap zip would unpack a prefix full of binaries that all point
#   at (and exec from) another app's data directory -- which Android
#   forbids and SELinux enforces.  The fix is to rebuild the bootstrap
#   from termux-packages with the applicationId exported as
#   TERMUX_APP__PACKAGE_NAME (upstream's current variable name; the
#   old TERMUX_APP_PACKAGE is exported too -- see the patch step
#   below); this is the approach sanctioned by the termux-packages
#   maintainers in issue #24396.
#
# WHAT it does:
#
#   1. Verifies that the release tag pinned in pins/termux-packages.txt
#      still resolves to the pinned commit (termux-packages release
#      discipline, Owner order 2026-11-18: bootstrap-YYYY.MM.DD-rN tags
#      only, never raw master), then clones it into
#      build/termux-packages.
#   2. Patches the pinned tree for two upstream drifts (see the patch
#      step below), then runs the upstream docker builder
#      (scripts/run-docker.sh -> scripts/build-bootstraps.sh) with the
#      flavor's applicationId (read from gradle.properties) exported
#      into the container.
#      The distro flavor additionally adds proot and proot-distro to
#      the bootstrap so `M-x emacshell-distro-login' works offline.
#   3. Moves the resulting bootstrap-aarch64.zip to
#      bootstrap/<flavor>/bootstrap-aarch64.zip and prints its sha256.
#
# THEN, by hand (pins are committed deliberately, never silently):
#
#   4. Review the output, then write the printed sha256 into
#      pins/bootstrap-<flavor>.sha256 (replacing the PLACEHOLDER).
#   5. Re-run the Gradle build; app/build.gradle verifies the pin and
#      embeds the zip into libtermux-bootstrap.so.
#
# Usage:
#   scripts/build-bootstrap.sh <termux|disto> [--source DIR]
#
#   --source DIR   reuse an existing termux-packages checkout instead
#                  of cloning (its HEAD must match the pin).
#
# Requirements: docker, curl, git.  Needs network access and roughly
# 1-2 hours per flavor on a fast machine (it builds ~100 packages).
#
# Idempotent: re-running rebuilds into the same output paths.

set -euo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

readonly ARCH="aarch64"   # must match abiFilters in app/build.gradle

# --- arguments ---------------------------------------------------------------
flavor="${1:-}"
if [ "${flavor}" != "termux" ] && [ "${flavor}" != "distro" ]; then
    echo "usage: $0 <termux|distro> [--app-id ID] [--source DIR]" >&2
    exit 2
fi
shift || true

# --app-id: the FULL applicationId to build the prefix for
# (tech.khalidrafi.<appIdBase>.<flavor>).  Default: the emacshell base
# (gradle.properties no longer carries applicationId<Flavor>= keys --
# they moved into the root build.gradle derivation when personalized
# builds landed, so they cannot be parsed out of gradle.properties any
# more; a personalized base MUST pass its id explicitly, exactly like
# the packages CI workflow's matrix does).
app_id=""
src=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app-id)
            [ -n "${2:-}" ] || { echo "error: --app-id needs a value" >&2; exit 2; }
            app_id="${2}"; shift 2 ;;
        --source)
            [ -n "${2:-}" ] || { echo "error: --source needs a value" >&2; exit 2; }
            src="${2}"; shift 2 ;;
        *)
            echo "usage: $0 <termux|distro> [--app-id ID] [--source DIR]" >&2
            exit 2 ;;
    esac
done

if [ -z "${app_id}" ]; then
    app_id="tech.khalidrafi.emacshell.${flavor}"
fi
case "${app_id}" in
    tech.khalidrafi.*.termux|tech.khalidrafi.*.distro) ;; # expected form
    *) echo "error: unexpected applicationId '${app_id}'" >&2; exit 1 ;;
esac
# The flavor implied by the id must match the lane's flavor.
[ "${app_id%.${flavor}}" != "${app_id}" ] || {
    echo "error: applicationId '${app_id}' does not end in .${flavor}" >&2; exit 1; }

# --- locate the pinned termux-packages checkout -------------------------------
pin_file="pins/termux-packages.txt"
tp_repo="$(sed -n 's/^repo=//p' "${pin_file}")"
tp_tag="$(sed -n 's/^tag=//p' "${pin_file}")"
tp_commit="$(sed -n 's/^commit=//p' "${pin_file}")"
if [ -z "${tp_repo}" ] || [ -z "${tp_tag}" ] || [ -z "${tp_commit}" ]; then
    echo "error: ${pin_file} is malformed (need repo=, tag= and commit=)" >&2
    exit 1
fi

# --- release-tag discipline (Owner order 2026-11-18) ---------------------------
# termux-packages tags every tree that produced an official bootstrap
# (bootstrap-YYYY.MM.DD-rN+apt.android-N); those tags are the only
# blessed inputs for bootstrap production -- master moves hourly and
# its middle states are nobody's release.  Fail BEFORE the two-hour
# docker build if the tag does not resolve to the pinned commit
# (annotated tags resolve through the peeled ^{} ref; the bootstrap
# tags are lightweight, where the ref itself is the commit).
tag_commit="$(git ls-remote "${tp_repo}" "refs/tags/${tp_tag}^{}" | awk '{print $1}')"
if [ -z "${tag_commit}" ]; then
    tag_commit="$(git ls-remote "${tp_repo}" "refs/tags/${tp_tag}" | awk '{print $1}')"
fi
if [ "${tag_commit}" != "${tp_commit}" ]; then
    echo "error: ${pin_file}: tag ${tp_tag} resolves to ${tag_commit:-nothing}, but commit= is ${tp_commit}" >&2
    echo "       move tag= and commit= together, to a termux-packages RELEASE tag" >&2
    exit 1
fi

echo "Pinned termux-packages release: ${tp_tag} (${tp_commit:0:12})"

if [ -z "${src}" ]; then
    cached="build/termux-packages"
    if [ -d "${cached}/.git" ] && [ "$(git -C "${cached}" rev-parse HEAD)" = "${tp_commit}" ]; then
        src="${cached}"
    else
        echo "Cloning ${tp_repo} at ${tp_tag} (${tp_commit}) into ${cached}"
        rm -rf "${cached}"
        mkdir -p "$(dirname "${cached}")"
        git clone --quiet "${tp_repo}" "${cached}"
        git -C "${cached}" checkout --quiet --detach "${tp_commit}"
        src="${cached}"
    fi
fi
actual="$(git -C "${src}" rev-parse HEAD 2>/dev/null || echo not-a-git-tree)"
if [ "${actual}" != "${tp_commit}" ]; then
    echo "error: ${src} is at ${actual}, pin expects ${tp_commit}" >&2
    exit 1
fi
echo "Building the '${flavor}' bootstrap (TERMUX_APP__PACKAGE_NAME=${app_id}) from ${src}"

# --- patch the pinned tree for emacshell (idempotent, fail-loud) ---------------
# EIGHT deliberate deviations from the pinned tree, re-applied on every
# clone.  A future pin bump that changes these lines FAILS here,
# forcing a deliberate re-review instead of silently shipping (see
# REVIEW.org 'Bootstrap upstream patches').
#
#   1. scripts/properties.sh hard-assigns TERMUX_APP__PACKAGE_NAME=
#      "com.termux", and EVERY prefix variable derives from it
#      (TERMUX_APP__DATA_DIR, TERMUX__ROOTFS, TERMUX__PREFIX, and the
#      deprecated TERMUX_APP_PACKAGE alias is only a shadow of it).
#      Since the upstream variable rename, exporting the old
#      TERMUX_APP_PACKAGE name is silently discarded -- run
#      44305581362 built every package under
#      /data/data/com.termux/files/usr despite our env.  Make the
#      default env-overridable so the flavor's applicationId lands.
#
#   2. scripts/build-bootstraps.sh still lists "bzip2", but upstream
#      removed packages/bzip2 -- the libbz2 package now ships the
#      bzip2/bunzip2/bzcat binaries itself (and is
#      TERMUX_PKG_ESSENTIAL).  Upstream's own bootstrap builder
#      breaks with "ERROR: No package bzip2 found" until this is
#      fixed there; swap the entry to libbz2 (functionally identical).
#
#   3. scripts/build-bootstraps.sh moves the finished zip into
#      $TERMUX_PACKAGES_DIRECTORY (the repo root of the bind mount).
#      run-docker.sh loads upstream's RESTRICTED AppArmor profile on
#      the container, which denies writes there except under paths
#      starting with 'o':
#          deny /home/builder/termux-packages/[^o]** wlk,
#          allow /home/builder/termux-packages/output/** rw,
#      So the final `mv` fails with "Permission denied" REGARDLESS of
#      unix permissions (AppArmor is mandatory access control; a
#      chmod cannot override it -- proven by run 44366062598, where
#      the chmod fix still died at the same mv).  Redirect the zip
#      into $TERMUX_BUILT_DEBS_DIRECTORY (output/), the path upstream
#      explicitly allows for build artifacts.
properties_file="${src}/scripts/properties.sh"
bootstraps_file="${src}/scripts/build-bootstraps.sh"
if grep -qE '^TERMUX_APP__PACKAGE_NAME=' "${properties_file}"; then
    sed -i 's|^TERMUX_APP__PACKAGE_NAME="com.termux"$|# emacshell patch: env-overridable default (upstream hard-assigns; see REVIEW.org Bootstrap upstream patches)\n: "${TERMUX_APP__PACKAGE_NAME:=com.termux}"|' "${properties_file}"
fi
if grep -qE '^TERMUX_APP__PACKAGE_NAME=' "${properties_file}"; then
    echo "error: ${properties_file} still hard-assigns TERMUX_APP__PACKAGE_NAME; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi
sed -i 's|^\(\s*\)PACKAGES+=("bzip2")$|\1PACKAGES+=("libbz2")|' "${bootstraps_file}"
if grep -q '"bzip2"' "${bootstraps_file}"; then
    echo "error: ${bootstraps_file} still references the removed 'bzip2' package; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi
# Patch 4: skip the dpkg-perl and dpkg-scanpackages subpackages during
# bootstrap extraction.
#   Upstream declares dpkg-perl's runtime deps as "perl, clang, make"
#   (packages/dpkg/dpkg-perl.subpackage.sh) -- a whole toolchain that
#   is NOT in the bootstrap package set -- and dpkg-scanpackages
#   declares "Depends: dpkg-perl, dpkg" (dpkg-scanpackages.subpackage.sh).
#   Extracting them anyway (extract_debs takes every deb from output/)
#   records "Status: install ok installed" with unmet Depends, so the
#   FIRST `pkg upgrade' on a fresh device dies on unmet dependencies
#   and, pointed at the upstream repo, tries to install clang -- a
#   com.termux-prefixed package that cannot unpack under this
#   applicationId (the v0.1.4 field report).  Both stay available from
#   the emacshell apt repo (packages.yml) for anyone who installs the
#   full toolchain.
sed -i 's@if \[\[ "$current_package_name" == \*"-static" \]\]; then@if [[ "$current_package_name" == *"-static" ]] || [[ "$current_package_name" == "dpkg-perl" ]] || [[ "$current_package_name" == "dpkg-scanpackages" ]]; then@' "${bootstraps_file}"
if ! grep -q '"dpkg-perl"' "${bootstraps_file}" || ! grep -q '"dpkg-scanpackages"' "${bootstraps_file}"; then
    echo "error: ${bootstraps_file} still extracts dpkg-perl or dpkg-scanpackages; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi

# Patch 3: land the zip in output/ (AppArmor-allowed) instead of the
# repo root (AppArmor-denied).  mkdir -p in case no deb was produced
# yet (the dir normally exists because every package build drops its
# .debs there).
sed -i 's|^\tmv -f "${BOOTSTRAP_TMPDIR}/bootstrap-${1}.zip" "\$TERMUX_PACKAGES_DIRECTORY/"$|\tmkdir -p "${TERMUX_BUILT_DEBS_DIRECTORY}"\n\tmv -f "${BOOTSTRAP_TMPDIR}/bootstrap-${1}.zip" "${TERMUX_BUILT_DEBS_DIRECTORY}/"|' "${bootstraps_file}"
if ! grep -q 'mv -f "${BOOTSTRAP_TMPDIR}/bootstrap-${1}.zip" "${TERMUX_BUILT_DEBS_DIRECTORY}/"' "${bootstraps_file}"; then
    echo "error: ${bootstraps_file} still moves the zip into the AppArmor-denied repo root; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi

# Patch 5: stretch termux_download's outer retry envelope.
#   Upstream's downloader (scripts/build/termux_download.sh) already
#   retries hard INSIDE curl (--retry 5, --retry-max-time 120) but its
#   outer loop is only retry=2 rounds with delay=60 -- about 5 minutes
#   total.  Run 45321600509 lost BOTH flavors to a mirrors.kernel.org
#   stall that lasted 20+ minutes: every round of make-4.4.1.tar.gz
#   and libunistring-1.5.tar.xz timed out on connect, and apt's build
#   died on different runners at 04:09Z and 04:23Z (the previous run,
#   45308285110, sailed through the same step an hour earlier).
#   retry=6 with delay=90 rides out a ~20-minute mirror outage;
#   everything else about the download logic stays upstream.
download_file="${src}/scripts/build/termux_download.sh"
sed -i 's|local retry=2|local retry=6|; s|local delay=60|local delay=90|' "${download_file}"
if ! grep -q 'local retry=6' "${download_file}"; then
    echo "error: ${download_file} retry envelope not stretched; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi

# Patch 6: teach termux-am's gradle to ride out Maven Central 429s.
#   Run 45332393627 (the patch-5 re-run) died deep inside the apt
#   build chain: apt depends on termux-am, whose build.sh downloads
#   gradle 8.10.2 and resolves the whole Android Gradle Plugin
#   classpath from repo.maven.apache.org -- which 429'd ("Too Many
#   Requests") every POM fetch for the full resolution window.
#   Gradle DOES retry 429s by itself (NetworkOperationBackOffAndRetry
#   treats SC_TOO_MANY_REQUESTS as transient), but its defaults are
#   max 3 attempts with a 1s initial backoff -- seconds against a
#   minutes-long rate-limit burst on shared runner IPs.  Raise both
#   through Gradle's own system properties: 8 attempts doubling from
#   5s ride out ~10.5 minutes.  build.sh hard-exports GRADLE_OPTS, so
#   the knobs must ride INSIDE that export (an env var from the
#   workflow would be silently clobbered).
termux_am_build="${src}/packages/termux-am/build.sh"
sed -i 's|-Dorg.gradle.java.home=/usr/lib/jvm/java-1.17.0-openjdk-amd64"|-Dorg.gradle.java.home=/usr/lib/jvm/java-1.17.0-openjdk-amd64 -Dorg.gradle.internal.network.retry.max.attempts=8 -Dorg.gradle.internal.network.retry.initial.backOff=5000"|' "${termux_am_build}"
if ! grep -q 'org.gradle.internal.network.retry.max.attempts=8' "${termux_am_build}"; then
    echo "error: ${termux_am_build} gradle network-retry knobs not applied; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi
#   Belt-and-suspenders, part 2 (the whole repo's doctrine, applied
#   inside the docker): Google's Maven Central mirror goes AHEAD of
#   mavenCentral() in TermuxAm's build.gradle via the package-dir patch
#   that termux_step_patch_package auto-applies.  Two laws learned the
#   hard way (run 45348312415, 'BUILD FAILED in 5s'):
#   (a) the URL must carry the /maven2 repository path -- the workflows
#       and settings.gradle all use ...googleapis.com/maven2; the bare
#       host 404s every artifact;
#   (b) mavenCentral() STAYS after the mirror as fallback -- replacing
#       it left no path to the artifacts when the mirror 404s; a mirror
#       miss falls through, and a mavenCentral 429 burst rides the
#       patch-6a knobs.  Re-derive against the TermuxAm tarball named by
#       packages/termux-am/build.sh TERMUX_PKG_SRCURL on any pin bump.
cat > "${src}/packages/termux-am/maven-central-mirror.patch" <<'EMACSHELL_EOF'
--- a/build.gradle
+++ b/build.gradle
@@ -1,6 +1,10 @@
 buildscript {
     repositories {
         google()
+        // emacshell: mirror ahead of mavenCentral() (the repo-wide
+        // MAVEN_CENTRAL_MIRROR doctrine, with the /maven2 path);
+        // mavenCentral() stays as the 429-riding fallback.
+        maven { url 'https://maven-central.storage-download.googleapis.com/maven2' }
         mavenCentral()
     }
     dependencies {
@@ -11,6 +15,10 @@
 allprojects {
     repositories {
         google()
+        // emacshell: mirror ahead of mavenCentral() (the repo-wide
+        // MAVEN_CENTRAL_MIRROR doctrine, with the /maven2 path);
+        // mavenCentral() stays as the 429-riding fallback.
+        maven { url 'https://maven-central.storage-download.googleapis.com/maven2' }
         mavenCentral()
     }
 }
EMACSHELL_EOF
if ! grep -q 'maven-central.storage-download.googleapis.com/maven2' "${src}/packages/termux-am/maven-central-mirror.patch"; then
    echo "error: the termux-am maven mirror patch was not written (or lost its /maven2 path); the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi
if ! grep -q 'mavenCentral()' "${src}/packages/termux-am/maven-central-mirror.patch"; then
    echo "error: the termux-am patch dropped the mavenCentral() fallback; a mirror outage must not be fatal -- re-derive (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi

# Patch 8: point dialog at the Debian mirror of the release tarball.
#   invisible-mirror.net (Thomas Dickey's server) serves an anti-bot
#   HTML challenge (~7 KB) with HTTP 200 to GitHub Actions runner IPs,
#   causing checksum verification to fail (run 46111991463).  Debian's
#   upstream pool serves the byte-for-byte identical tarball
#   (dialog_1.3-20260721.orig.tar.gz, sha256 62bdf59057d4... matching
#   TERMUX_PKG_SHA256 exactly) over fastly/CDN without rate-limiting CI.
dialog_build="${src}/packages/dialog/build.sh"
sed -i 's|https://invisible-mirror.net/archives/dialog/dialog-\${TERMUX_PKG_VERSION}\.tgz|https://deb.debian.org/debian/pool/main/d/dialog/dialog_${TERMUX_PKG_VERSION}.orig.tar.gz|' "${dialog_build}"
if ! grep -q 'deb\.debian\.org' "${dialog_build}"; then
    echo "error: ${dialog_build} mirror patch not applied; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi

# Patch 9: make termux-tools (`pkg`, `termux-change-repo`, and
# etc/termux/mirrors/) enforce the flavor's emacshell-packages flat repo.
#   Upstream pkg's `select_mirror()' checks $mirror/dists/stable/Release
#   (404 on our flat repo, which serves /Release), rotates through 40+
#   upstream mirror files in etc/termux/mirrors/{asia,europe,...}, and
#   overwrites etc/apt/sources.list with `deb <upstream> stable main'.
#   Apt then fetches com.termux-prefixed .debs (e.g. bzip2_1.0.8-8)
#   whose unpack fails with Permission denied on ./data/data/com.termux.
#   Replace pkg/termux-change-repo mirror selection with emacshell flat
#   repo enforcement in termux_step_post_make_install(), strip upstream
#   mirror dirs + conffiles entries, and bump TERMUX_PKG_REVISION=2 so
#   existing devices upgrade cleanly when packages.yml publishes.
termux_tools_build="${src}/packages/termux-tools/build.sh"
"${PYTHON3:-python3}" - "${termux_tools_build}" <<'EMACSHELL_PY'
import pathlib, sys

p = pathlib.Path(sys.argv[1])
src = p.read_text(encoding="utf-8")
if "TERMUX_PKG_REVISION=2" in src and "local emacshell_pkg=" in src:
    # Already patched by a previous attempt.  The one-retry lane
    # re-enters this script after a transient docker death; the first
    # attempt left the tree patched in place (REVISION bumped 1->2,
    # termux_step_post_make_install replaced), so the pristine-tree
    # checks below would fail it as "upstream drift" (run
    # 46362750683's retry died on exactly that).  Keep the applied
    # patch; the bash -n parse gate further down still validates it.
    sys.exit(0)
if "TERMUX_PKG_REVISION=1" not in src:
    sys.exit(f"error: {p} missing TERMUX_PKG_REVISION=1")
target = 'termux_step_post_make_install() {\n\tTERMUX_PKG_CONFFILES="$(cat "$TERMUX_PKG_BUILDDIR/conffiles")"\n}'
if target not in src:
    sys.exit(f"error: {p} missing expected termux_step_post_make_install() body")

src = src.replace("TERMUX_PKG_REVISION=1", "TERMUX_PKG_REVISION=2", 1)
replacement = r'''termux_step_post_make_install() {
        local emacshell_pkg="${TERMUX_APP__PACKAGE_NAME:-${TERMUX_APP_PACKAGE:-com.termux}}"
        local emacshell_base="${emacshell_pkg#tech.khalidrafi.}"
        emacshell_base="${emacshell_base%.termux}"
        emacshell_base="${emacshell_base%.distro}"
        # The repository follows the appIdBase (TermuxInstaller.
        # getEmacshellRepoTag/getEmacshellRepoBase on device derive it
        # the same way): the emacshell base is served by the emacshell
        # repo itself; a personalized base is served by its OWN repo
        # (khaalidrafi/<base>-android) -- nothing personalized is
        # built or published by emacshell (Owner order 2026-11-30).
        local emacshell_repo_name="emacshell"
        local emacshell_repo_tag="emacshell-packages"
        case "$emacshell_base" in
                ""|emacshell|*.*) ;; # emacshell default or unshaped id
                *)
                        emacshell_repo_name="${emacshell_base}-android"
                        emacshell_repo_tag="${emacshell_base}-packages"
                        ;;
        esac
        if [[ "$emacshell_pkg" == *.distro ]]; then
                emacshell_repo_tag="${emacshell_repo_tag}-distro"
        fi
        emacshell_repo_tag="${emacshell_repo_tag}-v1"
        local emacshell_repo_url="https://github.com/khaalidrafi/${emacshell_repo_name}/releases/download/${emacshell_repo_tag}"
        # apt names its list files after the repo URL (scheme
        # stripped, / -> _); embed the literal so a personalized
        # base's lists are keyed by its own repo, not emacshell's.
        local emacshell_list_prefix
        emacshell_list_prefix="$(printf '%s' "${emacshell_repo_url}" | sed 's|^https://||; s|/|_|g')_._"
        local emacshell_cache_dir="${TERMUX_PREFIX%/files/usr}/cache"

        # Strip upstream com.termux regional mirror lists so pkg/termux-change-repo
        # can never rotate onto com.termux-prefixed mirrors.
        rm -rf "$TERMUX_PREFIX/etc/termux/mirrors"/{asia,chinese_mainland,europe,north_america,oceania,russia}
        mkdir -p "$TERMUX_PREFIX/etc/termux/mirrors"
        cat > "$TERMUX_PREFIX/etc/termux/mirrors/default" <<-EMACSHELL_MIRROR
                # emacshell: custom-prefix apt repository
                WEIGHT=1
                MAIN="${emacshell_repo_url}"
        EMACSHELL_MIRROR

        # Keep conffiles aligned with the pruned mirrors tree so dpkg does not
        # expect missing regional mirror files.
        if [ -f "$TERMUX_PKG_BUILDDIR/conffiles" ]; then
                grep -vE '^etc/termux/mirrors/(asia|chinese_mainland|europe|north_america|oceania|russia)/' \
                        "$TERMUX_PKG_BUILDDIR/conffiles" > "$TERMUX_PKG_BUILDDIR/conffiles.emacshell" || true
                mv "$TERMUX_PKG_BUILDDIR/conffiles.emacshell" "$TERMUX_PKG_BUILDDIR/conffiles"
        fi

        cat > "$TERMUX_PREFIX/bin/pkg" <<-EMACSHELL_PKG
                #!${TERMUX_PREFIX}/bin/bash
                # emacshell: custom-prefix pkg wrapper v3 (never rotates to upstream com.termux mirrors; skips apt update when no newer release exists)
                set -eu

                if [[ "\$(id -u)" == "0" ]]; then
                        echo "Error: Cannot run 'pkg' command as root"
                        exit 1
                fi

                source "${TERMUX_PREFIX}/bin/termux-setup-package-manager" || exit 1
                MIRROR_BASE_DIR="${TERMUX_PREFIX}/etc/termux/mirrors"
                REPO_TAG="${emacshell_repo_tag}"
                REPO_URL="${emacshell_repo_url}"
                REPO_LINE="deb [trusted=yes] \${REPO_URL} ./"
                LISTS_DIR="${TERMUX_PREFIX}/var/lib/apt/lists"
                LIST_PREFIX="${emacshell_list_prefix}"
                RELEASE_FILE="\${LISTS_DIR}/\${LIST_PREFIX}Release"
                METADATA_FILE="\${LISTS_DIR}/\${LIST_PREFIX}Packages"
                ETAG_FILE="\${LISTS_DIR}/.emacshell-\${REPO_TAG}.etag"
                PENDING_ETAG_FILE="\${LISTS_DIR}/.emacshell-\${REPO_TAG}.etag.pending"
                PKGCACHE_FILE="${emacshell_cache_dir}/apt/pkgcache.bin"

                show_help() {
                        local cache_size
                        local cache_dir=""
                        if [ "\$TERMUX_APP_PACKAGE_MANAGER" = "apt" ]; then
                                cache_dir="${emacshell_cache_dir}/apt/archives"
                        elif [ "\$TERMUX_APP_PACKAGE_MANAGER" = "pacman" ]; then
                                cache_dir="${TERMUX_PREFIX}/var/cache/pacman/pkg"
                        fi
                        cache_size=\$(du -sh "\$cache_dir" 2>/dev/null | cut -f1)

                        echo 'Usage: pkg [--check-mirror] command [arguments]'
                        echo
                        echo "A tool for managing \$TERMUX_APP_PACKAGE_MANAGER packages."
                        echo '  --check-mirror forces a check of the emacshell repository'
                        echo
                        echo 'Commands:'
                        echo
                        echo "  autoclean            - Remove all outdated packages from \$TERMUX_APP_PACKAGE_MANAGER cache."
                        echo "  clean                - Remove all packages from \$TERMUX_APP_PACKAGE_MANAGER cache."
                        [ -n "\$cache_size" ] && echo "                         Using \$cache_size now."
                        echo '  files <packages>     - Show all files installed by packages.'
                        echo '  install <packages>   - Install specified packages.'
                        echo '  list-all             - List all packages available in repositories.'
                        echo '  list-installed       - List installed packages.'
                        echo '  reinstall <packages> - Reinstall specified installed packages at the latest version.'
                        echo '  search <query>       - Search package by query.'
                        echo '  show <packages>      - Show basic metadata, such as dependencies.'
                        echo '  uninstall <packages> - Uninstall specified packages. Configuration files will be left intact.'
                        echo '  upgrade              - Upgrade all installed packages to the latest version.'
                        echo "  update               - Update \$TERMUX_APP_PACKAGE_MANAGER databases from configured repositories."
                        exit 1
                }

                check_mirror() {
                        local mirror="\${1%/}"
                        local timeout="\${2-10}"
                        timeout "\$((timeout + 1))" curl --head --fail --connect-timeout "\$timeout" --location --user-agent "Termux-PKG/2.0 mirror-checker (termux-tools) Emacshell (${emacshell_pkg})" "\$mirror/Release" >/dev/null 2>&1
                }

                last_modified() {
                        local mtime now
                        mtime=\$(date -r "\$1" '+%s')
                        now=\$(date '+%s')
                        echo \$((now - mtime))
                }

                local_packages_file() {
                        if [ -s "\$METADATA_FILE" ]; then
                                echo "\$METADATA_FILE"
                                return 0
                        fi
                        local f
                        for f in "\${METADATA_FILE}".*; do
                                if [ -s "\$f" ]; then
                                        echo "\$f"
                                        return 0
                                fi
                        done
                        return 1
                }

                has_local_repo_index() {
                        [ -s "\$RELEASE_FILE" ] && local_packages_file >/dev/null 2>&1
                }

                has_extra_apt_sources() {
                        local sources="${TERMUX_PREFIX}/etc/apt/sources.list"
                        local sources_d="${TERMUX_PREFIX}/etc/apt/sources.list.d"
                        if [ -f "\$sources" ]; then
                                while IFS= read -r line || [ -n "\$line" ]; do
                                        if [[ "\$line" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && [ "\$line" != "\$REPO_LINE" ]; then
                                                return 0
                                        fi
                                done < "\$sources"
                        fi
                        if [ -d "\$sources_d" ]; then
                                local list_file
                                for list_file in "\$sources_d"/*.list; do
                                        [ -f "\$list_file" ] || continue
                                        if grep -qE '^[[:space:]]*deb(-src)?[[:space:]]+' "\$list_file"; then
                                                return 0
                                        fi
                                done
                        fi
                        return 1
                }

                ensure_pkgcache() {
                        has_local_repo_index || return 0
                        mkdir -p "${emacshell_cache_dir}/apt/archives/partial" "\${LISTS_DIR}/partial"
                        local pkg_file
                        pkg_file="\$(local_packages_file)" || return 0
                        if [ ! -s "\$PKGCACHE_FILE" ] || [ "\$RELEASE_FILE" -nt "\$PKGCACHE_FILE" ] || [ "\$pkg_file" -nt "\$PKGCACHE_FILE" ] || [ "${TERMUX_PREFIX}/etc/apt/sources.list" -nt "\$PKGCACHE_FILE" ]; then
                                apt-cache gencaches >/dev/null 2>&1 || true
                        fi
                }

                check_remote_release_status() {
                        rm -f "\$PENDING_ETAG_FILE"
                        if ! has_local_repo_index; then
                                # Fresh install: HEAD the Release so the ETag
                                # lands in PENDING_ETAG_FILE and
                                # run_apt_update_with_etag saves it after apt
                                # update -- every successful update must leave
                                # an ETag behind, or fresh installs re-fetch
                                # forever (the emulator lane asserts the file
                                # after ONE update).
                                local fresh_ua fresh_hdrs fresh_etag
                                fresh_ua="Termux-PKG/2.0 release-checker (termux-tools) Emacshell (${emacshell_pkg})"
                                fresh_hdrs="\$(timeout 12 curl -fsSLI --connect-timeout 8 --max-time 10 --user-agent "\$fresh_ua" "\$REPO_URL/Release" 2>/dev/null || true)"
                                fresh_etag="\$(printf '%s\n' "\$fresh_hdrs" | tr -d '\r' | awk 'tolower(\$1)=="etag:" {val=\$0} END{sub(/^[^:]*:[[:space:]]*/, "", val); print val}')"
                                [ -n "\$fresh_etag" ] && printf '%s' "\$fresh_etag" > "\$PENDING_ETAG_FILE" 2>/dev/null || true
                                echo "changed"
                                return 0
                        fi
                        local ua="Termux-PKG/2.0 release-checker (termux-tools) Emacshell (${emacshell_pkg})"
                        if [ -s "\$ETAG_FILE" ]; then
                                local saved_etag head_hdrs remote_etag
                                saved_etag="\$(cat "\$ETAG_FILE" 2>/dev/null || true)"
                                head_hdrs="\$(timeout 12 curl -fsSLI --connect-timeout 8 --max-time 10 --user-agent "\$ua" "\$REPO_URL/Release" 2>/dev/null || true)"
                                remote_etag="\$(printf '%s\n' "\$head_hdrs" | tr -d '\r' | awk 'tolower(\$1)=="etag:" {val=\$0} END{sub(/^[^:]*:[[:space:]]*/, "", val); print val}')"
                                if [ -n "\$saved_etag" ] && [ -n "\$remote_etag" ] && [ "\$saved_etag" = "\$remote_etag" ]; then
                                        echo "unchanged"
                                        return 0
                                fi
                        fi
                        local tmp_rel tmp_hdr new_etag
                        tmp_rel="\$(mktemp)"
                        tmp_hdr="\$(mktemp)"
                        if timeout 20 curl -fsSL --connect-timeout 10 --max-time 18 --user-agent "\$ua" -D "\$tmp_hdr" -o "\$tmp_rel" "\$REPO_URL/Release" 2>/dev/null; then
                                new_etag="\$(tr -d '\r' < "\$tmp_hdr" | awk 'tolower(\$1)=="etag:" {val=\$0} END{sub(/^[^:]*:[[:space:]]*/, "", val); print val}')"
                                if cmp -s "\$tmp_rel" "\$RELEASE_FILE"; then
                                        [ -n "\$new_etag" ] && printf '%s' "\$new_etag" > "\$ETAG_FILE" 2>/dev/null || true
                                        rm -f "\$tmp_rel" "\$tmp_hdr"
                                        echo "unchanged"
                                        return 0
                                fi
                                [ -n "\$new_etag" ] && printf '%s' "\$new_etag" > "\$PENDING_ETAG_FILE" 2>/dev/null || true
                                rm -f "\$tmp_rel" "\$tmp_hdr"
                                echo "changed"
                                return 0
                        fi
                        rm -f "\$tmp_rel" "\$tmp_hdr"
                        echo "offline"
                }

                run_apt_update_with_etag() {
                        rm -f "\$ETAG_FILE"
                        apt update
                        if [ -s "\$PENDING_ETAG_FILE" ]; then
                                mv -f "\$PENDING_ETAG_FILE" "\$ETAG_FILE" 2>/dev/null || rm -f "\$PENDING_ETAG_FILE"
                        fi
                }

                run_smart_update() {
                        local allow_offline="\${1:-false}"
                        if has_extra_apt_sources; then
                                apt update
                                return
                        fi
                        local status
                        status="\$(check_remote_release_status)"
                        case "\$status" in
                                unchanged)
                                        ensure_pkgcache
                                        touch "\$PKGCACHE_FILE" 2>/dev/null || true
                                        echo "[*] emacshell-packages (\${REPO_TAG}) is already at the latest release; skipping index fetch."
                                        ;;
                                changed)
                                        run_apt_update_with_etag
                                        ;;
                                offline)
                                        if [ "\$allow_offline" = "true" ] && has_local_repo_index; then
                                                ensure_pkgcache
                                                echo "[!] Could not reach \${REPO_URL}; using cached package index."
                                        else
                                                apt update
                                        fi
                                        ;;
                        esac
                }

                select_mirror() {
                        local sources="${TERMUX_PREFIX}/etc/apt/sources.list"
                        local sources_d="${TERMUX_PREFIX}/etc/apt/sources.list.d"
                        mkdir -p "\$(dirname "\$sources")"
                        local needs_rewrite="false"
                        local has_repo_line="false"
                        if [ ! -f "\$sources" ]; then
                                needs_rewrite="true"
                        else
                                while IFS= read -r line || [ -n "\$line" ]; do
                                        if [ "\$line" = "\$REPO_LINE" ]; then
                                                has_repo_line="true"
                                        elif [[ "\$line" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && [[ "\$line" != *"emacshell-packages"* ]] && [[ "\$line" != *"# emacshell-keep"* ]]; then
                                                needs_rewrite="true"
                                        fi
                                done < "\$sources"
                                [ "\$has_repo_line" = "true" ] || needs_rewrite="true"
                        fi

                        if [ "\$needs_rewrite" = "true" ]; then
                                local tmp
                                tmp="\$(mktemp)"
                                {
                                        if [ -f "\$sources" ]; then
                                                while IFS= read -r line || [ -n "\$line" ]; do
                                                        if [[ "\$line" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && [[ "\$line" != *"emacshell-packages"* ]] && [[ "\$line" != *"# emacshell-keep"* ]]; then
                                                                echo "# emacshell: disabled incompatible repo line (com.termux-prefixed)"
                                                                echo "# \$line"
                                                        else
                                                                echo "\$line"
                                                        fi
                                                done < "\$sources"
                                        fi
                                        if [ "\$has_repo_line" != "true" ]; then
                                                echo "# emacshell: custom-prefix apt repository"
                                                echo "\$REPO_LINE"
                                        fi
                                } > "\$tmp"
                                mv -f "\$tmp" "\$sources"
                        fi

                        if [ -d "\$sources_d" ]; then
                                local list_file
                                for list_file in "\$sources_d"/*.list; do
                                        [ -f "\$list_file" ] || continue
                                        if grep -qE '^[[:space:]]*deb(-src)?[[:space:]]+' "\$list_file" && ! grep -q "emacshell-packages" "\$list_file"; then
                                                rm -f "\$list_file"
                                        fi
                                done
                        fi

                        if [ "\$force_check_mirror" = "true" ]; then
                                echo "Checking availability of emacshell repository:"
                                echo -n "[*] \$REPO_URL: "
                                if check_mirror "\$REPO_URL"; then
                                        echo "ok"
                                else
                                        echo "bad"
                                        exit 1
                                fi
                        fi
                }

                update_apt_cache() {
                        if has_extra_apt_sources; then
                                if [ ! -e "\$PKGCACHE_FILE" ] || ! has_local_repo_index; then
                                        apt update
                                        return
                                fi
                                local cache_modified sources_modified
                                cache_modified=\$(last_modified "\$PKGCACHE_FILE")
                                sources_modified=\$(last_modified "${TERMUX_PREFIX}/etc/apt/sources.list")
                                if (( sources_modified <= cache_modified )) || (( cache_modified > 1200 )); then
                                        apt update
                                fi
                                return
                        fi
                        if ! has_local_repo_index; then
                                run_apt_update_with_etag
                                return
                        fi
                        ensure_pkgcache
                        if [ ! -e "\$PKGCACHE_FILE" ]; then
                                run_smart_update true
                                return
                        fi
                        local cache_modified sources_modified
                        cache_modified=\$(last_modified "\$PKGCACHE_FILE")
                        sources_modified=\$(last_modified "${TERMUX_PREFIX}/etc/apt/sources.list")
                        if (( sources_modified <= cache_modified )) || (( cache_modified > 1200 )); then
                                local status
                                status="\$(check_remote_release_status)"
                                case "\$status" in
                                        unchanged)
                                                touch "\$PKGCACHE_FILE" 2>/dev/null || true
                                                ;;
                                        changed)
                                                run_apt_update_with_etag
                                                ;;
                                        offline)
                                                ;;
                                esac
                        fi
                }

                force_check_mirror=false
                if [ "\${1-}" = "--check-mirror" ]; then
                        force_check_mirror=true
                        shift 1
                fi

                if [[ \$# = 0 || \$(echo "\$1" | grep "^h") ]]; then
                        show_help
                fi

                CMD="\$1"
                shift 1
                ERROR=false

                case "\$TERMUX_APP_PACKAGE_MANAGER" in
                        apt)
                                case "\$CMD" in
                                        f*) dpkg -L "\$@";;
                                        sh*|inf*) ensure_pkgcache; apt show "\$@";;
                                        add|i*) select_mirror; update_apt_cache; apt install "\$@";;
                                        autoc*) apt autoclean;;
                                        cl*) apt clean;;
                                        list-a*) ensure_pkgcache; apt list "\$@";;
                                        list-i*) apt list --installed "\$@";;
                                        rei*) apt install --reinstall "\$@";;
                                        se*) select_mirror; update_apt_cache; apt search "\$@";;
                                        un*|rem*|rm|del*) apt remove "\$@";;
                                        upd*) select_mirror; run_smart_update false;;
                                        up|upg*) select_mirror; run_smart_update true; apt full-upgrade "\$@";;
                                        *) ERROR=true;;
                                esac;;
                        pacman)
                                case "\$CMD" in
                                        f*) pacman -Ql "\$@";;
                                        sh*|inf*) pacman -Qi "\$@";;
                                        add|i*) pacman -Sy --needed "\$@";;
                                        autoc*) pacman -Sc;;
                                        cl*) pacman -Scc;;
                                        list-a*) pacman -Sl "\$@";;
                                        list-i*) pacman -Q "\$@";;
                                        rei*) pacman -S "\$@";;
                                        se*) pacman -Sys "\$@";;
                                        un*|rem*|rm|del*) pacman -Rcns "\$@";;
                                        upd*) pacman -Sy "\$@";;
                                        up|upg*) pacman -Syu "\$@";;
                                        *) ERROR=true;;
                                esac;;
                esac

                if \$ERROR; then
                        echo "Unknown command: '\$CMD' (run 'pkg help' for usage information)"
                        exit 1
                fi
        EMACSHELL_PKG
        chmod 0700 "$TERMUX_PREFIX/bin/pkg"

        cat > "$TERMUX_PREFIX/bin/termux-change-repo" <<-EMACSHELL_TCR
                #!${TERMUX_PREFIX}/bin/bash
                # emacshell: custom-prefix termux-change-repo
                set -eu
                if [ "\${1-}" = "--help" ] || [ "\${1-}" = "-help" ]; then
                        echo "Usage: termux-change-repo"
                        echo "Configures apt to use the emacshell custom-prefix repository."
                        exit 0
                fi
                echo "[*] This app uses its own custom-prefix repository (${emacshell_repo_tag})."
                pkg --check-mirror update
        EMACSHELL_TCR
        chmod 0700 "$TERMUX_PREFIX/bin/termux-change-repo"

        TERMUX_PKG_CONFFILES="$(cat "$TERMUX_PKG_BUILDDIR/conffiles")"
}'''
src = src.replace(target, replacement, 1)
p.write_text(src, encoding="utf-8")
EMACSHELL_PY
if ! grep -q 'TERMUX_PKG_REVISION=2' "${termux_tools_build}" \
   || ! grep -q 'emacshell: custom-prefix pkg wrapper' "${termux_tools_build}"; then
    echo "error: ${termux_tools_build} patch 9 not applied; the pinned tree changed -- re-derive the emacshell patches (REVIEW.org 'Bootstrap upstream patches')" >&2
    exit 1
fi

# Parse-gate EVERY patched shell file BEFORE the two-hour docker
# build.  A heredoc that never terminates (<<- strips leading TABs
# only, so a space-indented terminator is invisible to the shell)
# turns build.sh into one giant heredoc body and dies 45 minutes
# deep inside the container with a baffling unclosed-brace error
# (run 46362750683) instead of HERE, in seconds.  The gate also
# covers the one-retry lane, which re-enters this script with the
# tree already patched.
for emacshell_patched_file in "${properties_file}" "${bootstraps_file}" \
                              "${download_file}" "${termux_am_build}" \
                              "${dialog_build}" "${termux_tools_build}"; do
    bash -n "${emacshell_patched_file}" || {
        echo "error: patched ${emacshell_patched_file} does not parse (bash -n); fix the emacshell patch before docker" >&2
        exit 1
    }
done

# Patch 11: seed emacshell-owned package recipes into the tree.
#   packages/<name> in THIS repo is an emacshell-native termux-package
#   recipe (pkg-agnostic extras for the emacshell-packages apt repo,
#   NOT part of any bootstrap).  packages.yml builds them on demand via
#   its extra_packages input; this seeding step is what makes the
#   recipe visible to build-package.sh inside the pinned tree.
#   (2026-11-30: password-store-android moved OUT to its own repo —
#   khaalidrafi/password-store-android — per the no-bundling law; the
#   seeding mechanism stays for future emacshell-native extras.)
for emacshell_pkg_dir in "${ROOT}/packages"/*; do
    [ -d "${emacshell_pkg_dir}" ] || continue
    pkg_name="$(basename "${emacshell_pkg_dir}")"
    [ -f "${emacshell_pkg_dir}/build.sh" ] || {
        echo "error: packages/${pkg_name} has no build.sh; not a package recipe" >&2
        exit 1
    }
    mkdir -p "${src}/packages/${pkg_name}"
    cp -R "${emacshell_pkg_dir}/." "${src}/packages/${pkg_name}/"
    echo "seeded packages/${pkg_name} into the termux-packages tree"
done

# --- mirror overrides -----------------------------------------------------------
# Single-origin hosts that time out from GitHub runner IPs get their
# tarball from a mirror instead -- identical artifacts, so the per-
# package sha256 pins stay untouched.  2026-12-06/07: nano-editor.org
# killed both bootstrap flavors this way (curl's full retry ladder
# exhausted, "Connection timed out after 30002 milliseconds", runs
# 47653940841 termux + the 0.1.7 train's distro lane); nano is a GNU
# package and ftp.gnu.org serves the same 9.3 release tarball.
# Each entry: <package> <old-url-prefix> <new-url-prefix>.
mirror_overrides=(
    "nano https://nano-editor.org/dist/latest/nano- https://ftp.gnu.org/gnu/nano/nano-"
)
for entry in "${mirror_overrides[@]}"; do
    read -r pkg old_prefix new_prefix <<< "${entry}"
    pkg_build="${src}/packages/${pkg}/build.sh"
    if [ -f "${pkg_build}" ] && grep -q "${old_prefix}" "${pkg_build}"; then
        echo "mirror override: ${pkg} ${old_prefix} -> ${new_prefix}"
        sed -i "s|${old_prefix}|${new_prefix}|g" "${pkg_build}"
    fi
done

# --- run the upstream docker builder ------------------------------------------
# TERMUX_DOCKER_EXEC_EXTRA_ARGS is how run-docker.sh forwards environment
# into the container (it does not propagate the caller's env by itself).
build_args=(./scripts/build-bootstraps.sh --architectures "${ARCH}")
if [ "${flavor}" = "distro" ]; then
    # proot + proot-distro ride along in the distro bootstrap so that
    # `M-x emacshell-distro-login' needs no network round-trip on first
    # boot.  (--add appends one package per flag.)
    build_args+=(--add proot --add proot-distro)
fi

(
    cd "${src}"
    # The MODERN variable name is what properties.sh actually consumes
    # (the old name is a derived alias at the pinned tree); export both
    # so the invocation keeps working across pin bumps in either
    # direction.  Note the patch step above is still REQUIRED: even the
    # modern name is clobbered by the upstream hard assignment without
    # it.
    TERMUX_DOCKER_EXEC_EXTRA_ARGS="--env TERMUX_APP__PACKAGE_NAME=${app_id} --env TERMUX_APP_PACKAGE=${app_id}" \
        ./scripts/run-docker.sh "${build_args[@]}"
)

# --- collect the output --------------------------------------------------------
zip_path="$(find "${src}" -maxdepth 3 -name "bootstrap-${ARCH}.zip" -print -quit)"
if [ -z "${zip_path}" ]; then
    echo "error: no bootstrap-${ARCH}.zip produced under ${src}" >&2
    exit 1
fi

out_dir="bootstrap/${flavor}"
mkdir -p "${out_dir}"
cp -f "${zip_path}" "${out_dir}/bootstrap-${ARCH}.zip"

# Patch 7 (applied to the PRODUCT, not the tree): rewrite
# etc/apt/sources.list inside the produced bootstrap so the prefix is
# BORN pointing at this appIdBase's own packages repository.  The
# bootstrap's apt package ships the upstream termux-main line; on
# device, TermuxInstaller.fixAptSourcesList rewrites it at install time
# and site-start.el repairs older installs, but Owner order 2026-11-26
# (ready on install, no manual fix step) makes the bootstrap itself
# carry the right line from birth -- all three layers agree, and a
# future regression in any one still leaves the other two.  The
# repo/tag derivation mirrors TermuxInstaller.getEmacshellRepoTag and
# getEmacshellRepoBase (the repo is built per appIdBase; a personalized
# prefix must not be pointed at the emacshell-base repo, 2026-11-30),
# and a personalized base's repository is served by its OWN repo
# (khaalidrafi/<base>-android), never by this one (Owner order
# 2026-11-30: nothing personalized belongs to emacshell).  The zip
# entry is replaced in place; the sha256 below is computed AFTER the
# rewrite, so the pin commits the rewritten zip.
repo_base="${app_id#tech.khalidrafi.}"
repo_base="${repo_base%.termux}"
repo_base="${repo_base%.distro}"
repo_name="emacshell"
repo_tag="emacshell-packages"
case "${repo_base}" in
    ""|emacshell) ;; # emacshell base: bare name (ABI)
    *)
        repo_name="${repo_base}-android"
        repo_tag="${repo_base}-packages"
        ;;
esac
if [ "${flavor}" = "distro" ]; then
    repo_tag="${repo_tag}-distro"
fi
repo_tag="${repo_tag}-v1"
rewrite_dir="$(mktemp -d)"
mkdir -p "${rewrite_dir}/etc/apt"
{
    echo "# emacshell: this app's own repository (written into the bootstrap at build time; upstream repos are com.termux-prefixed)."
    echo "deb [trusted=yes] https://github.com/khaalidrafi/${repo_name}/releases/download/${repo_tag} ./"
} > "${rewrite_dir}/etc/apt/sources.list"
(
    cd "${rewrite_dir}"
    zip --quiet "${ROOT}/${out_dir}/bootstrap-${ARCH}.zip" etc/apt/sources.list
)
rm -rf "${rewrite_dir}"
# fail-loud: the entry must now carry the emacshell repository
if ! unzip -p "${out_dir}/bootstrap-${ARCH}.zip" etc/apt/sources.list \
        | grep -q "releases/download/${repo_tag}"; then
    echo "error: the bootstrap's etc/apt/sources.list does not name the ${repo_tag} repository (zip rewrite failed)" >&2
    exit 1
fi
# fail-loud: Patch 9 checks -- pkg must enforce emacshell-packages and no
# upstream mirror directories may remain in etc/termux/mirrors/.
if ! unzip -p "${out_dir}/bootstrap-${ARCH}.zip" bin/pkg \
        | grep -q "emacshell: custom-prefix pkg wrapper"; then
    echo "error: the bootstrap's bin/pkg does not carry Patch 9 (custom-prefix pkg wrapper)" >&2
    exit 1
fi
if unzip -l "${out_dir}/bootstrap-${ARCH}.zip" | grep -qE 'etc/termux/mirrors/(asia|chinese_mainland|europe|north_america|oceania|russia)/'; then
    echo "error: upstream com.termux mirror directories survived into the bootstrap zip" >&2
    exit 1
fi
if ! unzip -p "${out_dir}/bootstrap-${ARCH}.zip" etc/termux/mirrors/default \
        | grep -q "releases/download/${repo_tag}"; then
    echo "error: etc/termux/mirrors/default does not point to ${repo_tag}" >&2
    exit 1
fi

hash="$(sha256sum "${out_dir}/bootstrap-${ARCH}.zip" | awk '{print $1}')"

echo
echo "Bootstrap for flavor '${flavor}' written to ${out_dir}/bootstrap-${ARCH}.zip"
echo "  sha256: ${hash}"
echo
echo "Next (pins are committed deliberately, never automatically):"
echo "  1. Review this build (it ran in a pinned docker image; see SECURITY.md)."
if [ "${repo_base}" = "emacshell" ]; then
    echo "  2. Write the sha256 above into pins/bootstrap-${flavor}.sha256,"
else
    echo "  2. Write the sha256 above into pins/bootstrap-${repo_base}-${flavor}.sha256"
    echo "     (in the ${repo_name} repo, whose CI builds its own packages"
    echo "      repository -- nothing personalized is built by emacshell)."
fi
echo "     replacing the PLACEHOLDER line."
echo "  3. Re-run the Gradle build, which verifies the pin before embedding"
echo "     the zip into libtermux-bootstrap.so."
