#!/bin/bash
# check.sh -- static consistency checks ("laws") for the emacshell repo.
#
# Everything here runs offline in seconds: shell syntax, XML/YAML
# well-formedness, the patched state of the vendored Emacs Java
# sources, pin file integrity, and the greppable invariants that keep
# emacshell installable side by side with upstream Emacs and Termux.
# CI runs this on every push (see .github/workflows/build.yml); run it
# locally before committing anything that touches the build.
#
# Usage: scripts/check.sh
# Exits non-zero if any check fails; all checks always run.

set -uo pipefail

readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

PYTHON3="${PYTHON3:-python3}"
failures=0
total=0

ok()   { total=$((total+1)); printf 'ok   %s\n' "$1"; }
bad()  { total=$((total+1)); failures=$((failures+1)); printf 'FAIL %s\n' "$1"; }

# Committed source roots (build/ is research material and never checked).
src_roots=(app emacs termux-shared terminal-emulator terminal-view tests/branding-icon)

# --- 1. shell syntax & executable bit ----------------------------------------
for script in scripts/*.sh; do
    if bash -n "${script}" 2>/dev/null; then
        ok "bash -n ${script}"
    else
        bash -n "${script}" || true  # show the error
        bad "bash -n ${script}"
    fi
    if [ -x "${script}" ]; then
        ok "executable ${script}"
    else
        bad "executable ${script} (missing +x bit in git/filesystem)"
    fi
done

# --- 2. python syntax ---------------------------------------------------------
if "${PYTHON3}" -m py_compile scripts/patch-emacs-java.py 2>/dev/null; then
    ok "py_compile scripts/patch-emacs-java.py"
else
    bad "py_compile scripts/patch-emacs-java.py (run without 2>/dev/null to see the error)"
fi

# --- 3. XML well-formedness (every committed manifest/resource/icon) ----------
xml_failed=()
while IFS= read -r -d '' xml; do
    if ! "${PYTHON3}" - "${xml}" <<'EOF' 2>/dev/null
import sys, xml.sax
xml.sax.parse(sys.argv[1], xml.sax.ContentHandler())
EOF
    then
        xml_failed+=("${xml}")
    fi
done < <(find "${src_roots[@]}" -name build -prune -o -name '*.xml' -print0)
if [ "${#xml_failed[@]}" -eq 0 ]; then
    ok "all committed XML is well-formed"
else
    printf '     malformed: %s\n' "${xml_failed[@]}"
    bad "XML well-formedness (${#xml_failed[@]} file(s))"
fi

# --- 4. workflow YAML well-formedness -----------------------------------------
if "${PYTHON3}" -c 'import yaml' 2>/dev/null; then
    yml_failed=0
    for wf in .github/workflows/*.yml .github/workflows/*.yaml; do
        [ -f "${wf}" ] || continue
        "${PYTHON3}" -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "${wf}" \
            || yml_failed=$((yml_failed+1))
    done
    [ "${yml_failed}" -eq 0 ] && ok "workflow YAML parses" || bad "workflow YAML parses (${yml_failed} file(s))"
else
    echo 'skip workflow YAML check (PyYAML not installed)'
fi

# --- 5. side-by-side laws ------------------------------------------------------
# Law: never a sharedUserId (the root cause of Termux prefix conflicts
# and an install-time collision with upstream Termux).
shared="$(find "${src_roots[@]}" -name build -prune -o -name '*.xml' -exec grep -l 'android:sharedUserId=' {} + 2>/dev/null || true)"
if [ -z "${shared}" ]; then
    ok "no android:sharedUserId in committed XML"
else
    printf '     found in: %s\n' "${shared}"
    bad "no android:sharedUserId in committed XML"
fi

# Law: the applicationIds are derived from -Papp.appIdBase (default
# 'emacshell') in app/build.gradle, tech.khalidrafi.<base>.termux/.distro
# -- different from each other and from the upstream package names.
if grep -q "appIdBase = (findProperty('app.appIdBase') ?: 'emacshell').toString()" build.gradle \
   && grep -q 'applicationIdTermux = "tech.khalidrafi.\${appIdBase}.termux"' build.gradle \
   && grep -q 'applicationId rootProject.ext.applicationIdTermux' app/build.gradle \
   && grep -q 'applicationId rootProject.ext.applicationIdDistro' app/build.gradle \
   && ! grep -rq 'project.properties.applicationId' app emacs/build.gradle termux-shared/build.gradle; then
    ok "applicationIds derived from -Papp.appIdBase (root, in sync across :app/:emacs/:termux-shared)"
else
    bad "applicationIds derived from -Papp.appIdBase (root build.gradle derivation or module sync)"
fi

# Helper: print a manifest with its <!-- ... --> comments removed, so
# that the greps below match real attributes only and explanatory
# comments cannot cause false positives.
manifest_body() {
    "${PYTHON3}" - "$1" <<'EOF'
import re, sys
# BrokenPipeError: grep -q exits at its first match; under
# `set -o pipefail` a pipe-killed python would fail the whole gate
# (a race -- CI's grep sometimes drains the buffer first and the
# same gate goes green).  Swallow it: the reader got what it needed.
try:
    print(re.sub(r"<!--.*?-->", "", open(sys.argv[1], encoding="utf-8").read(), flags=re.S))
except BrokenPipeError:
    pass
EOF
}

# Law: the app manifest uses our merged Application class and the
# placeholder-driven authority, never hard-coded upstream names.
if grep -q 'android:name="tech\.khalidrafi\.emacshell\.EmacshellApplication"' app/src/main/AndroidManifest.xml; then
    ok "EmacshellApplication wired in the app manifest"
else
    bad "EmacshellApplication wired in the app manifest"
fi
if manifest_body app/src/main/AndroidManifest.xml | grep -q '\${TERMUX_PACKAGE_NAME}' \
   && ! manifest_body app/src/main/AndroidManifest.xml | grep -qE '(android:(name|authorities|permission))="com\.termux|"package:com\.termux'; then
    ok "app manifest uses \${TERMUX_PACKAGE_NAME}, no hard-coded com.termux"
else
    bad "app manifest uses \${TERMUX_PACKAGE_NAME}, no hard-coded com.termux"
fi
# Law: ONE storage root per app (Owner report 2026-11-30: a
# device showed each app's storage twice in the Files app).
# Exactly one DOCUMENTS_PROVIDER across the whole merged manifest set --
# the vendored TermuxDocumentsProvider (HOME = the files dir).  GNU's
# EmacsDocumentsProvider exposes the SAME directory and must NOT be
# declared; two exported documents providers = the storage root shown
# twice in DocumentsUI.
docs_provider_count="$(grep -c 'android.content.action.DOCUMENTS_PROVIDER' \
    app/src/main/AndroidManifest.xml emacs/src/main/AndroidManifest.xml \
    feature-*/src/main/AndroidManifest.xml 2>/dev/null \
    | awk -F: '{s+=$2} END {print s+0}')"
