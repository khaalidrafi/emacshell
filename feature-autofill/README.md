# feature-autofill

Build flag: `autofill` — `-Pemacs.features=autofill`

Ships an Android **AutofillService** (`EmacshellAutofillService`) so
the app can serve as the device's autofill PROVIDER: it fills and
saves passwords in OTHER apps (browsers, banking apps, any app with
password fields), backed by the standard **Unix password store**:

```
$HOME/.password-store/<path>/<entry>.gpg
```

The store IS `pass(1)` — same files, same gpg keys, same data model
(first line = password, `login:`/`user:` and `url:` lines; man pass,
DATA MODEL).  This is the wheel we build upon and never reinvent:

* **Decryption/encryption is gpg(1)** from the app's own Termux
  prefix (`$PREFIX/bin/gpg`), with `HOME` set to the app files dir, so
  keyrings (`~/.gnupg`) work exactly as inside Emacs or `pass(1)`.
* The **Elisp side lives in its own repo/pkg**,
  [password-store-android](https://github.com/khaalidrafi/password-store-android)
  (not bundled here): it enables Emacs' built-in `auth-source-pass`
  (GNU Emacs Manual "auth-source", chapter `The Unix password store`)
  on the same store and ships the `pass-android` CLI plus the apt-pkg
  recipe.  Personalized downstream builds bundle that pkg; plain
  Emacshell builds do not ship any Elisp for this feature.
* The service matches the current app/web domain against each
  entry's `url:` lines (and a leading host in the entry name),
  host-suffix match, and offers matching entries as datasets.
  Saving writes back a standard pass entry, gpg-encrypted to the
  nearest `.gpg-id` recipients (the `pass init` convention).
* No store on the device (`~/.password-store` absent, or gpg not
  installed): the service serves nothing and saves nothing — set the
  store up with `pass init` (or the password-store-android pkg) once.

Pkg-agnostic by construction: the store format is the pass(1)
standard, so `pass`, gopass, the MELPA `password-store` pkg,
`auth-source-pass` or any other pass-compatible consumer can read and
write what the autofill service serves.  The module never touches the
vendored Emacs or termux sources.

Gates: `scripts/check.sh` (feature registry + structural gates); the
Java matcher/parser parity suite runs in the
[password-store-android](https://github.com/khaalidrafi/password-store-android)
repo's ERT suite, asserted against `PassStore.parse`/`PassStore.match`
semantics.

Runtime requirement: Android 8.0 / API 26+ (the service is never
bound on older devices; the rest of the app is unaffected).

Enable on the device: Settings → System → Autofill service →
**Emacshell Autofill** (label carries the app brand of the build).
