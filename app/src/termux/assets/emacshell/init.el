;;; init.el --- Emacshell user init (Termux flavor)  -*- lexical-binding: t; -*-

;; Installed by EmacshellApplication on first boot; from then on this
;; file belongs to the user and is never overwritten by an upgrade.
;; Everything below is plain Emacs Lisp: delete or edit freely.

;;; Code:

;; Startup probe (see early-init.el): name this stage and the
;; load-path that reached user init.
(unless noninteractive
  (ignore-errors
    (princ (format "EMACSHELL_INIT loaded load-path=%s\n"
                   (mapconcat #'identity load-path ":"))
           'external-debugging-output)))

(defun emacshell-home ()
  "Return the app home directory (the Android port's HOME)."
  (or (getenv "HOME") (expand-file-name "~/")))

(defun emacshell-prefix ()
  "Return the Termux prefix of this installation."
  (or (getenv "PREFIX")
      (expand-file-name "usr" (emacshell-home))))

(defun emacshell-package-name ()
  "Return the applicationId of this emacshell build.

Derived from HOME (/data/data/<applicationId>/files), which is set by
the Emacs Android port itself and therefore the most reliable runtime
source of the package name."
  (file-name-nondirectory
   (directory-file-name
    (file-name-directory
     (directory-file-name (emacshell-home))))))

;; Re-run the shell selection from early-init.el; by the time user init
;; runs, the bootstrap has normally been unpacked as well.
(let ((bash (expand-file-name "bin/bash" (emacshell-prefix))))
  (when (file-executable-p bash)
    (setq shell-file-name bash)
    (setenv "SHELL" bash)))

(defun emacshell-open-terminal ()
  "Open the bundled Termux terminal in a separate Android activity.

Emacs stays running; the terminal is the vendored TermuxActivity, which
shares this application's UID and therefore the same files, sockets and
prefix.  This is the "open a real terminal next to Emacs" escape hatch
for anything that needs a full pty (ssh, apt/pkg, android tools).

Implementation note: Emacs 31.1 has no `android-start-activity' Lisp
primitive (the android-* APIs only cover clipboard, notifications and
directory access), so an Android `am start' is issued through
`start-process'.  `termux-am' from the bootstrap's termux-tools is
preferred over /system/bin/am because some Android 12+ builds deny
plain apps the ability to execute the system am wrapper."
  (interactive)
  (let* ((bin (expand-file-name "bin" (emacshell-prefix)))
         (termux-am (expand-file-name "termux-am" bin))
         (am (cond ((file-executable-p termux-am) termux-am)
                   ((file-executable-p "/system/bin/am") "/system/bin/am")
                   (t (user-error
                       "No `am' executable found; is the bootstrap installed?"))))
         (component (format "%s/com.termux.app.TermuxActivity"
                            (emacshell-package-name))))
    (start-process "emacshell-open-terminal" nil am
                   "start" "-n" component)
    (message "Started %s" component)))

;; Site-lisp packages the app ships are on EMACSLOADPATH already
;; (EmacshellApplication installs every directory under
;; assets/emacshell/ to ~/.emacs.d/site-lisp/<name>/).  As of the
;; 2026-11-29 restructure the base APK bundles only the app's own
;; `emacshell' command package: personal packages are NOT
;; bundled anymore.  Install them from their repos / MELPA
;; like any other Emacs package (or use a personalized downstream
;; build) and wire them here, in YOUR init.el.

;;; init.el ends here