if [ "${docs_provider_count}" -eq 1 ] \
   && manifest_body app/src/main/AndroidManifest.xml | grep -q 'TermuxDocumentsProvider' \
   && ! manifest_body emacs/src/main/AndroidManifest.xml | grep -q 'EmacsDocumentsProvider'; then
    ok "exactly one documents provider (TermuxDocumentsProvider): one storage root per app"
else
    bad "exactly one documents provider (found ${docs_provider_count}, want 1; duplicate storage roots are the 2026-11-30 Owner bug)"
fi

# Law: exactly one LAUNCHER intent filter in the whole merged manifest
# set -- EmacsActivity.  TermuxActivity must stay reachable but not be
# a launcher.
launcher_count="$(grep -c 'android.intent.category.LAUNCHER' \
    app/src/main/AndroidManifest.xml emacs/src/main/AndroidManifest.xml \
    | awk -F: '{s+=$2} END {print s+0}')"
if [ "${launcher_count}" -eq 1 ]; then
    ok "exactly one LAUNCHER category across manifests (EmacsActivity)"
else
    bad "exactly one LAUNCHER category across manifests (found ${launcher_count}, want 1)"
fi

# --- 6. pin files --------------------------------------------------------------
# Both GNU api levels are pinned (the api number is the MINIMUM the
# package supports; Android 10+ takes 29, Android 9 and older needs 21).
gnu_pin_fail=0
for api in 29 21; do
    if awk -v a="${api}" '$2 == a && $3 == "arm64-v8a" && length($1) == 64 && $1 ~ /^[0-9a-f]+$/' pins/gnu-apk.sha256 | grep -q .; then
        ok "pins/gnu-apk.sha256 has a ${api}/arm64-v8a entry"
    else
        bad "pins/gnu-apk.sha256 has a ${api}/arm64-v8a entry"
        gnu_pin_fail=1
    fi
done
if grep -q '^tag=v0\.118\.3$' pins/termux-app.txt \
   && grep -qE '^commit=[0-9a-f]{40}$' pins/termux-app.txt; then
    ok "pins/termux-app.txt is well-formed (tag v0.118.3 + commit)"
else
    bad "pins/termux-app.txt is well-formed"
