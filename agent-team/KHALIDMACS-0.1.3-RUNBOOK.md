# khalidmacs 0.1.3 + Emacshell all-flags release — follow-through runbook

State at handoff (2026-11-30, GLM 4.7 session): the khalidmacs launch
root cause is FOUND and the app-side + CI-side fixes are LANDED and
pushed on emacshell ai/main.  What remains is sequenced behind one
long CI run.  A fresh session (or cron tick) picks up from here.

## Context (one paragraph)

Every binary in the custom-prefix bootstrap carries the applicationId
baked into itself (aarch64 ELF DT_RUNPATH =
/data/data/<applicationId>/files/usr/lib, absolute SYMLINKS.txt
targets).  The khalidmacs releases (applicationId
tech.khalidrafi.khalidmacs.*) reused the EMACSHELL-prefixed pinned
bootstrap — same sha256 pin, so every pin check passed — and the whole
prefix was dead on device ("Khalidmacs crashes at launch ... when it
installs bootstrap packages", Owner 2026-11-30).  Landed fixes (emacshell
ai/main, all pushed): per-appIdBase bootstrap pins + repo tags
(ffde0ed), ONE storage root per app + internal crash-report copies
(dfa302b), release builds ship ALL registered feature flags (58f9cce),
the khalidmacs-prefix packages lane + the prefix-integrity gate
(57c25aa), board + review rows (f6983f6).  khalidmacs-android has the
0.1.3 builder ready as a LOCAL commit (2b7ed0f on ai/khalidmacs-local
in /home/z/my-project/work/khalidmacs-android) — NOT pushed yet.

## In flight (do not re-dispatch)

- emacshell "packages" run 46345693154 (app_id_bases=khalidmacs, both
  flavors; 1-2 h): builds the KHALIDMACS-prefixed bootstraps and
  publishes them on the emacshell-packages-khalidmacs[-distro]-v1
  release tags.  Check:
  https://github.com/khaalidrafi/emacshell/actions/runs/46345693154
- emacshell "build" run 46345680266: first release build with ALL
  registered flags (autofill).
- emacshell "emulator" run 46345680531.

## Steps

1. Wait for packages run 46345693154 (both khalidmacs matrix jobs).
   If it FAILED, read the logs, fix, re-dispatch (same inputs), stop.
2. When green: for each flavor, download
   https://github.com/khaalidrafi/emacshell/releases/download/emacshell-packages-khalidmacs[-distro]-v1/bootstrap-aarch64.zip.sha256
   and write pins/bootstrap-khalidmacs-termux.sha256 /
   pins/bootstrap-khalidmacs-distro.sha256 in the emacshell tree
   (same pin-file format as pins/bootstrap-termux.sha256: comments +
   the bare sha256 line).  Commit + push emacshell ai/main
   (auth: bash /home/z/my-project/scripts/push_with_app.sh
   <repo-dir> ai/main; commit identity per the global AGENTS.md law:
   model author + Co-authored-by: Z.ai agent + Khalid Rafi trailers).
3. In /home/z/my-project/work/khalidmacs-android (branch
   ai/khalidmacs-local): set app/pins/emacshell.txt `commit=` to the
   sha of the pin commit from step 2, push the branch as ai/khalidmacs
   (same auth helper; remote is khaalidrafi/khalidmacs-android).
   The push itself triggers the khalidmacs workflow (paths filter
   covers app/** and .github/**) — it builds 4 APKs (2 flavors x 2
   GNUs) from the khalidmacs-prefixed bootstraps and runs the
   install-smoke emulator gate (installs + launches EVERY APK, now
   also asserting exactly ONE documents provider per APK).
4. When the khalidmacs build + install-smoke are green: download the 4
   APK artifacts (+ sha256 sidecars), publish the v0.1.3 GitHub
   release on khalidmacs-android (tag v0.1.3 on ai/khalidmacs, notes
   naming the root cause + the fix), mirroring the v0.1.2 release
   layout.  Tell the Owner how to verify on device: install
   khalidmacs-termux-0.1.3-android10+.apk over the old one, launch,
   wait out the bootstrap unpack, then `apt update` inside; the
   storage root appears ONCE in the Files app; if the device still
   dies at launch, the report under HOME/crash (Files app ->
   Khalidmacs storage -> crash/) is now readable and IS the
   diagnosis.
5. Emacshell all-flags release: when build run 46345680266 is green
   (release APKs carrying the autofill feature), cut the release the
   same way (v0.2.0: all feature flags per the Owner order 2026-11-30,
   versionName bumped in app/build.gradle `-Papp.versionName` or the
   default).  Attach all 4 APKs + sha256 sidecars.  If a release
   process script exists in scripts/, prefer it.
6. Close out: append state lines to the board row v0.2.2 in
   emacshell/agent-team/TODOS.org (append-only law), commit + push.
   Update the khalidmacs-android AI-REVIEW.org if the repo has one.

## Guards

- Never dispatch the packages workflow again without app_id_bases
  (default emacshell only).
- Never push to main; ai/main (emacshell) and ai/khalidmacs
  (khalidmacs-android) only.
- Commit identity + trailers per the global AGENTS.md law; small
  commits, one topic each.
- If the Owner replies meanwhile, his latest order wins.
