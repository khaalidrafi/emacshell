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
  this flag is on) is the Elisp bridge:
  * `M-x autofill-export-auth-source` — export an `auth-source`
    secret (netrc/plaintext/.gpg sources) into the autofill store;
  * `M-x autofill-add-entry`, `M-x autofill-list-entries`,
    `M-x autofill-get`, `M-x autofill-delete-entry` — manage the store
    from Emacs.
* The `password-store-android` apt pkg (packages/password-store-android)
  provides `pass-android`, a `pass(1)`-style CLI over the same store,
  plus import/export bridges for a gpg-encrypted `pass` store.

Pkg-agnostic by construction: auth-source pkgs, password-store pkgs or
any other Elisp package can read/write the store; nothing here is
specific to a particular Emacs package.  The module never touches the
vendored Emacs or termux sources.

Runtime requirement: Android 8.0 / API 26+ (the service is never bound
on older devices; the rest of the app is unaffected).

Enable on the device: Settings → System → Autofill service →
**Khalidmacs Autofill**.
