# feature-autofill

Build flag: `autofill` — `-Pemacs.features=autofill`

Ships an Android **AutofillService** (`EmacshellAutofillService`) so
the app can fill and save credentials system-wide, backed by a plain
per-entry JSON store that Emacs reads and writes directly:

```
$HOME/.password-store-android/<label>.json
{"user": "...", "password": "...", "uris": ["example.com"]}
```

* The service matches the current app/web domain against each entry's
  `uris` (suffix match on the host) and offers matching entries as
  autofill datasets; saved logins are written back as new entries
  (files are owner-only, 0600).
* `emacshell-autofill.el` (installed as site-lisp automatically when
  this flag is on) is the Elisp bridge.  It BUILDS ON the existing
  wheels rather than replacing them (GNU Emacs Manual, "auth-source",
  chapters `Help for users`, `The Unix password store` and `Help for
  developers`; pass(1) man page):
  * **auth-source backend** (the same mechanism the built-in
    `auth-source-pass` uses for the Unix password store): add the
    symbol `autofill` to `auth-sources` (or `M-x autofill-enable`)
    and EVERY package that goes through `auth-source-search` — Gnus,
    tramp, smtpmail, magit-forge, any pkg — reads the store.  Entries
    rank exact uri > domain suffix > wildcard > universal, and the
    secret is returned as a function, exactly per the manual.
  * `M-x autofill-export-auth-source` — export an `auth-source`
    secret (netrc/plaintext/.gpg sources) into the autofill store;
  * `M-x autofill-import-pass` — import `pass(1)` entries, following
    the pass data model (first line = password, `login:`/`user:`,
    `url:` lines); pass(1) and the existing `password-store` Emacs
    pkg stay the wheel for gpg storage, we only bridge;
  * `M-x autofill-add-entry`, `M-x autofill-list-entries`,
    `M-x autofill-get`, `M-x autofill-delete-entry` — manage the store
    from Emacs.
* The `password-store-android` apt pkg (packages/password-store-android)
  provides `pass-android`, a `pass(1)`-style CLI over the same store,
  plus import/export bridges for a gpg-encrypted `pass` store.

Gate: `feature-autofill/tests/emacshell-autofill-tests.el` (ERT;
`scripts/check.sh` byte-compiles and runs the suite when an Emacs
binary is available).  The pkg copy in
`packages/password-store-android/` must stay byte-identical
(`scripts/check.sh` verifies).

Pkg-agnostic by construction: auth-source pkgs, password-store pkgs or
any other Elisp package can read/write the store; nothing here is
specific to a particular Emacs package.  The module never touches the
vendored Emacs or termux sources.

Runtime requirement: Android 8.0 / API 26+ (the service is never bound
on older devices; the rest of the app is unaffected).

Enable on the device: Settings → System → Autofill service →
**Khalidmacs Autofill**.
