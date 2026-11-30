#!/usr/bin/env python3
"""emacshell-features.py -- the Emacshell feature-flag registry.

Owner order 2026-11-29: our patches on upstream Emacs become BUILD
FLAGS, exactly like ./configure --with-mail / --with-webkit on PC.
A feature is a self-contained Gradle library module (feature-<name>)
that is INCLUDED IN THE BUILD ONLY WHEN ITS FLAG IS ON:

    ./gradlew assembleTermuxRelease -Pemacs.features=autofill

Flags are passed as the gradle property `emacs.features` (comma-
separated).  Unknown flags fail the build loudly.  Default: NO flags
-- the base app is Emacs + the Termux/Distro bundle and nothing else
(Owner order: no personal pkgs bundled; personalized builds live in
their OWN downstream repos, not here).

Each feature module MUST provide:
    feature-<name>/build.gradle            com.android.library
    feature-<name>/src/main/AndroidManifest.xml
    feature-<name>/README.md               what the flag does

and MAY provide:
    feature-<name>/src/main/java/**        Java (merged into the APK)
    feature-<name>/src/main/res/**         resources (manifest merger)
    feature-<name>/src/main/assets/emacshell/<pkg>/**
                                           site-lisp package, picked
                                           up DYNAMICALLY by
                                           EmacshellApplication (any
                                           dir directly under the
                                           merged assets/emacshell/
                                           tree becomes site-lisp).

Feature contract (pkg-agnostic by construction):
  * a feature NEVER patches the vendored Emacs/termux sources; it
    only adds classes/resources/assets of its own.  Patches that
    touch upstream sources stay in patch-emacs-java.py /
    patches/termux and are shared by every build, flags or not.
  * a feature MUST degrade gracefully when its runtime requirements
    are missing (e.g. autofill is API 26+; on older devices the
    service component simply never starts).

Usage:
  emacshell-features.py list              table of known features
  emacshell-features.py names              ALL registered flag names,
                                           comma-joined (for CI release
                                           builds: release ships every
                                           flag, Owner order 2026-11-30)
  emacshell-features.py check             validate the registry layout
  emacshell-features.py modules FEATURES  print gradle include lines
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# name -> (gradle property module, one-line description)
FEATURES = {
    "autofill": (
        "feature-autofill",
        "Android AutofillService: the app becomes the device's "
        "autofill provider, filling/saving passwords in OTHER apps "
        "from the standard pass(1) store ~/.password-store (API 26+)",
    ),
}


def parse_flags(value):
    """'autofill,foo' -> ['autofill', 'foo']; validates names."""
    flags = [f.strip() for f in (value or "").split(",") if f.strip()]
    for f in flags:
        if f not in FEATURES:
            raise SystemExit(
                "error: unknown emacs.features flag %r (known: %s)"
                % (f, ", ".join(sorted(FEATURES))))
    return flags


def check():
    ok = True
    for name, (module, _desc) in sorted(FEATURES.items()):
        base = ROOT / module
        for required in ("build.gradle", "src/main/AndroidManifest.xml",
                         "README.md"):
            if not (base / required).is_file():
                print("FAIL %s: missing %s" % (module, required))
                ok = False
        # A feature that ships site-lisp must place it under
        # assets/emacshell/<pkg>/ so EmacshellApplication's dynamic
        # discovery finds it.
        assets = base / "src/main/assets/emacshell"
        if assets.is_dir():
            dirs = [d for d in assets.iterdir() if d.is_dir()]
            if not dirs:
                print("FAIL %s: assets/emacshell exists but holds no "
                      "package directory" % module)
                ok = False
        print("ok   %s (%s)" % (module, name))
    # settings.gradle conditionally includes feature modules via the
    # template  include ":feature-${flag}"  driven by the same flag
    # names; app/build.gradle wires the dependency per flag.
    settings = (ROOT / "settings.gradle").read_text()
    appgradle = (ROOT / "app" / "build.gradle").read_text()
    for name, (module, _desc) in sorted(FEATURES.items()):
        if 'include ":feature-${flag}"' not in settings or ("'%s'" % name) not in settings.replace('"', "'"):
            print("FAIL settings.gradle: %s not conditionally included"
                  % module)
            ok = False
        else:
            print("ok   settings.gradle includes %s behind the %s flag"
                  % (module, name))
        if ("':%s'" % module) not in appgradle:
            print("FAIL app/build.gradle: %s dependency not wired" % module)
            ok = False
        else:
            print("ok   app/build.gradle wires %s" % module)
    return 0 if ok else 1


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    cmd = sys.argv[1].lstrip("-") if sys.argv[1].startswith("--") else sys.argv[1]
    if cmd == "list":
        for name, (module, desc) in sorted(FEATURES.items()):
            print("%-12s %s\n             %s" % (name, module, desc))
        return 0
    if cmd == "names":
        # Every registered flag, comma-joined: the default -Pemacs.features
        # value for RELEASE builds (Owner order 2026-11-30: "the Emacshell
        # app should be built with all our feature flags for release").
        print(",".join(sorted(FEATURES)))
        return 0
    if cmd == "check":
        return check()
    if cmd == "modules":
        for name in parse_flags(" ".join(sys.argv[2:])):
            print(":%s" % FEATURES[name][0])
        return 0
    raise SystemExit("unknown command %r" % cmd)


if __name__ == "__main__":
    sys.exit(main())
