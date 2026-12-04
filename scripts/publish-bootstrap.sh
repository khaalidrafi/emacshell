#!/usr/bin/env bash
# publish-bootstrap.sh -- keep the rolling bootstrap assets pinned.
#
# The 2026-12-01 incident: the `bootstrap` workflow built new zips, a
# human filled in pins/bootstrap-<flavor>.sha256, and NOTHING uploaded
# the zip to the rolling release tag (emacshell-packages[-distro]-v1)
# -- every later plain push run then died at installBootstrap (pin !=
# rolling asset) until someone re-uploaded by hand.
#
# This script closes that gap (agent-team/TODOS.org row "bootstrap:
# publish rebuilt zips to the rolling tags automatically"):
#   * per flavor, read pins/bootstrap-<flavor>.sha256 (the human gate);
#   * if the rolling tag already carries that sha256 -- up to date;
#   * otherwise walk the recent COMPLETED `bootstrap` workflow runs,
#     take the first artifact whose zip hashes to the pin, run the
#     prefix-integrity gate on it, and clobber the rolling tag's
#     bootstrap-aarch64.zip[.sha256];
#   * no artifact matches the pin -- fail LOUDLY (the pinned zip is
#     not in recent artifacts: re-dispatch `bootstrap` from the tree
#     this pin was cut from, or bump the pin).
#
# The pin stays the human decision (pins/bootstrap-README.md): this
# publishes exactly what the pin names, never what was merely built.
#
# .github/workflows/bootstrap-publish.yml runs this on every push that
# touches a bootstrap pin (the pin bump and the rolling upload land in
# the same change) and on manual dispatch.
#
# Usage: scripts/publish-bootstrap.sh [flavors...]   (default: termux distro)
# Needs: gh (GH_TOKEN or GITHUB_TOKEN + GH_REPO set by CI, or a local
# login with repo access).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

[ "$(git rev-parse --show-toplevel 2>/dev/null)" = "$(pwd)" ] || {
    echo "error: run from the emacshell checkout (cwd=$(pwd))" >&2; exit 1; }

if ! command -v gh >/dev/null 2>&1; then
    echo "error: gh CLI not found (GH_TOKEN + GH_REPO must point at the repo)" >&2
    exit 1
fi
command gh --version | head -n1   # runner gh versions drift; log it

if [ $# -gt 0 ]; then FLAVORS=("$@"); else FLAVORS=(termux distro); fi

flavor_tag() {  # the rolling release tag carrying this flavor's assets
    case "$1" in
        termux) echo "emacshell-packages-v1" ;;
        distro) echo "emacshell-packages-distro-v1" ;;
        *) echo "error: unknown flavor: $1" >&2; return 1 ;;
    esac
}

flavor_app_id() {  # the applicationId the zip must be built for
    case "$1" in
        termux) echo "tech.khalidrafi.emacshell.termux" ;;
        distro) echo "tech.khalidrafi.emacshell.distro" ;;
    esac
}

rolling_zip_sha() {  # sha256 of the rolling tag's bootstrap zip (or none)
    # NB: gh release download is NOT used on purpose -- against the
    # rolling tags (200+ assets) it proved flaky on runner gh 2.106
    # (silent empty downloads, "release not found", same command+token
    # failing one minute and passing the next).  Plain REST via gh api
    # is deterministic.
    local tag="$1" dir="$2" url
    url="$(gh api "repos/${GH_REPO}/releases/tags/${tag}" \
              --jq '.assets[] | select(.name == "bootstrap-aarch64.zip") | .url' \
              2>/dev/null || true)"
    if [ -z "$url" ]; then echo none; return 0; fi
    rm -rf "${dir}/rolling"; mkdir -p "${dir}/rolling"
    if ! gh api -H "Accept: application/octet-stream" "$url" \
             > "${dir}/rolling/bootstrap-aarch64.zip" 2>/dev/null; then
        echo none; return 0
    fi
    sha256sum "${dir}/rolling/bootstrap-aarch64.zip" | cut -d' ' -f1
}

