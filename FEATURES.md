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
the Owner's personalized build lives in the `khalidmacs-android`
repo).

## The registry

| Flag       | Module            | What it enables |
|------------|-------------------|-----------------|
| `autofill` | `feature-autofill` | Android AutofillService backed by `~/.password-store-android` — the store is an auth-source BACKEND (add `autofill` to `auth-sources`), so auth-source / password-store pkgs (and any Elisp) read and write the same plain-JSON store; pass(1) bridges both directions. See `feature-autofill/README.md`. |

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
   formats** (the autofill store is per-entry JSON), never through
   pkg-private APIs.
4. **Default off.**  CI and the released APKs build with no flags
   unless a release row on the board says otherwise.

## Feature-adjacent extras

* `packages/password-store-android` — an apt-repo pkg (seeded into
  the termux-packages tree by `scripts/build-bootstrap.sh` Patch 11,
  published via `packages.yml` with
  `extra_packages=password-store-android`): the `pass-android` CLI
  over the autofill store plus pass(1) import/export bridges.
* `EmacshellUsageServer` (org-activity loopback bridge) is currently
  app-main glue; it is a candidate for migration to the flag model
  (`usage`) when it needs to ship separately.

## Personalized builds

`khalidmacs-android` (the Owner's personal build repo) builds on this
mechanism: it can flip flags on and add its own asset/site-lisp
packages without forking Emacshell's app code.