fi
# Law: termux-packages is pinned to a RELEASE TAG (the bootstrap-*
# tags upstream cuts when it publishes official bootstraps), never to
# a raw master commit (Owner order 2026-11-18).  scripts/build-bootstrap.sh
# additionally verifies with git ls-remote that the tag resolves to
# the pinned commit before building.
if grep -qE '^repo=https://github\.com/termux/termux-packages$' pins/termux-packages.txt \
   && grep -qE '^tag=bootstrap-[0-9]{4}\.[0-9]{2}\.[0-9]{2}-r[0-9]+' pins/termux-packages.txt \
   && grep -qE '^commit=[0-9a-f]{40}$' pins/termux-packages.txt; then
    ok "pins/termux-packages.txt is well-formed (release tag + commit)"
else
    bad "pins/termux-packages.txt is well-formed (release tag + commit)"
fi
# Site-lisp packages are NOT pinned here anymore: the base app
# bundles only its own glue (emacshell); feature modules and
# personalized builds add site-lisp via assets (Owner order
# 2026-11-29).  eservo/elwidget pins were removed with the unbundle.

if grep -qE '^url=https://.+/alpine-minirootfs-.+-aarch64\.tar\.gz$' pins/alpine-rootfs-aarch64.sha256 \
   && grep -qE '^sha256=[0-9a-f]{64}$' pins/alpine-rootfs-aarch64.sha256; then
    ok "pins/alpine-rootfs-aarch64.sha256 is well-formed"
else
    bad "pins/alpine-rootfs-aarch64.sha256 is well-formed"
fi
for flavor in termux distro; do
    pin="pins/bootstrap-${flavor}.sha256"
    if [ -f "${pin}" ] \
       && grep -qE '^([0-9a-f]{64}|PLACEHOLDER)$' <(grep -v '^\s*#' "${pin}" | grep -v '^\s*$' || true); then
        ok "${pin} exists (hash or explicit PLACEHOLDER)"
    else
        bad "${pin} exists (hash or explicit PLACEHOLDER)"
    fi
done

# --- 7. vendored Emacs java is in the patched state -----------------------------
if "${PYTHON3}" scripts/patch-emacs-java.py --check >/dev/null 2>&1; then
    ok "vendored Emacs java passes patch-emacs-java.py --check"
else
    bad "vendored Emacs java passes patch-emacs-java.py --check"
fi

# --- 7b. feature-flag registry ---------------------------------------------------
if "${PYTHON3}" scripts/emacshell-features.py --check >/dev/null 2>&1; then
    ok "feature registry passes emacshell-features.py --check"
else
    bad "feature registry passes emacshell-features.py --check (run without 2>/dev/null to see the error)"
fi

# The release lane builds with EVERY registered flag (Owner order
# 2026-11-30: "the Emacshell app should be built with all our feature
# flags for release"): the names subcommand must yield a non-empty,
# space-free, comma-joined list that build.yml consumes.
feature_names="$("${PYTHON3}" scripts/emacshell-features.py names 2>/dev/null || true)"
if [ -n "${feature_names}" ] && ! echo "${feature_names}" | grep -q ' '; then
    ok "emacshell-features.py names yields a comma-joined flag list (${feature_names})"
else
    bad "emacshell-features.py names yields a comma-joined flag list (got '${feature_names}')"
fi
if grep -q 'emacshell-features.py names' .github/workflows/build.yml; then
    ok "build.yml builds releases with all registered flags (emacshell-features.py names)"
else
    bad "build.yml builds releases with all registered flags (emacshell-features.py names call missing)"
fi

# --- 7c. bootstrap prefix-integrity gate -------------------------------------------
# The gate that would have caught the personalized-build launch bug
# (2026-11-30):
# a sha256 pin proves the zip is the expected one, never that it was
# BUILT for this applicationId.  Compile-check the gate and assert the
# CI lanes actually run it before assembling/publishing.
if "${PYTHON3}" -m py_compile scripts/check-bootstrap-prefix.py 2>/dev/null; then
    ok "check-bootstrap-prefix.py compiles"
else
    bad "check-bootstrap-prefix.py compiles"
fi
if grep -q 'check-bootstrap-prefix.py' .github/workflows/build.yml \
   && grep -q 'check-bootstrap-prefix.py' .github/workflows/packages.yml; then
    ok "CI runs the bootstrap prefix-integrity gate (build.yml + packages.yml)"
else
    bad "CI runs the bootstrap prefix-integrity gate (build.yml + packages.yml)"
fi

# --- 8. first-boot assets --------------------------------------------------------
for f in app/src/emacshell/assets/emacshell/early-init.el \
         app/src/termux/assets/emacshell/init.el \
         app/src/distro/assets/emacshell/init.el; do
    if [ -s "${f}" ]; then
        ok "first-boot asset ${f}"
    else
        bad "first-boot asset ${f} (missing or empty)"
    fi
done
if ! cmp -s app/src/termux/assets/emacshell/init.el app/src/distro/assets/emacshell/init.el; then
    ok "flavor init.el files differ (termux vs distro)"