rc=0
for flavor in "${FLAVORS[@]}"; do
    pin_file="pins/bootstrap-${flavor}.sha256"
    [ -f "$pin_file" ] || { echo "error: ${pin_file} missing" >&2; rc=1; continue; }
    tag="$(flavor_tag "$flavor")" || { rc=1; continue; }
    app_id="$(flavor_app_id "$flavor")"
    pin="$(grep -vE '^[[:space:]]*(#|$)' "$pin_file" | head -n1 | tr -d '[:space:]')"

    if [ "$pin" = "PLACEHOLDER" ] || [ -z "$pin" ]; then
        echo "skip ${flavor}: pin is a PLACEHOLDER (bootstrap not built/reviewed yet)"
        continue
    fi
    echo "${flavor}: pin ${pin} (rolling tag ${tag})"

    work="$(mktemp -d)"
    trap 'rm -rf "${work}"' EXIT

    current="$(rolling_zip_sha "$tag" "$work")"
    if [ "$current" = "$pin" ]; then
        echo "up to date: the rolling ${tag} asset already hashes to the pin"
        continue
    fi
    echo "rolling asset is ${current}; hunting the pinned zip in recent bootstrap runs"

    # Walk the completed `bootstrap` runs newest-first; artifacts are
    # retained 90 days, so a pin older than that needs a rebuild.
    found=""
    while read -r run; do
        [ -n "$run" ] || continue
        d="${work}/run-${run}"
        if ! gh run download "$run" --repo "${GH_REPO:-}" \
                --name "bootstrap-${flavor}" --dir "$d" >/dev/null 2>&1 \
            || [ ! -f "${d}/bootstrap-aarch64.zip" ]; then
            continue  # run without this flavor's artifact
        fi
        h="$(sha256sum "${d}/bootstrap-aarch64.zip" | cut -d' ' -f1)"
        echo "  run ${run}: ${h}"
        if [ "$h" = "$pin" ]; then found="$d"; break; fi
    done < <(gh run list --workflow bootstrap.yml --status success \
                 --limit 12 --json databaseId --jq '.[].databaseId' 2>/dev/null)

    if [ -z "$found" ]; then
        echo "::error::no recent bootstrap artifact hashes to ${pin_file}'s ${pin}." >&2
        echo "  Re-dispatch the bootstrap workflow from the tree this pin was cut" >&2
        echo "  from (or bump the pin to a zip that exists in recent artifacts)." >&2
        rc=1; continue
    fi

    # Prefix-integrity gate (packages.yml lesson, 2026-11-30): the
    # sha256 pin cannot see a right zip built for the WRONG app.
    python3 scripts/check-bootstrap-prefix.py "${found}/bootstrap-aarch64.zip" "$app_id"

    ( cd "$found" && sha256sum bootstrap-aarch64.zip > bootstrap-aarch64.zip.sha256 )
    gh release view "$tag" --repo "${GH_REPO:-}" --json name >/dev/null 2>&1 \
        || gh release create "$tag" --repo "${GH_REPO:-}" --title "$tag" \
               --notes "The custom-prefix apt repository + bootstrap for the ${flavor} flavor of the emacshell app (kept current by scripts/publish-bootstrap.sh)."
    gh release upload "$tag" --repo "${GH_REPO:-}" --clobber \
        "${found}/bootstrap-aarch64.zip" "${found}/bootstrap-aarch64.zip.sha256"

    # Post-verify: what the tag serves now must equal the pin.
    after="$(rolling_zip_sha "$tag" "$work")"
    [ "$after" = "$pin" ] || {
        echo "::error::upload finished but ${tag} serves ${after}, not the pin" >&2
        rc=1; continue; }
    echo "published: ${tag} bootstrap-aarch64.zip == ${pin} (prefix gate: ${app_id})"
done

exit "$rc"
