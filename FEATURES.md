# FEATURES — Emacshell build flags

Owner order 2026-11-29: our patches on upstream Emacs become **build
flags**, exactly like `./configure --with-mail` / `--with-webkit` on
PC.  Optional capabilities are compiled in ONLY when their flag is on,
and every flag is **pkg-agnostic**: a feature exposes a general
capability that any downstream Emacs package can consume — not a hook
for one specific package.

```sh
./gradlew assembleTermuxRelease                      # base: no features
./gradlew assembleTermuxRelease -Pemacs.features=autofill
./gradlew assembleTermuxRelease -Pemacs.features=autofill,other
```

The base app is Emacs + the Termux/Distro bundle and **nothing else**
— no personal pkgs are bundled anymore (eservo/elwidget moved out;
the Owner's personalized build lives in its OWN repo, not here).

## The registry

| Flag       | Module            | What it enables |
|------------|-------------------|-----------------|
| `autofill` | `feature-autofill` | Android AutofillService: the app becomes the device's autofill PROVIDER, filling/saving passwords in OTHER apps from the standard pass(1) store `~/.password-store` (gpg entries; same store as `pass`/password-store pkgs/auth-source-pass). The Elisp side (auth-source-pass enablement, `pass-android` CLI, apt pkg) lives in its own repo: khaalidrafi/password-store-android. See `feature-autofill/README.md`. |

The machine-readable registry is `scripts/emacshell-features.py`
(`list`, `check`, `modules`); `scripts/check.sh` validates it and
CI fails when a registered module loses its required files.

## Anatomy of a feature

A feature is a self-contained Gradle library module:

```
feature-<name>/
  build.gradle                    com.android.library, no deps by policy
  src/main/AndroidManifest.xml    components (merged into the app)
  src/main/java/**                Java code
  src/main/res/**                 resources
  src/main/assets/emacshell/<pkg>/
                                  site-lisp package; picked up
                                  DYNAMICALLY by EmacshellApplication
                                  (every dir under assets/emacshell/
                                  becomes site-lisp + EMACSLOADPATH)
  README.md                       what the flag does
```

Contract (what keeps features pkg-agnostic and the base app clean):

1. **A feature never patches the vendored Emacs or termux sources.**
   Patches that touch upstream sources stay in
   `scripts/patch-emacs-java.py` and `patches/termux/` and apply to
   EVERY build, flags or not — they are repackaging concerns
   (dynamic package names), not features.
2. **A feature must degrade gracefully** when its runtime
   requirements are missing (e.g. autofill is API 26+; on older
   devices the service component is simply never bound).
3. **A feature communicates with Elisp through open, plain-file
   formats** (the autofill store is the standard pass(1) store), never through
   pkg-private APIs.
4. **Off only when asked, on for every release.**  Each flag is OFF for
   plain `./gradlew` local builds (the base app stays lean during
   development).  RELEASE builds -- CI's `assembleXRelease` lane and
   every shipped APK -- build with **every registered flag**
   (`emacshell-features.py names`), Owner order 2026-11-30: "the
   Emacshell app should be built with all our feature flags for
   release"; the `emacs_features` workflow input still overrides for
   deliberate no-flag/bisect builds.

## The feature bridge (Elisp <-> Android, all features)

Owner order (Discord #hq, 2026-11-30): "We need to have ways for Elisp
to communicate with Android features. In fact, all the Emacshell
feature patches should work like this."

* `FeatureBridge`/`FeatureBridgeServer` (app): a token-gated loopback
  server the app starts whenever at least one feature module
  contributed a handler. Port and secret live in HOME
  (`~/emacshell-bridge-port`, `~/emacshell-bridge-secret`).
* A feature module contributes a handler by shipping the one-line
  asset `assets/feature-bridge/<name>` (its handler class) -- build
  flag only, no Java change in the base app, exactly like site-lisp
  asset directories.
* `emacshell-bridge.el` (platform site-lisp pkg): the Elisp client;
  `(emacshell-bridge-call "autofill" "match" '((domain . "example.com")))`.
* First consumer: the `autofill` feature (`AutofillBridge`): the
  password-store pkgs drive Android autofill over Elisp
  (list/get/put/rm/match/service).
* Tests: `tests/emacshell-bridge-tests.el` (ERT, real in-process
  loopback round-trip; `scripts/check.sh`) +
  `FeatureBridgeInstrumentedTest` (on-emulator, the exact wire) +
  the release-APK install gate in `scripts/emulator-smoke.sh`.

## Feature-adjacent extras

* `password-store-android` — NOT an emacshell pkg anymore (Owner
  order 2026-11-30, unbundling): it lives in its OWN repo
  (khaalidrafi/password-store-android) — the Elisp + `pass-android`
  CLI + apt pkg around the pass(1) store the autofill service reads.
  Personalized downstream builders bundle it; plain
  Emacshell builds stay free of it.
* `EmacshellUsageServer` (org-activity loopback bridge) is currently
  app-main glue; it is a candidate for migration to the flag model
  (`usage`) when it needs to ship separately.

## Personalized builds

Personalization is a **base capability** (Owner order, Discord
2026-12-01: Emacshell does "whatever branding and personalization"
a downstream overlay did), so a downstream builder — its own repo,
nothing of it lives here — rebrands and personalizes **purely with
`-P` properties + asset packs**, without forking or patching
Emacshell's app code:

| Property | Default | What it personalizes |
|----------|---------|----------------------|
| `-Papp.brandName` | `Emacshell` | **THE personalization/branding flag** (Owner order, Discord 2026-12-05: the personalization feature is a build flag of Emacshell, covering the COMPLETE branding): every user-visible "Emacshell" derives from this string -- the labels below, the autofill label, the release APK file name, the GNU Emacs library's own labels and strings (options screen, background-service notification, documents-provider root, restart captions) and the in-Emacs names (via the site-lisp `brand-name` control file).  ABI names (applicationId, apt-repo tags) never move. |
| `-Papp.apkBase` | the brand name, lowercased | release APK file-name base (explicit override) |
| `-Papp.labelBase` | the brand name | launcher/recents label (`"<Brand> (Termux)"`; explicit override) |
| `-Papp.appIdBase` | `emacshell` | applicationId base (side-by-side installs; apt-repo names are ABI and stay) |
| `-Papp.versionName` | Emacshell's own | the app's version line |
| `-Papp.autofillLabel` | `"<Brand> Autofill"` | the autofill service label in settings (this was a downstream overlay's only strings.xml patch — no tracked resource is personalized anymore) |
| `-Papp.iconName` | `emacshell_icon` | **the app logo**: the mipmap resource the manifest's `android:icon`/`roundIcon` point at |
| `-Papp.iconDir` | *(none)* | res directory carrying the `-Papp.iconName` resources (swaps the launcher icon) |
| `-Papp.autoLoadPacks` | *(none)* | comma list of site-lisp packs to **auto-load** |
| `-Pemacs.features` | *(none; releases ship all flags)* | feature flags to compile in |

**Config packs.** Every directory under `assets/emacshell/` becomes a
site-lisp package — installed FLAT into the Android port's own
`files/site-lisp/` (on `load-path` by the port's contract; no
environment variable ever crosses the Java/native boundary).
`-Papp.autoLoadPacks=<names>` makes the pack's entry point load for
every **interactive** Emacs the app starts, **after the initial GUI
frame is up** (`window-setup-hook`, first-error captured): the
deferred-startup pattern proven by a downstream build's 0.1.4 launch-crash
fix (the 0.1.3 crash was config loading too early, with no frame and
no user init).  The build ships the list as a control file
(`auto-load-packs`) that re-installs on every boot.  Pack entry
convention: `site-lisp/<name>/<name>.el` providing `<name>`; when
the loader requires it at window-setup time, `after-init-time` is
set and the pack may set up directly (a pack loaded earlier must add
its own `window-setup-hook` — that downstream pack follows this and
works unchanged).

**Branding is pure Elisp (early pack EL).** The splash, the first
frame's buffer and the **splash logo image** need no build property and no
Android code (Owner order, Discord 2026-12-03: "you don't need to
modify Android code to change startup buffer.  It can be changed
through EL"): a pack ships `<name>-early.el`, which site-start loads
BEFORE user init and before the first frame — the only phase where
the splash decision, `initial-buffer-choice` and
`fancy-splash-image` still take effect.  An early file is optional
(no file, no-op), loaded first-error-captured, and batch mode never
loads it.  The branding recipes, all plain EL:

```elisp
;; <name>-early.el

;; No splash at all -- the pack's own first screen takes over:
(setq inhibit-startup-screen t
      inhibit-splash-screen t)

;; ...or KEEP the splash but replace the GNU image with YOUR splash
;; logo image (any image format this Emacs can display: PNG/JPEG, SVG
;; where built with librsvg; image type auto-detected):
(setq fancy-splash-image
      (expand-file-name "my-logo.png"
                        (file-name-directory load-file-name)))

;; The first frame opens the branded buffer, not *scratch*:
(setq initial-buffer-choice
      (lambda () (get-buffer-create "*my-brand*")))
```

(`initial-buffer-choice` must be set to a FUNCTION for a buffer
name: a plain string would be visited as a file when no buffer with
that name exists yet.)

**The app logo (the Android launcher icon).** The Android app's own
logo — what the launcher, recents and settings show — is a build
property, NOT Elisp (Owner order, Discord 2026-12-04: "I asked for a
feature in Emacshell to change the Android app's logo itself, not
the fancy splash image"; the splash logo image above is the in-Emacs
splash picture, a different thing).  The manifest points
`android:icon`/`android:roundIcon` at a placeholder mipmap; a
downstream swaps the logo with two properties — no forked Android
code, no patched resources:

```sh
./gradlew assembleTermuxRelease \
  -Papp.iconName=mybrand_icon \
  -Papp.iconDir=/path/to/mybrand/icon-res
```

`-Papp.iconDir` is a **res source directory** (the one that contains
`mipmap-anydpi/`, `mipmap-anydpi-v26/`, `drawable/`, `values/`; a
relative path resolves against the repo root) carrying the icon
under the downstream's OWN resource name, so nothing collides with
the base icon files (they simply stay in the APK, unused and
harmless).  Both API shapes are required — the build fails loudly at
configuration time if either is missing:

```
icon-res/
├── mipmap-anydpi/mybrand_icon.xml      ← pre-adaptive fallback (API 24/25 layer-list)
├── mipmap-anydpi-v26/mybrand_icon.xml  ← adaptive icon (API 26+)
├── drawable/mybrand_icon_foreground.xml
└── values/mybrand_icon_colors.xml      ← the background color
```

The foreground is a vector drawable on the 108x108 adaptive-icon
viewport; keep the glyph inside the inner 66x66 safe zone (centered
at 54,54) so no launcher mask can clip it (the base `E` and the
generic teal-ring fixture in `tests/branding-icon/` are worked
examples).  CI proves the swap path on every push with that fixture
(the `App logo override smoke` job step in the build workflow), and
every plain assemble proves the default path.

**In-Emacs names (the brand-name control file).** The complete-branding
flag also reaches the Elisp layer: `-Papp.brandName` (any value other
than the default) ships the brand string as the site-lisp control file
`brand-name` (installed beside the package files by
`EmacshellApplication`, same contract as `auto-load-packs`, and absent
on the unbranded base build).  `emacshell.el` reads it into
`emacshell-brand-name` (default `"Emacshell"`) and every user-visible
name in the app-shipped Elisp derives from it — the distro command
buffers (`*<brand>-distros*`, `*<brand>-distro-install*`,
`<brand>-distro-<name>` term buffers).  Function names are API and
never change.

**Readiness marker.** Once the frame is up and every auto-load pack
has been attempted, the base prints
`EMACSHELL_STARTUP_OK frame=... buffer=... error=...` to
external-debugging-output: THE launch gate for every base
(`emulator-smoke.sh` greps it in logcat; override the marker name for
a downstream lane via `EMACSHELL_SMOKE_STARTUP_MARKER`).  A missing
marker means Emacs never reached a ready frame — the failure class
that downstream 0.1.3 crash belonged to.

**Vendoring packs from pins.** The base bundles only its own glue
(no-bundling law, per repo): a downstream repo pins a pack's source
(`pins/<pack>.txt`: repo / ref / commit), checks it out at that pin
and copies the tree into `assets/emacshell/<pack>/` before
assembling (a downstream overlay's `app/apply.sh` is the working
example) — this stays downstream forever, like the per-appIdBase
repo/CI/bootstrap/apt-repo and the pack contents themselves.

**Agent skills.** Everything in this section, as two ready-made agent
skills: `skills/emacshell-custom-build/SKILL.md` (the personalization
surface: both logos, the `-P` properties, the pack conventions, the
readiness marker, a full build recipe) and
`skills/emacshell-downstream-repo/SKILL.md` (the durable downstream
repo: pins, apply.sh drift gates, the CI train, release discipline).
The worked example is the Owner's own Android downstream; its name
and run evidence live in the agent-team/TODOS.org board rows.
