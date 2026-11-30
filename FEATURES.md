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

The Owner's personalized build repo (its own repo, nothing of it
lives here) builds on this mechanism: it can flip flags on and add
its own asset/site-lisp packages without forking Emacshell's app
code.
