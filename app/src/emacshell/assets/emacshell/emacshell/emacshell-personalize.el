;;; emacshell-personalize.el --- auto-loaded config packs  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Personalization, moved INTO the base (Owner order, Discord
;; 2026-12-01: "We'll reduce divergence by adding personalization
;; feature to Emacshell which will be able to do whatever branding and
;; personalization you did for [the personalized build]").
;;
;; A build passes -Papp.autoLoadPacks=<comma list>; the build ships
;; the list as the plain asset file assets/emacshell/auto-load-packs,
;; which EmacshellApplication re-installs to files/site-lisp/
;; (FLAT -- the port's own site-lisp directory, on load-path by the
;; port's contract; the old EMACSLOADPATH mechanism never reached the
;; native Emacs, 2026-12-01) on every boot.  This file reads that
;; list and REQUIRES each pack (assets/emacshell/<name>/ ->
;; site-lisp/<name>.el and siblings) for every interactive Emacs the
;; app starts.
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
;; However, the downstream 0.1.4 release trains (2026-12-01) never
;; printed ANY readiness line while the process stayed alive idling
;; in the command loop: `window-setup-hook' never ran there (or ran
;; empty).  So a repeating FALLBACK TIMER (3 s) also runs the same
;; pass once a graphic frame exists, and stage probes print at load
;; time and at pass start: the launch gate either turns green or the
;; last printed line names the stage that died.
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

(require 'subr-x)

(defvar emacshell-personalize--done nil
  "Non-nil once the auto-load pass has run.")

(defvar emacshell-personalize--error nil
  "First pack-load error string, if any.")

(defun emacshell-personalize--site-lisp ()
  "Return the installed site-lisp directory (HOME/site-lisp).
The Android port's OWN site-lisp directory, on load-path by the
port's contract (android.c android_site_load_path) -- not
~/.emacs.d/site-lisp: the app installs there since 2026-12-01."
  (expand-file-name "site-lisp"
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

(defun emacshell-personalize--read-control (name)
  "Return the trimmed contents of site-lisp control file NAME, or nil."
  (let ((file (expand-file-name
               name (emacshell-personalize--site-lisp))))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (string-trim (buffer-substring-no-properties
                      (point-min) (point-max)))))))

(defun emacshell-personalize--apply-branding-controls ()
  "Apply the elisp-level branding control files, if present.

Build-generated, optional control files in the site-lisp root
(Owner order, Discord 2026-12-02 -- \"brand/personalize further
on the Emacs Lisp level\"):

- inhibit-splash (-Papp.inhibitSplashScreen=true): set
  `inhibit-startup-screen'/`inhibit-splash-screen' so the GNU
  Emacs splash is never the first screen of a personalized build
  (the pack's own first screen takes over at window-setup).

- startup-buffer (-Papp.startupBuffer=<name>): point
  `initial-buffer-choice' at a get-buffer-create of that name, so
  the first frame opens the branded buffer instead of *scratch*.
  A FUNCTION is installed, never a plain string: a string would
  be visited as a FILE when no buffer with that name exists yet.

Site-start must call this before user init: the splash decision
happens during command-line-1.  Batch mode never applies anything
(here for symmetry; site-start already guards)."
  (unless noninteractive
    (when (emacshell-personalize--read-control "inhibit-splash")
      (setq inhibit-startup-screen t
            inhibit-splash-screen t))
    (let ((buffer-name (emacshell-personalize--read-control
                        "startup-buffer")))
      (when (and buffer-name (not (string-empty-p buffer-name)))
        (setq initial-buffer-choice
              (lambda () (get-buffer-create buffer-name)))))))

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

(defvar emacshell-personalize--fallback-timer nil
  "Repeating fallback timer running the pass if the hook never does.")

(defun emacshell-personalize--note (fmt &rest args)
  "Print a diagnostic line (external-debugging-output; logcat on Android)."
  (ignore-errors
    (princ (apply #'format fmt args) 'external-debugging-output)))

(defun emacshell-personalize--run (trigger)
  "Load the auto-load packs and report readiness.
TRIGGER names the caller for the diagnostic line: `hook', `timer'
or `direct'."
  (unless emacshell-personalize--done
    (setq emacshell-personalize--done t)
    (when emacshell-personalize--fallback-timer
      (cancel-timer emacshell-personalize--fallback-timer)
      (setq emacshell-personalize--fallback-timer nil))
    ;; Stage probe: proves the pass STARTED.  A missing readiness
    ;; line after this probe means a pack load blocks -- not a dead
    ;; hook (the 0.1.4 trains printed nothing at all).
    (emacshell-personalize--note
     "EMACSHELL_PERSONALIZE pass trigger=%s\n" trigger)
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

(defun emacshell-personalize--from-hook ()
  "Run the auto-load pass from `window-setup-hook'."
  (emacshell-personalize--run 'hook))

(defun emacshell-personalize--from-timer ()
  "Run the pass from the fallback timer; no-op while no frame exists."
  (cond
   (emacshell-personalize--done
    (when emacshell-personalize--fallback-timer
      (cancel-timer emacshell-personalize--fallback-timer)
      (setq emacshell-personalize--fallback-timer nil)))
   ((and (display-graphic-p)
         (window-live-p (selected-window)))
    (emacshell-personalize--run 'timer))))

(defun emacshell-personalize--schedule-fallback ()
  "Arm the repeating fallback timer (some builds never run the hook)."
  (unless (or noninteractive emacshell-personalize--fallback-timer)
    (setq emacshell-personalize--fallback-timer
          (run-at-time 3 3 #'emacshell-personalize--from-timer))))

(unless noninteractive
  (if after-init-time
      ;; Loaded after init (e.g. a pack loaded us late): run now.
      (emacshell-personalize--run 'direct)
    ;; The normal path: site-start loads this file before init,
    ;; defer to `window-setup-hook'.  But the 0.1.4 trains proved
    ;; some builds never run that hook (no marker ever printed
    ;; while the process idled in the command loop), so ALSO arm a
    ;; repeating fallback that runs the same pass once a graphic
    ;; frame exists, and print a load-time probe: site-start ran,
    ;; the channel works, and the next missing line names the stage
    ;; that died (Owner order 2026-12-01: the launch gate must turn
    ;; green or name its stage).
    (add-hook 'window-setup-hook #'emacshell-personalize--from-hook)
    (emacshell-personalize--note
     "EMACSHELL_PERSONALIZE site-start loaded\n")
    (emacshell-personalize--schedule-fallback)))

(provide 'emacshell-personalize)

;;; emacshell-personalize.el ends here
