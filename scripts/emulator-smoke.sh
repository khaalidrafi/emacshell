#!/bin/sh
# Emacshell emulator smoke suite (invoked by .github/workflows/emulator.yml).
#
# WHY this file exists (run 45244076439): the android-emulator-runner
# action's parseScript() splits the `script:` input on newlines and runs
# EVERY line as its own `sh -c <line>` process -- so variables set on
# one line (APP_APK, TEST_APK, RC) are EMPTY on the lines that use
# them, and the suite died with "no app APK produced" although the
# assemble step had just succeeded.  Keeping the whole suite in this
# committed script and the `script:` input to the single line
#     sh scripts/emulator-smoke.sh
# gives every step below one process and one shell state.
#
# POSIX sh (dash) only: no `set -o pipefail`, no PIPESTATUS, no bash
# arrays (run 45193434006 died on exactly `set -o pipefail`).
set -eux

# APK selection must be DETERMINISTIC: the assemble step also builds
# the RELEASE APK (for the release-install gate below), and find's
# traversal order is filesystem state, not a promise -- run 46305235963
# picked the UNSIGNED release artifact as the "app APK" here and died
# with INSTALL_PARSE_FAILED_NO_CERTIFICATES.  The instrumentation
# suite runs against the DEBUG build (pm grant + the debug-only
# software-rendering manifest overlay); the release gate below
# installs the release artifact itself.
APP_APK="$(find app/build/outputs/apk -path '*termux/debug/*' -name '*.apk' ! -name '*androidTest*' | head -n1)"
TEST_APK="$(find app/build/outputs/apk -path '*termux/debug/*' -name '*androidTest*.apk' | head -n1)"
[ -n "${APP_APK}" ] || { echo "::error::no debug app APK produced"; exit 1; }
[ -n "${TEST_APK}" ] || { echo "::error::no androidTest APK produced"; exit 1; }

adb install -r "${APP_APK}"
adb install -r "${TEST_APK}"

# Pre-grant the dangerous permissions the merged manifest requests, so
# no runtime permission dialog can appear over the activity under test
# (run 45255178990: a GrantPermissionsActivity raced the suite and the
# HWUI teardown).  pm grant fails for permissions the target SDK makes
# implicit -- that failure is expected and ignored.
# PKG: the applicationId under test.  Default is the emacshell base
# (this repo's own lane); a personalized downstream lane exports
# EMACSHELL_SMOKE_PKG / EMACSHELL_SMOKE_APP_ID_BASE / EMACSHELL_SMOKE_FEATURES
# for its own id and feature set -- the script itself is base-agnostic.
PKG="${EMACSHELL_SMOKE_PKG:-tech.khalidrafi.emacshell.termux}"
for perm in android.permission.WRITE_EXTERNAL_STORAGE \
            android.permission.READ_EXTERNAL_STORAGE \
            android.permission.POST_NOTIFICATIONS \
            android.permission.READ_CONTACTS \
            android.permission.CAMERA \
            android.permission.RECORD_AUDIO; do
  adb shell pm grant "${PKG}" "${perm}" 2>/dev/null || true
done

# am instrument -w streams until the suite finishes; capture the log
# for the artifact upload.  Its exit code ALONE is not a verdict:
# run 45253125133 proved `am instrument -w` can exit 0 after the app
# process crashed before any test ran ("Process crashed before
# executing the test(s)", INSTRUMENTATION_CODE: 0) -- a false green
# that hid the launch crash for a whole run.  So the log itself is
# checked: a crash marker fails the suite, and a successful ERT-style
# "OK (N tests)" line is REQUIRED for a pass.
adb shell am instrument -w \
  "${PKG}.test/androidx.test.runner.AndroidJUnitRunner" \
  > instrumentation.log 2>&1
RC=$?

# Always leave a logcat behind for crash diagnosis, even on success.
adb logcat -d > emacshell-logcat.txt || true

cat instrumentation.log
echo "instrument exit code: ${RC}"

if grep -q 'Process crashed' instrumentation.log; then
  echo "::error::the app process crashed before/during the tests (see logcat artifact)"
  exit 1
fi
if ! grep -q 'OK ([0-9]* test' instrumentation.log; then
  echo "::error::no successful test-run summary in instrumentation.log; treating as failure"
  exit 1
fi

