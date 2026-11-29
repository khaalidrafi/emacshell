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
src_roots=(app emacs termux-shared terminal-emulator terminal-view)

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

# Law: the two applicationIds are exactly these, and they differ from
# each other and from the upstream package names.
if grep -q '^applicationIdTermux=tech\.khalidrafi\.emacshell\.termux$' gradle.properties \
   && grep -q '^applicationIdDistro=tech\.khalidrafi\.emacshell\.distro$' gradle.properties; then
    ok "applicationIds pinned in gradle.properties"
else
    bad "applicationIds pinned in gradle.properties"
fi

# Helper: print a manifest with its <!-- ... --> comments removed, so
# that the greps below match real attributes only and explanatory
# comments cannot cause false positives.
manifest_body() {
    "${PYTHON3}" - "$1" <<'EOF'
import re, sys
print(re.sub(r"<!--.*?-->", "", open(sys.argv[1], encoding="utf-8").read(), flags=re.S))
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
if manifest_body emacs/src/main/AndroidManifest.xml | grep -q '\${EMACSHELL_APPLICATION_ID}' \
   && ! manifest_body emacs/src/main/AndroidManifest.xml | grep -q '"org\.gnu\.emacs"'; then
    ok "emacs manifest authority is placeholder-driven"
else
    bad "emacs manifest authority is placeholder-driven"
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
# Vendored Elisp packages (eservo, elwidget): pin files
# well-formed AND the vendored assets still match their sha256 lists.
for pkg in eservo elwidget; do
    if grep -qE "^repo=https://github\.com/khaalidrafi/${pkg}$" "pins/${pkg}.txt" \
       && grep -qE '^branch=ai/main$' "pins/${pkg}.txt" \
       && grep -qE '^commit=[0-9a-f]{40}$' "pins/${pkg}.txt"; then
        ok "pins/${pkg}.txt is well-formed (repo/branch/commit)"
    else
        bad "pins/${pkg}.txt is well-formed"
    fi
    if [ -f "pins/${pkg}.sha256" ] \
       && (cd "app/src/emacshell/assets/emacshell/${pkg}" \
             && sha256sum --check --quiet "../../../../../../pins/${pkg}.sha256"); then
        ok "vendored ${pkg} assets match pins/${pkg}.sha256"
    else
        bad "vendored ${pkg} assets match pins/${pkg}.sha256"
    fi
done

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
if grep -q 'Emacshell (Termux)' app/src/termux/res/values/strings.xml \
   && grep -q 'Emacshell (Distro)' app/src/distro/res/values/strings.xml; then
    ok "flavor labels present and distinct"
else
    bad "flavor labels present and distinct"
fi

for flavor in termux distro; do
    repo_dir="app/src/${flavor}/assets/emacshell-packages"
    if [ "${flavor}" = "termux" ]; then
        repo_tag="emacshell-packages-v1"
    else
        repo_tag="emacshell-packages-${flavor}-v1"
    fi
    if "${PYTHON3}" - "${flavor}" "${repo_tag}" "${repo_dir}" <<'EOF' 2>/dev/null
import hashlib, os, re, sys
flavor, repo_tag, repo_dir = sys.argv[1], sys.argv[2], sys.argv[3]
rel_path = os.path.join(repo_dir, "Release")
pkg_path = os.path.join(repo_dir, "Packages")
with open(rel_path, "r", encoding="utf-8") as f:
    rel = f.read()
with open(pkg_path, "rb") as f:
    pkg = f.read()
assert f"Codename: emacshell-{flavor}" in rel
m = re.search(r"^\s*([0-9a-f]{64})\s+(\d+)\s+Packages\s*$", rel, re.M)
assert m is not None
assert hashlib.sha256(pkg).hexdigest() == m.group(1)
assert len(pkg) == int(m.group(2))
pkg_txt = pkg.decode("utf-8")
assert f"Filename: https://github.com/khaalidrafi/emacshell/releases/download/{repo_tag}/" in pkg_txt
EOF
    then
        ok "bundled ${flavor} emacshell-packages index matches Release"
    else
        bad "bundled ${flavor} emacshell-packages index matches Release"
    fi
done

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

# --- summary -----------------------------------------------------------------------
echo
if [ "${failures}" -eq 0 ]; then
    echo "check.sh: all ${total} checks passed"
    exit 0
else
    echo "check.sh: ${failures} of ${total} checks FAILED"
    exit 1
fi