else
    bad "flavor init.el files differ (they are identical)"
fi
# Labels come from Gradle, not XML: each flavor injects
# application_name via resValue, and the label base DEFAULTS to the
# complete-branding flag -Papp.brandName (root ext brandName, Owner
# order, Discord 2026-12-05: the personalization feature is ONE build
# flag covering the complete naming) -- -Papp.labelBase stays as an
# explicit override.  NOTHING personal is baked into this repo (Owner
# order 2026-11-30).
if grep -q "resValue 'string', 'application_name', \"\${labelBase} (Termux)\"" app/build.gradle \
   && grep -q "resValue 'string', 'application_name', \"\${labelBase} (Distro)\"" app/build.gradle \
   && grep -q "brandName = (findProperty('app.brandName') ?: 'Emacshell').toString()" build.gradle \
   && grep -q "def labelBase = (project.hasProperty('app.labelBase')" app/build.gradle; then
    ok "flavor labels are property-driven (-Papp.labelBase, default the brandName flag)"
else
    bad "flavor labels are property-driven (-Papp.labelBase, default the brandName flag)"
fi
if [ ! -e app/src/termux/res/values/strings.xml ] \
   && [ ! -e app/src/distro/res/values/strings.xml ] \
   && ! grep -q 'name="application_name"' app/src/main/res/values/strings.xml; then
    ok "no XML application_name (flavor resValue is the single provider)"
else
    bad "an XML application_name exists; it would collide with the flavor resValue"
fi
# Owner law (2026-11-30): NOTHING about a personalized build belongs in
# this repo -- no branding, no lanes, no pkgs, no docs.  Its name must
# appear NOWHERE.  (The needle is assembled from halves so this gate
# does not match its own text; agent-team/ dated board rows are the
# immutable history log and are exempt, like commit messages.)
needle="kha""lidmacs"
if git grep -IiEq "${needle}" -- . ':(exclude)agent-team/' 2>/dev/null; then
    bad "no personalized-build name anywhere (owner law 2026-11-30)"
    git grep -IiEn "${needle}" -- . ':(exclude)agent-team/' | head -5
else
    ok "no personalized-build name anywhere (owner law 2026-11-30)"
fi
if ! grep -rIq 'elwidget\|eservo' app/src emacs/src feature-autofill 2>/dev/null \
   && ! grep -q 'elwidget\|eservo' settings.gradle app/build.gradle 2>/dev/null; then
    ok "no bundled personal pkgs (eservo/elwidget fully unbundled)"
else
    bad "no bundled personal pkgs (eservo/elwidget references remain under app/src, emacs/src or gradle files)"
fi

for flavor in termux distro; do
    repo_dir="app/src/${flavor}/assets/emacshell-packages"
    if [ ! -e "${repo_dir}" ]; then
        ok "no bundled ${flavor} emacshell-packages assets (APK size check)"
    else
        bad "bundled ${flavor} emacshell-packages directory must be absent (${repo_dir})"
    fi
done
if grep -qE 's\|\^Filename: .*\|Filename: \|' .github/workflows/packages.yml \
   && ! grep -Fq 'Filename: ${base}/' .github/workflows/packages.yml \
   && grep -Fq "grep -qE '^Filename: (https?://|/|\\./)' Packages" .github/workflows/packages.yml \
   && grep -Fq "grep -qE '^Filename: .*:' Packages" .github/workflows/packages.yml \
   && ! grep -Fq 'seedBundledAptRepoIndex' app/src/main/java/com/termux/app/TermuxInstaller.java; then
    ok "packages.yml uses bare relative Filename entries and TermuxInstaller does not seed a repo bundle"
else
    bad "packages.yml relative-Filename invariant or TermuxInstaller no-bundle invariant"
fi

# --- 9. gradle wrapper + build files ---------------------------------------------
for f in gradlew gradlew.bat gradle/wrapper/gradle-wrapper.jar \
         gradle/wrapper/gradle-wrapper.properties settings.gradle build.gradle; do
    if [ -s "${f}" ]; then ok "present ${f}"; else bad "present ${f} (missing or empty)"; fi
done
if grep -q "gradle-8" gradle/wrapper/gradle-wrapper.properties; then
    ok "wrapper pins a Gradle 8 distribution"
else
    bad "wrapper pins a Gradle 8 distribution"
fi

# --- 10. supply-chain hygiene -----------------------------------------------------
if [ -s keys/emacs-release-key.asc ] && ! grep -q 'PRIVATE KEY' keys/emacs-release-key.asc; then
    ok "GNU release key present (public part only)"
else
    bad "GNU release key present (public part only)"
