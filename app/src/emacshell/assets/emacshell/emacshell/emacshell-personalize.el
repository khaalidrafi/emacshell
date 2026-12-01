;;; emacshell-personalize.el --- auto-loaded config packs  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Personalization, moved INTO the base (Owner order, Discord
;; 2026-12-01: "We'll reduce divergence by adding personalization
;; feature to Emacshell which will be able to do whatever branding and
;; personalization you did for [the personalized build]").
;;
;; A build passes -Papp.autoLoadPacks=<comma list>; the build ships the
;; list as the plain asset file assets/emacshell/auto-load-packs, which
;; EmacshellApplication re-installs to site-lisp/auto-load-packs on
;; every boot.  This file reads that list and REQUIRES each pack
;; (assets/emacshell/<name>/ -> site-lisp/<name>/, on EMACSLOADPATH)
;; for every interactive Emacs the app starts.
;;
;; WHEN the packs load is the deferred-startup pattern proven by a
;; downstream 0.1.4 launch-crash fix, now generalized: site-start.el
;; loads BEFORE early-init.el, package-activate-all,
;; frame-initialize, tool-bar-setup and user init -- loading packs
;; there crashed a downstream 0.1.3 release (config ran with no GUI frame and
;; no user init).  So everything defers to `window-setup-hook': packs
;; load AFTER the initial frame is live and user init has completed.
;; A pack's entry file provides its own feature name
;; (site-lisp/<name>/<name>.el providing `<name>'); a pack loaded at
;; window-setup time can run its setup directly (after-init-time is
;; non-nil), one loaded earlier must add its own hook -- the same
;; convention that downstream pack uses, so existing packs work
;; unchanged.
;;
;; Batch mode never loads packs (noninteractive guard): scripts run
;; `emacs --batch' with the same environment, and site-start must
;; stay side-effect-free there.
;;
;; After the packs run (or fail), one machine-readable readiness line
;; is printed to external-debugging-output: EMACSHELL_STARTUP_OK
;; frame=... buffer=... error=... -- the launch gate for every base
;; (logcat on device, grep in emulator-smoke; parameterize the marker
;; name downstream via EMACSHELL_SMOKE_STARTUP_MARKER).

;;; Code:

(defvar emacshell-personalize--done nil
  "Non-nil once the auto-load pass has run.")

(defvar emacshell-personalize--error nil
  "First pack-load error string, if any.")

(defun emacshell-personalize--site-lisp ()
  "Return the installed site-lisp directory (HOME/.emacs.d/site-lisp)."
  (expand-file-name ".emacs.d/site-lisp"
                    (or (getenv "HOME") (expand-file-name "~/"))))

(defun emacshell-personalize--pack-names ()
  "Return the auto-load pack list (strings), or nil."
  (let ((list-file (expand-file-name
                    "auto-load-packs"
                    (emacshell-personalize--site-lisp))))
    (when (file-readable-p list-file)
      (with-temp-buffer
        (insert-file-contents list-file)
        (split-string
         (buffer-substring-no-properties (point-min) (point-max))
         "\n" t "[ \t]+")))))

(defun emacshell-personalize--load-pack (name)
  "Require pack NAME, recording the first failure."
  (condition-case err
      (unless (require (intern name) nil t)
        (let ((msg (format "%s: entry file %s.el not found on load-path"
                           name name)))
          (unless emacshell-personalize--error
            (setq emacshell-personalize--error msg))
          (message "emacshell-personalize: %s" msg)))
    (error
     (let ((msg (format "%s: %s" name (error-message-string err))))
       (unless emacshell-personalize--error
         (setq emacshell-personalize--error msg))
       (message "emacshell-personalize: pack error: %s" msg)))))

(defun emacshell-personalize--run ()
  "Load the auto-load packs and report readiness (window-setup time)."
  (unless emacshell-personalize--done
    (setq emacshell-personalize--done t)
    (dolist (name (emacshell-personalize--pack-names))
      (emacshell-personalize--load-pack name))
    (when (display-graphic-p)
      (ignore-errors (redisplay t)))
    ;; Machine-readable readiness line (logcat on device; the
    ;; launch gate in emulator-smoke).
    (terpri 'external-debugging-output)
    (princ
     (format "EMACSHELL_STARTUP_OK frame=%s buffer=%s error=%s\n"
             (if (display-graphic-p) "gui" "tty")
             (if (window-live-p (selected-window))
                 (buffer-name (window-buffer (selected-window)))
               "none")
             (or emacshell-personalize--error "none"))
     'external-debugging-output)))

(unless noninteractive
  (if after-init-time
      ;; Loaded after init (e.g. a pack loaded us late): run now.
      (emacshell-personalize--run)
    ;; The normal path: site-start loads this file before init, defer.
    (add-hook 'window-setup-hook #'emacshell-personalize--run)))

(provide 'emacshell-personalize)

;;; emacshell-personalize.el ends here
