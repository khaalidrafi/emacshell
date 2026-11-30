# khalidmacs 0.1.3 + Emacshell all-flags release — follow-through runbook

State at handoff (2026-11-30, GLM 4.7 session): the khalidmacs launch
root cause is FOUND and the app-side + CI-side fixes are LANDED on
emacshell ai/main.  DESIGN CHANGE (Owner order, 2026-11-30:
"Nothing about khalidmacs belongs to Emacshell"): the khalidmacs
packages lane in Emacshell's packages workflow is REMOVED; the
dispatched khalidmacs-bases packages run 46345693154 was CANCELLED
before publishing (no khalidmacs tags exist on Emacshell's releases).
Everything khalidmacs is now built in khaalidrafi/khalidmacs-android's
own CI from its pinned Emacshell tree.

## What changed in emacshell (this repo)

- packages.yml: emacshell-only again (no app_id_bases input, no
  khalidmacs matrix lanes; the prefix gate stays).
- The apt repo URL/tag now follows the appIdBase GENERICALLY
  (TermuxInstaller.getEmacshellRepoBase/getEmacshellRepoTag,
  emacshell.el, build-bootstrap.sh patch 7/8, app/build.gradle):
  the emacshell base keeps its historical emacshell-packages tags on
  khaalidrafi/emacshell; any other base is served by ITS OWN repo
  (khaalidrafi/<base>-android, tag <base>-packages[-distro]-v1).

## What changed in khalidmacs-android (its own repo)

khalidmacs.yml is fully self-contained: a `bootstrap` job builds the
khalidmacs-prefixed bootstraps from the pinned Emacshell tree
(scripts/build-bootstrap.sh --app-id tech.khalidrafi.khalidmacs.*),
runs the prefix gate, publishes the apt repository
(khalidmacs-packages[-distro]-v1) on khalidmacs-android's OWN
releases, and hands the zip to the `build` job, which writes the
per-appIdBase pin (pins/bootstrap-khalidmacs-<flavor>.sha256) and
assembles + signs the APKs; `install-smoke` then installs and
launches every APK on an emulator.

## Steps

1. Emacshell: commit + push ai/main (repo-derivation change above).
   (Done if you are reading this on the pushed branch.)
2. khalidmacs-android: bump app/pins/emacshell.txt `commit=` to the
   new emacshell sha (full 40 chars), commit, push ai/khalidmacs-local
   -> ai/khalidmacs.  The push itself triggers the khalidmacs
   workflow: ~1-2 h per flavor (bootstrap Docker build), then the 4
   APKs, then install-smoke.
3. When green: download the 4 APK artifacts, publish the v0.1.3
   release on khalidmacs-android (tag v0.1.3 on ai/khalidmacs, notes
   naming the root cause + the fix + the new self-contained CI).
4. Emacshell all-flags release: re-dispatch build.yml (the earlier
   runs 46345680266/46345680531 failed only because they predated the
   FieldCrashReporter compile fix f565d3e); when green, cut the
   release the same way (v0.2.0: all feature flags per the Owner
   order 2026-11-30).  Attach all 4 APKs + sha256 sidecars.
5. Close out: append state lines to the board row v0.2.2 in
   emacshell/agent-team/TODOS.org (append-only law), commit + push.
   Update khalidmacs-android's AI-REVIEW.org if needed.

## Guards

- Nothing khalidmacs is ever built, published or downloaded by this
  repo again (Owner order 2026-11-30).  The generic per-base machinery
  (appIdBase derivation, prefix gate) is NOT khalidmacs-specific and
  stays.
- Never push to main; ai/main (emacshell) and ai/khalidmacs
  (khalidmacs-android) only.
- Commit identity + trailers per the global AGENTS.md law; small
  commits, one topic each.
- If the Owner replies meanwhile, his latest order wins.