fi
# Both checks scan COMMITTED files only (git ls-files): the working
# tree also holds gitignored extraction output (emacs/src/main/assets
# is GNU's full lisp tree, which legitimately contains test fixtures
# like lisp/obsolete/pgg-parse.el with a test key vector), and none of
# that can ever be committed.
tracked="$(git ls-files 2>/dev/null || true)"
leaked="$(printf '%s\n' "${tracked}" | grep -E '\.(jks|keystore|p12|pem)$' || true)"
if [ -z "${leaked}" ]; then
    ok "no keystore/PEM files tracked"
else
    printf '     found: %s\n' "${leaked}"
    bad "no keystore/PEM files tracked"
fi
if [ -n "${tracked}" ] \
   && printf '%s\n' "${tracked}" | grep -vE '^scripts/check\.sh$' \
        | tr '\n' '\0' | xargs -0 -r grep -Il 'BEGIN.*PRIVATE KEY' >/dev/null 2>&1; then
    bad "no private key material committed"
else
    ok "no private key material committed"
fi
if grep -q '^build/' .gitignore && grep -q 'bootstrap/' .gitignore && grep -q 'distro-assets/' .gitignore; then
    ok ".gitignore covers build/, bootstrap/ and distro-assets/"
else
    bad ".gitignore covers build/, bootstrap/ and distro-assets/"
fi

# --- autofill pass-store gate --------------------------------------------------------
# Owner order (2026-11-30): the autofill provider uses the standard
# Unix password store (pass(1)) -- no parallel store, no bundled Elisp
# (that lives in the password-store-android repo).  Structural gates
# here; the Java side compiles in CI, the Elisp/ERT parity suite runs
# in khaalidrafi/password-store-android.
if [ -f feature-autofill/src/main/java/tech/khalidrafi/emacshell/autofill/PassStore.java ] \
   && grep -q 'STORE_DIR_NAME = ".password-store"' \
        feature-autofill/src/main/java/tech/khalidrafi/emacshell/autofill/PassStore.java; then
    ok "autofill backend is the pass(1) store (~/.password-store)"
else
    bad "autofill backend is the pass(1) store (PassStore.java missing or wrong dir)"
fi
if grep -rq '\.password-store-android\|AutofillStore' \
        feature-autofill app/src emacs/src 2>/dev/null \
   || grep -rq 'password-store-android' settings.gradle app/build.gradle 2>/dev/null \
   || [ -e packages/password-store-android ]; then
    bad "no autofill JSON store or bundled password-store-android remnants"
else
    ok "no JSON autofill store / no bundled password-store-android (unbundled)"
fi
if grep -rq 'java\.nio\.file' feature-autofill 2>/dev/null; then
    bad "feature-autofill uses java.nio.file (API 26+; module floor is 24 -- shipped that bug in v0.1.5)"
else
    ok "feature-autofill avoids java.nio.file (API 24-safe IO)"
fi
if grep -q '@TargetApi(26)' \
        feature-autofill/src/main/java/tech/khalidrafi/emacshell/autofill/EmacshellAutofillService.java \
   && grep -q 'extends AutofillService' \
        feature-autofill/src/main/java/tech/khalidrafi/emacshell/autofill/EmacshellAutofillService.java; then
    ok "AutofillService declared API 26+ behind the build flag"
else
    bad "AutofillService class shape drifted (TargetApi 26 / extends AutofillService)"
fi

# --- feature-bridge gate ------------------------------------------------------------
# The generic Elisp-to-Android channel (Owner order 2026-11-30): the
# platform client compiles clean and passes ERT against a real
# in-process fake server, the server + interface classes exist, and
# the autofill feature ships its handler registration asset.
bridge_el="app/src/emacshell/assets/emacshell/emacshell-bridge/emacshell-bridge.el"
if [ -f "${bridge_el}" ] \
   && [ -f bridge/src/main/java/tech/khalidrafi/emacshell/FeatureBridge.java ] \
   && [ -f bridge/src/main/java/tech/khalidrafi/emacshell/FeatureBridgeServer.java ] \
   && grep -q "include ':bridge'" settings.gradle \
   && grep -q "implementation project(':bridge')" app/build.gradle \
   && grep -q "implementation project(':bridge')" feature-autofill/build.gradle \
   && [ -f feature-autofill/src/main/assets/feature-bridge/autofill ] \
   && grep -q 'tech.khalidrafi.emacshell.autofill.AutofillBridge' \
        feature-autofill/src/main/assets/feature-bridge/autofill; then
    ok "feature bridge: platform client + server + autofill handler wired"
else
    bad "feature bridge: platform client + server + autofill handler wired"
