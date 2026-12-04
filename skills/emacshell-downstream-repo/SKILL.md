# emacshell-downstream-repo — an agent skill

Graduate a personalized Emacshell build into its OWN downstream repo
(the reference downstream pattern): pin the base, stage your
branding/packs/icon with fail-loud drift gates, run the full CI train,
and cut releases on the Owner's order only.  Use the companion skill
`emacshell-custom-build` FIRST (it explains the personalization
surface: the two logos, the `-P` properties, pack conventions, the
readiness marker); THIS skill is the durable-repo layer on top.

The reference implementation is the Owner's own Android downstream
repo @ ai/main (named in the agent-team/TODOS.org board rows; train
run 47275381698 green, emacshell pin 7445377).  Read its tree
before designing anything new.

## When to use this skill

- The personalization is more than a one-off build: it needs its own
  repo, CI, bootstrap, releases (its own applicationId → side-by-side
  installs).
- Maintaining an EXISTING downstream repo: bumping the base pin,
  riding new base capabilities, keeping the drift gates honest.
- Designing the overlay layout or the CI train of a new downstream.

## Repo layout (the overlay model)

    <brand>-android/
    ├── AGENTS.md / HUMANS.md / README / RUNBOOK   laws + docs
    ├── AI-REVIEW.org            the agent work log (board; evidence-first)
    ├── app/
    │   ├── pins/emacshell.txt    the base pin (repo / ref / commit + why)
    │   ├── apply.sh              stages + drift-gates the base tree
    │   ├── icon/res/             the app logo (see custom-build skill)
    │   └── <brand>.el            pack entry point (defer to window-setup)
    ├── <brand>-early.el          the pure-EL branding pass
    ├── <brand>-pkgs.el, config files...   the pack CONTENTS
    ├── personal/                 (optional) the desktop Emacs twin config
    ├── tests/check.sh            the repo's own static gate
    └── .github/
        ├── workflows/<brand>.yml the build train
        └── scripts/install-smoke.sh  the on-emulator launch gate

The repo is CONFIGURATION FOR EMACSHELL — not a fork.  Zero emacshell
files are patched for branding or personalization; the ONLY surviving
patch class is build-stability (e.g. EmacsSurfaceView software
rendering), and even that lives in apply.sh, not here.

## apply.sh — the drift-gated staging script

`app/apply.sh <emacshell-dir>` runs before every assemble:
1. Verifies the base STILL carries the capabilities the overlay rides
   (greps for the resValue derivation, the icon placeholder wiring, the
   early-EL phase hook) — a pinned-base drift FAILS THE BUILD, never
   silently ships an unbranded app.
2. Stages the pack files into the pinned tree's
   `app/src/emacshell/assets/emacshell/<brand>/` (FLAT site-lisp — the
   port's own directory; the legacy `.emacs.d/site-lisp/` tree is
   retired, that was the v0.1.4 crash).
3. Stages `app/icon/res` into the tree as `branding/icon/res` for
   `-Papp.iconDir` (relative paths resolve against the tree root).
4. Applies the stability patch(es), verifying before/after.

Every check fails LOUDLY with a `::error::` message naming what drifted
and which base commit to re-derive against.

## The pin file

`app/pins/emacshell.txt` records repo / ref / commit + the WHY (which
capabilities this pin must carry, which run proved them).  Bump
DELIBERATELY: re-run apply.sh, re-derive any new drift gates, run the
whole train, and record the bump (changelog comment in the pin file).
Never hand-edit the vendored tree — apply.sh owns it end to end.

## The CI train (all lanes must be green)

1. **Elisp/overlay checks** — byte-compile + the repo's own check.sh.
2. **Bootstrap + apt repo lanes** (per appIdBase!): the bootstrap
   binaries carry the applicationId baked in (ELF DT_RUNPATH, absolute
   symlinks) — a downstream that reuses the base-prefixed zip ships a
   DEAD prefix on device (the v0.1.3 launch crash).  The base derives
   the apt repo PER appIdBase; the bootstrap lane builds/pins it.
3. **Assemble lanes** (flavor x api = 4 APKs): the workflow passes
   ALL the personalization properties (see the custom-build skill) and
   GATES the merged manifest on the brand icon (`android:icon` AND
   `android:roundIcon` → `@mipmap/<brand>_icon`).
4. **install-smoke**: installs AND launches every APK on the emulator,
   cold and warm; greps the readiness marker
   (`<BRAND>_STARTUP_OK frame=gui buffer=*<brand>* error=none`);
   crash/ANR checks are SCOPED to the tested app's package id — the
   emulator's own launcher ANRs are false positives (the gate once
   died on nexuslauncher ANRs; scoping fixed it).

Claims need REAL evidence: cite run ids, grep the logs, verify sizes
server-side after upload.  "CI green" means every lane green —
download the install-smoke log and check the marker lines yourself.

## Repo laws (HARD)

- Author every commit as your model identity; end with BOTH
  Co-authored-by trailers (agent harness + `Khalid Rafi
  <khaalidrafi@gmail.com>`).  English commits, one topic each.
- Branch discipline: `ai/main` is the ONLY branch (Owner order
  2026-12-04: all branches resolved to ai/main).  Never push `main`;
  the working tree IS ai/main.  CI must be green before any claim.
- Small single-topic commits; evidence-first board notes in
  AI-REVIEW.org (what shipped, run ids, what waits for whom).
- Releases are cut ONLY on the Owner's explicit order: tag, 4 signed
  APKs + sha256 sidecars, sizes verified server-side post-upload,
  full provenance in the release body (base pin + run id).  If the
  order hasn't come, the release doesn't happen — write the board row
  and wait.

## Maintenance playbook

**Ride a new base capability** (e.g. a new personalization property):
re-pin → update apply.sh drift checks → pass the property in the
workflow → retrain → board row with run ids.

**A train goes red**: fresh clone the branch, download the failing
job's log, fix on ai/main, push, retrain.  Classify flakes first (the
emulator ANRs), scope the gate rather than retry blindly.

**The base retires a mechanism the overlay used** (e.g. the old
`-Papp.startupBuffer`): the drift check catches it at re-pin time;
migrate to the replacement (the early-EL pack) BEFORE bumping.
