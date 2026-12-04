# emacshell-custom-build — an agent skill

Build a personalized Emacshell APK: your own logo, label, version,
startup screen, splash image and Elisp packs — WITHOUT forking or
patching any Emacshell code.  Everything below is a base capability of
khaalidrafi/emacshell (branch `ai/main`).  Canonical docs: FEATURES.md
("Personalized builds"), BUILD.org, DESIGN.org; the worked downstream
example is the Owner's own Android fork (named in the agent-team/
TODOS.org board rows).  Evidence in this file is from CI runs
47273590099/47273590042 (emacshell 7445377) and 47275381698 (the
reference downstream's train).

## When to use this skill

- "Build me a personalized Emacshell build with logo <X>"
- "Rebrand Emacshell for <brand>" (label, icon, version, app id)
- "Add my config/packs to the Emacshell APK"
- Any task that mixes Android APK identity with in-Emacs branding.

## The two logos (NEVER confuse them)

| Thing | What it is | Layer | How to change |
|---|---|---|---|
| **App logo** | the Android launcher/recents/settings icon | Android build | `-Papp.iconName` + `-Papp.iconDir` |
| **Splash logo image** | the picture inside the in-Emacs startup splash | Elisp | `fancy-splash-image` in `<name>-early.el` |

If the request says "app's logo", "launcher icon", or "the Android
app's logo itself" — that is the BUILD property, not the EL variable.

## The personalization surface (all `-P` gradle properties)

| Property | Default | Personalizes |
|---|---|---|
| `-Papp.apkBase` | `emacshell` | release APK file-name base |
| `-Papp.labelBase` | `Emacshell` | launcher/recents label (`"<Base> (Termux)"` / `"(Distro)"`) |
| `-Papp.appIdBase` | `emacshell` | applicationId base → side-by-side installs |
| `-Papp.versionName` | Emacshell's own | the app's version line |
| `-Papp.autofillLabel` | `Emacshell Autofill` | autofill service label in settings |
| `-Papp.iconName` | `emacshell_icon` | the app logo mipmap resource the manifest points at |
| `-Papp.iconDir` | *(none)* | res directory carrying that resource |
| `-Papp.autoLoadPacks` | *(none)* | comma list of site-lisp packs to auto-load |
| `-Pemacs.features` | *(none)* | feature flags (e.g. `autofill`) |

Nothing else is personalizable by design — labels, icons and packs are
the WHOLE branding surface (a downstream repo must patch ZERO
emacshell files; if you find yourself editing a tracked emacshell
resource, stop and re-read FEATURES.md).

## Recipe 1 — the app logo (launcher icon)

Create an icon res directory under your OWN resource name (nothing may
collide with `emacshell_icon`):

    icon-res/
    ├── mipmap-anydpi/mybrand_icon.xml        ← pre-adaptive fallback (API 24/25 layer-list)
    ├── mipmap-anydpi-v26/mybrand_icon.xml    ← adaptive icon (API 26+)
    ├── drawable/mybrand_icon_foreground.xml  ← vector, 108x108 viewport
    └── values/mybrand_icon_colors.xml        ← the background color

RULES (the build fails loudly if broken):
- BOTH `mipmap-anydpi/` and `mipmap-anydpi-v26/` shapes are REQUIRED.
- Keep the glyph inside the inner 66x66 safe zone (centered at 54,54)
  so no launcher mask clips it.
- The swapped name must differ from the base's own icon names.

Worked examples: the base `E` (search `emacshell_icon` in
`app/src/.../res`), the generic teal-ring fixture
`tests/branding-icon/` (#5EEAD4, `downstream_icon`), and the reference
downstream's violet K (its `app/icon/res/`).

Build: `-Papp.iconName=mybrand_icon -Papp.iconDir=/abs/or/rel/icon-res`
(a relative path resolves against the emacshell repo root).

## Recipe 2 — Elisp branding (startup screen / buffer / splash image)

Ship a pack with BOTH files (convention: `site-lisp/<name>/<name>.el`
providing `<name>`, plus `<name>-early.el`):

    assets/emacshell/mybrand/
    ├── mybrand-early.el   ← branding: loaded by site-start BEFORE user init
    │                         and BEFORE the first frame — the ONLY phase
    │                         where these variables still take effect
    └── mybrand.el         ← the pack entry point: loaded AFTER the GUI
                              frame is up (window-setup-hook)

`mybrand-early.el` — all three recipes, pick and mix:

```elisp
;; 1. No splash at all — your first screen takes over:
(setq inhibit-startup-screen t
      inhibit-splash-screen t)

;; 2. Or KEEP the splash but show YOUR image (the splash logo image):
(setq fancy-splash-image
      (expand-file-name "my-logo.png"
                        (file-name-directory load-file-name)))

;; 3. The first frame opens the branded buffer, not *scratch*:
;;    MUST be a FUNCTION — a plain string would be visited as a FILE.
(setq initial-buffer-choice
      (lambda () (get-buffer-create "*mybrand*")))
```

`mybrand.el` may set up directly (`after-init-time` is already set
when the loader requires it at window-setup time).

Reference implementation: the reference downstream's `<brand>-early.el`
+ `<brand>.el` pair (its early EL kills the splash and opens its
branded dashboard buffer as the first frame).

## Recipe 3 — wire the pack in

- Every directory under the merged `assets/emacshell/` becomes a
  site-lisp package, installed FLAT into the Android port's own
  `files/site-lisp/` on every boot (no environment variable crosses
  the Java/native boundary).
- `-Papp.autoLoadPacks=mybrand` ships the list as a `auto-load-packs`
  control file: the base's site-start requires `mybrand` for every
  INTERACTIVE Emacs after the frame is up, first-error captured.
  Batch mode never loads it; the early file never loads in batch.

## Readiness marker (the launch gate)

When the frame is up and every auto-load pack has been attempted, the
base prints to external-debugging-output:

    EMACSHELL_STARTUP_OK frame=gui buffer=*scratch* error=none

A missing marker means Emacs never reached a ready frame.  In CI,
`scripts/emulator-smoke.sh` greps it in logcat; override for a
downstream lane with:
`EMACSHELL_SMOKE_PKG`, `EMACSHELL_SMOKE_APP_ID_BASE`,
`EMACSHELL_SMOKE_FEATURES`, `EMACSHELL_SMOKE_STARTUP_MARKER`.
A downstream pack that wants its own gate prints
`<BRAND>_STARTUP_OK frame=... buffer=... error=...` the same way
(the reference downstream greps its own branded marker name).

## Build steps (from a clone of emacshell @ ai/main)

    git clone https://github.com/khaalidrafi/emacshell -b ai/main
    cd emacshell

    # 1. GNU APK inputs (pinned; generated, never committed):
    ./scripts/extract-gnu-apk.sh 29 arm64-v8a   # Android 10+ default
    #    use api 21 for Android 9-or-older; CI builds all 4 combos
    #    (flavor x api); -29 supports subprocesses (W^X restriction)

    # 2. Bootstrap (per-appIdBase!):
    #    - SAME appIdBase (emacshell): nothing to do.
    #    - YOUR OWN appIdBase: every bootstrap binary carries the
    #      applicationId baked in (ELF DT_RUNPATH) — you need your own
    #      bootstrap: pass `bootstrap_run_id` (a completed bootstrap
    #      workflow run's artifacts) or build it via Docker
    #      (scripts/run-docker.sh ./scripts/build-bootstraps.sh ...),
    #      then hand-pin the sha256 (pins/bootstrap-README.md).
    #      Skipping this = the v0.1.3 launch-crash class.

    # 3. Personalized assemble (flavor: Termux or Distro):
    ./gradlew --no-daemon assembleTermuxRelease \
      "-PgnuApkApi=29" \
      "-Pemacs.features=autofill" \
      "-Papp.apkBase=mybrand" "-Papp.versionName=1.0" \
      "-Papp.appIdBase=mybrand" "-Papp.labelBase=MyBrand" \
      "-Papp.autofillLabel=MyBrand Autofill" \
      "-Papp.autoLoadPacks=mybrand" \
      "-Papp.iconName=mybrand_icon" "-Papp.iconDir=/path/to/icon-res"

    # 4. Gate the icon (prove the RIGHT icon won, not just any icon):
    merged="$(find app/build/intermediates -name AndroidManifest.xml \
      -path '*TermuxRelease*' | head -n1)"
    grep -q 'android:icon="@mipmap/mybrand_icon"' "$merged"
    grep -q 'android:roundIcon="@mipmap/mybrand_icon"' "$merged"

## Checklist before claiming done

- [ ] Zero emacshell files patched (diff the tree against the pin)
- [ ] Both icon API shapes present; glyph inside the 66x66 safe zone
- [ ] `initial-buffer-choice` is a FUNCTION, not a string
- [ ] Emulator smoke green: marker seen, no crash/ANR for YOUR package
      (scope crash/ANR greps to `tech.khalidrafi.<appIdBase>.*` — the
      emulator's own launcher ANRs are false positives)
- [ ] APKs signed; sizes verified server-side if uploaded

Graduating to a durable repo? Use the companion skill
`emacshell-downstream-repo` (pins, apply.sh drift gates, the full CI
train, release discipline).