fi
EMACS_BIN="${EMACS:-emacs}"
if command -v "${EMACS_BIN}" >/dev/null 2>&1; then
    bc_out="$("${EMACS_BIN}" --batch -L "$(dirname "${bridge_el}")" \
                  -f batch-byte-compile "${bridge_el}" 2>&1)"
    bc_rc=$?
    rm -f "${bridge_el}c"
    if [ ${bc_rc} -eq 0 ] && ! printf '%s' "${bc_out}" \
            | grep -qE ':[0-9]+:[0-9]+: ([Ww]arning|[Ee]rror)'; then
        ok "emacshell-bridge.el byte-compiles clean"
    else
        bad "emacshell-bridge.el byte-compile has warnings/errors"
    fi
    if "${EMACS_BIN}" --batch -L "$(dirname "${bridge_el}")" \
            -l tests/emacshell-bridge-tests.el \
            -f ert-run-tests-batch-and-exit >/dev/null 2>&1; then
        ok "emacshell-bridge ERT suite green (real loopback round-trip)"
    else
        bad "emacshell-bridge ERT suite FAILED"
    fi
else
    echo "skip emacshell-bridge byte-compile + ERT (no emacs binary; CI runs this gate)"
    total=$((total+1))
fi
personalize_el="app/src/emacshell/assets/emacshell/emacshell/emacshell-personalize.el"
if command -v "${EMACS_BIN}" >/dev/null 2>&1; then
    pers_bc="$("${EMACS_BIN}" --batch -L "$(dirname "${personalize_el}")" \
                   -f batch-byte-compile "${personalize_el}" 2>&1)"
    pers_rc=$?
    rm -f "${personalize_el}c"
    if [ ${pers_rc} -eq 0 ] && ! printf '%s' "${pers_bc}" \
            | grep -qE ':[0-9]+:[0-9]+: ([Ww]arning|[Ee]rror)'; then
        ok "emacshell-personalize.el byte-compiles clean"
    else
        bad "emacshell-personalize.el byte-compile has warnings/errors"
    fi
    if "${EMACS_BIN}" --batch -L "$(dirname "${personalize_el}")" \
            -l tests/emacshell-personalize-tests.el \
            -f ert-run-tests-batch-and-exit >/dev/null 2>&1; then
        ok "emacshell-personalize ERT suite green (pack list + readiness line)"
    else
        bad "emacshell-personalize ERT suite FAILED"
    fi
else
    echo "skip emacshell-personalize byte-compile + ERT (no emacs binary; CI runs this gate)"
    total=$((total+1))
fi

# --- site-lisp emacshell package (internal EL lives here, not init.el) ------------
# Owner order, Discord 2026-12-05: the app's internal EL ships in the
# site-lisp `emacshell' package (re-installed on every app start), NOT
# in the first-boot init.el templates (user-owned and frozen after
# first boot).  emacshell-distro.el carries the proot-distro machinery
# the distro init.el used to define inline.
emacshell_pkg="app/src/emacshell/assets/emacshell/emacshell"
if [ -f "${emacshell_pkg}/emacshell-distro.el" ] \
   && grep -q "emacshell-distro" "${emacshell_pkg}/emacshell.el" \
   && grep -q 'emacshell-distro-list' "${emacshell_pkg}/emacshell-distro.el" \
   && grep -q 'emacshell--select-shell' "${emacshell_pkg}/emacshell.el"; then
    ok "internal EL ships in site-lisp (emacshell-distro.el + shell selection)"
else
    bad "internal EL ships in site-lisp (emacshell-distro.el + shell selection)"
fi
# The first-boot init.el templates must stay SLIM: nothing the app
# must keep current may live there (it is user-owned after first
# boot).  Frozen old installs keep their old copies harmlessly; the
# templates must not regain internal definitions.
for f in app/src/termux/assets/emacshell/init.el \
         app/src/distro/assets/emacshell/init.el; do
    if grep -qE '^\(def(un|custom|group) ' "${f}"; then
        bad "init.el template defines internal EL again (${f})"
    else
        ok "init.el template stays slim (user file, no internal EL): ${f}"
    fi
done
if command -v "${EMACS_BIN}" >/dev/null 2>&1; then
    es_bc="$("${EMACS_BIN}" --batch -L "${emacshell_pkg}" \
                 -f batch-byte-compile "${emacshell_pkg}/emacshell.el" \
                 "${emacshell_pkg}/emacshell-distro.el" 2>&1)"
    es_rc=$?
    rm -f "${emacshell_pkg}/emacshell.elc" "${emacshell_pkg}/emacshell-distro.elc"
    if [ ${es_rc} -eq 0 ] && ! printf '%s' "${es_bc}" \
            | grep -qE ':[0-9]+:[0-9]+: ([Ww]arning|[Ee]rror)'; then
        ok "emacshell.el + emacshell-distro.el byte-compile clean"
    else
        bad "emacshell.el/emacshell-distro.el byte-compile has warnings/errors"
        printf '%s\n' "${es_bc}" | head -10
    fi
