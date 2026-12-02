;;; site-start.el --- load the app-shipped emacshell commands -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Emacs loads `site-start' from any directory on `load-path' before
;; user init, unless started with -Q / --no-site-file.  Emacshell-
;; The app installs this directory's files into files/site-lisp,
;; the Android port's own site-lisp directory (on load-path by
;; the port's contract), which is how app-shipped commands reach
;; installs
;; whose first-boot init.el predates them (init.el is user-owned and
;; is never rewritten).
;;
;; Keep this file minimal: it must stay cheap and side-effect-free in
;; batch mode (scripts run `emacs --batch' with the same environment).
;; Prefix maintenance (sources.list and removing upstream's unshipped-dep
;; dpkg-perl subpackage) is handled at bootstrap build time and by
;; TermuxInstaller in the Android app layer, never on Emacs startup.

;;; Code:

(require 'emacshell nil t)

;; Personalization (Owner order 2026-12-01): auto-loaded config packs
;; (-Papp.autoLoadPacks at build time; the list ships as the
;; site-lisp/auto-load-packs control file).  Interactive-only: batch
;; mode must stay side-effect-free, and the packs themselves defer to
;; window-setup-hook (see emacshell-personalize.el).
;;
;; The elisp-level branding controls (Owner order, Discord 2026-12-02:
;; inhibit-splash / startup-buffer) also live there -- site-start runs
;; BEFORE the init files and BEFORE frame-initialize, and the splash
;; decision happens during command-line-1, so this is the only spot
;; where suppressing the GNU splash and pointing
;; `initial-buffer-choice' at the branded buffer can still take
;; effect; a pack loaded at window-setup could not un-show a splash.
(unless noninteractive
  (require 'emacshell-personalize nil t)
  (when (fboundp 'emacshell-personalize--apply-branding-controls)
    (emacshell-personalize--apply-branding-controls)))

;;; site-start.el ends here