# --- startup-marker gate (Owner order 2026-12-01) ---------------------------------
# EMACSHELL_STARTUP_OK (printed by emacshell-personalize.el to
# external-debugging-output once the GUI frame is up and every
# auto-load pack has been attempted) is THE launch gate: the suite
# above proves the process lived, this proves Emacs actually reached
# a ready frame -- the launch crash a downstream 0.1.3 release shipped (dead config at
# window-setup time with the process still alive) would have failed
# exactly here.  EMACSHELL_SMOKE_STARTUP_MARKER overrides the marker
# name for downstream lanes whose pack prints its own line; the
# literal `none` skips the gate (not recommended).
STARTUP_MARKER="${EMACSHELL_SMOKE_STARTUP_MARKER:-EMACSHELL_STARTUP_OK}"
if [ "${STARTUP_MARKER}" != "none" ]; then
  if grep -q "${STARTUP_MARKER}" emacshell-logcat.txt; then
    echo "startup marker seen: ${STARTUP_MARKER}"
  else
    echo "::error::no ${STARTUP_MARKER} line in logcat -- Emacs never reached a ready frame (see emacshell-logcat.txt)"
    # Stage probes from the init assets and emacshell-personalize.el
    # name the last live stage: no probe at all => the port loads NO
    # init file; the early-init probe but no init probe => init.el
    # never loads; the init probe but no site-start probe =>
    # EMACSLOADPATH/load-path issue; the site-start probe but no pass
    # probe => neither the hook nor the fallback timer ran; the pass
    # probe but no marker => a pack load blocks.
    if probes="$(grep -E 'EMACSHELL_(EARLY_INIT|INIT|PERSONALIZE)' emacshell-logcat.txt)"; then
      echo "$probes" | sed 's/^/probe: /'
    else
      echo "probe: no EMACSHELL_* probe line at all -- no early-init, no init, no site-start ever loaded"
    fi
    exit 1
  fi
fi

if [ "${RC}" -ne 0 ]; then
  exit "${RC}"
fi

# --- release-APK install gate -----------------------------------------------------
# WHY (Owner report, 2026-11-30): the personalized v0.1.0 release APKs
# were unsigned artifacts, and Android refused them with "App not
# installed as package appears to be invalid".  No test covered the
# RELEASE artifact -- the suite above only installs the debug APK the
# emulator-runner auto-signs.  This gate assembles the release APK the
# way the release builds do (feature flags included), signs it with an
# EPHEMERAL CI key (the real release key is a repo secret, never
# here), and proves Android actually INSTALLS it: adb install, the
# package appears, the AutofillService component exists, then
# uninstall.  Unsigned or otherwise broken release APKs turn this gate
# red instead of shipping to the Owner's device.
REL_APK="$(find app/build/outputs/apk -path '*release*' -name '*.apk' \
  ! -name '*androidTest*' | head -n1)"
if [ -z "${REL_APK}" ]; then
  echo "assembling the release APK (with the feature flags)"
  chmod +x gradlew
  APP_ID_BASE="${EMACSHELL_SMOKE_APP_ID_BASE:-emacshell}"
  FEATURES="${EMACSHELL_SMOKE_FEATURES:-autofill}"
  ./gradlew --no-daemon --stacktrace -PgnuApkApi=29 \
    "-Papp.appIdBase=${APP_ID_BASE}" \
    "-Pemacs.features=${FEATURES}" assembleTermuxRelease
  REL_APK="$(find app/build/outputs/apk -path '*release*' -name '*.apk' \
    ! -name '*androidTest*' | head -n1)"
fi
[ -n "${REL_APK}" ] || { echo "::error::no release APK produced"; exit 1; }
echo "release APK under test: ${REL_APK}"

CI_KS="${PWD}/ci-install-test.jks"
rm -f "${CI_KS}"
keytool -genkeypair -keystore "${CI_KS}" -alias ci-install-test \
  -keyalg RSA -keysize 2048 -validity 3650 \
  -storepass ci-install-test -keypass ci-install-test \
  -dname "CN=CI Install Test,O=emacshell,C=US" >/dev/null 2>&1
APKSIGNER="${ANDROID_HOME}/build-tools/35.0.0/apksigner"
"${APKSIGNER}" sign --ks "${CI_KS}" --ks-pass pass:ci-install-test \
  --key-pass pass:ci-install-test "${REL_APK}"
"${APKSIGNER}" verify --print-certs "${REL_APK}" >/dev/null
rm -f "${CI_KS}"

# The debug build installed above has a different signature: remove it
# so the release artifact installs cleanly as a first install.
adb uninstall "${PKG}" >/dev/null 2>&1 || true
adb install "${REL_APK}"
adb shell pm list packages | grep -q "${PKG}\$" \
  || { echo "::error::release APK installed but package not listed"; exit 1; }
adb shell dumpsys package "${PKG}" \
  | grep -q 'EmacshellAutofillService' \
  || { echo "::error::autofill service component missing from the installed release APK"; exit 1; }
echo "release APK install gate: GREEN (installed, package present, autofill service present)"
adb uninstall "${PKG}" >/dev/null 2>&1 || true