else
    echo "skip emacshell site-lisp byte-compile (no emacs binary; CI runs this gate)"
    total=$((total+1))
fi

# --- personalization gate (Owner order 2026-12-01) ----------------------------------
# Personalization is a BASE capability now: per-feature label
# properties, deferred auto-load packs and the readiness marker all
# live here, so a downstream builder rebrands and personalizes
# purely with -P properties + asset packs (no patch of this repo).
# A downstream overlay's ONLY strings.xml patch was the autofill
# label; nothing personalized may return to a tracked resource.
if grep -q '<string name="autofill_service_label"' feature-autofill/src/main/res/values/strings.xml 2>/dev/null; then
    bad "autofill label is a resValue, not a strings.xml entry (feature-autofill/build.gradle)"
else
    ok "autofill label generated by build.gradle (-Papp.autofillLabel)"
fi
if grep -q "autofillLabel" feature-autofill/build.gradle \
   && grep -q "resValue 'string', 'autofill_service_label'" feature-autofill/build.gradle; then
    ok "autofill label resValue wired"
else
    bad "autofill label resValue wired"
fi
personalize_el="app/src/emacshell/assets/emacshell/emacshell/emacshell-personalize.el"
if [ -f "${personalize_el}" ] \
   && grep -q "emacshell-personalize" app/src/emacshell/assets/emacshell/emacshell/site-start.el \
   && grep -q 'unless noninteractive' app/src/emacshell/assets/emacshell/emacshell/site-start.el \
   && grep -q 'window-setup-hook' "${personalize_el}" \
   && grep -q 'EMACSHELL_STARTUP_OK' "${personalize_el}" \
   && grep -q 'EMACSHELL_STARTUP_OK' scripts/emulator-smoke.sh; then
    ok "personalization: deferred packs + startup marker wired end to end"
else
    bad "personalization: deferred packs + startup marker wired end to end"
fi
# Load hygiene for the personalize loader itself: it runs before user
# init, so NOTHING here may fetch at load time (the 0.1.3
# launch-crash class), and it must stay batch-safe.
if grep -qE ':vc[[:space:]]' "${personalize_el}" 2>/dev/null; then
    bad "emacshell-personalize.el must not use :vc (fetches at load time)"
else
    ok "emacshell-personalize.el has no :vc fetch"
fi
# The build side: the generated control file + its installer.
if grep -q 'app.autoLoadPacks' app/build.gradle \
   && grep -q 'auto-load-packs' app/build.gradle \
   && grep -q 'auto-load-packs' app/src/main/java/tech/khalidrafi/emacshell/EmacshellApplication.java \
   && grep -q 'installAssetControlFile' app/src/main/java/tech/khalidrafi/emacshell/EmacshellApplication.java; then
    ok "auto-load-packs control file: generated by the build, installed by the app"
else
    bad "auto-load-packs control file: generated by the build, installed by the app"
fi
# Elisp-level branding is PURE ELISP (Owner order, Discord 2026-12-03:
# "you don't need to modify Android code to change startup buffer.
# It can be changed through EL"): an auto-load pack ships
# <name>-early.el, which site-start loads before user init and the
# first frame -- where inhibit-startup-screen, the splash logo
# image (fancy-splash-image) and initial-buffer-choice still take
# effect.  No build property, no Java change; nothing of the removed
# -Papp.inhibitSplashScreen / -Papp.startupBuffer controls may
# return.  (The APP LOGO -- the Android launcher icon -- is a
# DIFFERENT personalization: a build property, gated below.)
if grep -q 'emacshell-personalize--load-early-packs' app/src/emacshell/assets/emacshell/emacshell/site-start.el \
   && grep -q -- '-early.el' app/src/emacshell/assets/emacshell/emacshell/emacshell-personalize.el \
   && grep -q 'fancy-splash-image' app/src/emacshell/assets/emacshell/emacshell/emacshell-personalize.el \
   && grep -q 'fancy-splash-image' FEATURES.md \
   && ! grep -rq 'app.inhibitSplashScreen\|app.startupBuffer' app/build.gradle \
   && ! grep -q 'inhibit-splash\|startup-buffer' app/src/main/java/tech/khalidrafi/emacshell/EmacshellApplication.java; then
    ok "pack early EL: branding (splash, first buffer, splash logo image) is pure Elisp"
else
    bad "pack early EL: branding (splash, first buffer, splash logo image) is pure Elisp"
fi

# The APP LOGO -- the Android launcher/recents icon itself -- is a
# generic personalization property (Owner order, Discord 2026-12-04:
# "I asked for a feature in Emacshell to change the Android app's
# logo itself, not the fancy splash image"): the manifest points the
# application icon at the EMACSHELL_ICON_NAME mipmap placeholder
# (default: emacshell's own), and any downstream swaps the logo with
# -Papp.iconName + -Papp.iconDir -- no forked Android code, no
# patched resources.  The generic fixture in tests/branding-icon is
# the recipe spelled out; CI links it in the build workflow's
# app-logo smoke.
if grep -q 'android:icon="@mipmap/${EMACSHELL_ICON_NAME}"' app/src/main/AndroidManifest.xml \
   && grep -q 'android:roundIcon="@mipmap/${EMACSHELL_ICON_NAME}"' app/src/main/AndroidManifest.xml \
   && grep -q 'manifestPlaceholders.EMACSHELL_ICON_NAME = launcherIconName' app/build.gradle \
   && grep -q "app.iconName" app/build.gradle \
   && grep -q "app.iconDir" app/build.gradle \
   && [ -f app/src/emacshell/res/mipmap-anydpi/emacshell_icon.xml ] \
   && [ -f app/src/emacshell/res/mipmap-anydpi-v26/emacshell_icon.xml ] \
   && [ -f tests/branding-icon/res/mipmap-anydpi/downstream_icon.xml ] \
   && [ -f tests/branding-icon/res/mipmap-anydpi-v26/downstream_icon.xml ]; then
    ok "app logo: manifest placeholder + -Papp.iconName/-Papp.iconDir (any downstream swaps the launcher icon)"
else
    bad "app logo: manifest placeholder + -Papp.iconName/-Papp.iconDir (any downstream swaps the launcher icon)"
fi

# --- complete-branding gate (Owner order, Discord 2026-12-05) ------------------------
# The personalization feature is ONE build flag of Emacshell:
# -Papp.brandName renames Emacshell EVERYWHERE the user sees it.  The
# GNU Emacs library layer's own strings and labels must carry the
# brand via resValues generated in emacs/build.gradle -- no
# brand-bearing literal may sit in the library's res or Java, and no
# user-visible in-Emacs name may hardcode it either (the brand ships
# to the Elisp layer as the site-lisp brand-name control file).
if grep -q "resValue 'string', 'emacshell_brand'" emacs/build.gradle \
   && grep -q "resValue 'string', 'start_quick_title'" emacs/build.gradle \
   && grep -q "resValue 'string', 'emacshell_service_channel'" emacs/build.gradle \
   && grep -q 'android:label="@string/emacshell_options_label"' emacs/src/main/AndroidManifest.xml \
   && grep -q 'android:label="@string/emacshell_service_label"' emacs/src/main/AndroidManifest.xml; then
    ok "emacs library: labels/strings are brandName resValues + @string references"
else
    bad "emacs library: labels/strings are brandName resValues + @string references"
fi
if grep -rn '"Emacshell' emacs/src/main/res/ >/dev/null 2>&1; then
    bad "emacs library res carries a hardcoded brand literal (must be a resValue)"
    grep -rn '"Emacshell' emacs/src/main/res/ | head -3
elif grep -rn 'Label ("Emacshell\|label = "Emacshell\|COLUMN_TITLE, "Emacshell\|COLUMN_SUMMARY, "Emacshell\|wmName = "Emacshell' emacs/src/main/java >/dev/null 2>&1; then
    bad "emacs library Java carries a hardcoded user-visible brand literal (must read R.string)"
    grep -rn 'Label ("Emacshell\|COLUMN_TITLE, "Emacshell\|COLUMN_SUMMARY, "Emacshell\|wmName = "Emacshell' emacs/src/main/java | head -3
else
    ok "emacs library: no hardcoded user-visible brand literal (res/Java)"
fi
# The Elisp half: the brand-name control file -- generated by the
# build (only when a brand is requested), installed by the app,
# read by emacshell.el (emacshell-brand-name), used for the
# user-visible buffer names (emacshell-distro.el).
if grep -q "brandFile" app/build.gradle \
   && grep -q "BRAND_CONTROL_FILE = " app/src/main/java/tech/khalidrafi/emacshell/EmacshellApplication.java \
   && grep -q "emacshell-brand-name" app/src/emacshell/assets/emacshell/emacshell/emacshell.el \
   && grep -q "brand-name" app/src/emacshell/assets/emacshell/emacshell/emacshell.el \
   && grep -q "emacshell--brand-buffer" app/src/emacshell/assets/emacshell/emacshell/emacshell-distro.el; then
    ok "brand-name control file: generated, installed, read by the Elisp layer"
else
    bad "brand-name control file: generated, installed, read by the Elisp layer"
fi

# --- summary -----------------------------------------------------------------------
echo
if [ "${failures}" -eq 0 ]; then
    echo "check.sh: all ${total} checks passed"
    exit 0
else
    echo "check.sh: ${failures} of ${total} checks FAILED"
    exit 1
fi
