;;; emacshell-personalize-tests.el --- ERT for the pack loader -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Tests for emacshell-personalize.el's pure parts: the pack-list
;; parser (site-lisp/auto-load-packs: one name per line, blank lines
;; and surrounding whitespace tolerated) and the batch-mode guard
;; (noninteractive never registers the window-setup hook).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'emacshell-personalize)

(defmacro ep-tests--with-home (tmp &rest body)
  "Run BODY with HOME bound to a temp dir; bind TMP to its name."
  (declare (indent 1))
  `(let ((,tmp (make-temp-file "ep-tests-" 'dir))
         (process-environment (copy-sequence process-environment)))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,tmp 'recursive))))

(ert-deftest ep-tests-pack-names-empty-when-no-file ()
  "No control file: no packs, no error."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (should (null (emacshell-personalize--pack-names)))
      (setenv "HOME" home))))

(ert-deftest ep-tests-pack-names-reads-list ()
  "One pack per line; blank lines and whitespace tolerated."
  (ep-tests--with-home tmp
    (let* ((home (getenv "HOME"))
           (site-lisp (expand-file-name "site-lisp" tmp)))
      (setenv "HOME" tmp)
      (make-directory site-lisp 'parents)
      (with-temp-file (expand-file-name "auto-load-packs" site-lisp)
        (insert " khalid-like-pack \n\npassword-store-android\n\n"))
      (should (equal (emacshell-personalize--pack-names)
                     '("khalid-like-pack" "password-store-android")))
      (setenv "HOME" home))))

(ert-deftest ep-tests-load-pack-missing-records-error ()
  "A pack with no entry file records one error, no signal."
  (let ((emacshell-personalize--error nil))
    (emacshell-personalize--load-pack "no-such-pack-anywhere")
    (should (string-match-p
             "no-such-pack-anywhere"
             (or emacshell-personalize--error "")))))

(ert-deftest ep-tests-run-prints-startup-ok ()
  "The readiness line names frame, buffer and first error, and the
pass probe names the trigger."
  (let ((emacshell-personalize--done nil)
        (emacshell-personalize--error nil)
        (emacshell-personalize--fallback-timer nil)
        (ep-captured))
    (cl-letf (((symbol-function 'emacshell-personalize--pack-names) #'ignore)
              ((symbol-function 'display-graphic-p) (lambda () t))
              ((symbol-function 'redisplay) #'ignore)
              ((symbol-function 'cancel-timer) #'ignore)
              ((symbol-function 'terpri) (lambda (&rest _) t))
              ((symbol-function 'princ)
               (lambda (s &rest _) (push s ep-captured))))
      (emacshell-personalize--run 'hook)
      (should (equal emacshell-personalize--done t))
      (should (string-match-p
               "EMACSHELL_PERSONALIZE pass trigger=hook"
               (mapconcat #'identity (reverse ep-captured) "")))
      (should (string-match-p
               "EMACSHELL_STARTUP_OK frame=gui buffer=.* error=none"
               (mapconcat #'identity (reverse ep-captured) ""))))))

(ert-deftest ep-tests-fallback-timer-runs-pass-once-frame-exists ()
  "With no frame yet the fallback is a no-op; once a graphic
frame exists it runs the pass (the window-setup hook that never
fired on the 0.1.4 trains)."
  (let ((emacshell-personalize--done nil)
        (emacshell-personalize--error nil)
        (emacshell-personalize--fallback-timer nil)
        (ep-captured))
    (cl-letf (((symbol-function 'emacshell-personalize--pack-names) #'ignore)
              ((symbol-function 'display-graphic-p) (lambda (&rest _) nil))
              ((symbol-function 'redisplay) #'ignore)
              ((symbol-function 'cancel-timer) #'ignore)
              ((symbol-function 'terpri) (lambda (&rest _) t))
              ((symbol-function 'princ)
               (lambda (s &rest _) (push s ep-captured))))
      ;; No frame yet: nothing runs, no probe printed (native-comp may
      ;; print unrelated "Compiling" chatter through princ; only the
      ;; EMACSHELL_PERSONALIZE lines are ours).
      (emacshell-personalize--from-timer)
      (should (null emacshell-personalize--done))
      (should (null (cl-member-if
                     (lambda (s) (string-match-p "EMACSHELL_PERSONALIZE" s))
                     ep-captured)))
      ;; Frame up: the pass runs via the timer trigger.
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                ((symbol-function 'window-live-p) (lambda (&rest _) t)))
        (emacshell-personalize--from-timer)
        (should (equal emacshell-personalize--done t))
        (should (string-match-p
                 "EMACSHELL_PERSONALIZE pass trigger=timer"
                 (mapconcat #'identity (reverse ep-captured) "")))))))

(ert-deftest ep-tests-batch-guard-defers ()
  "Batch mode never registers the hook nor the fallback timer
(site-start must stay side-effect-free for `emacs --batch')."
  (should (equal noninteractive (null (memq
       #'emacshell-personalize--from-hook window-setup-hook)))))

;; --- elisp-level branding controls (Owner order 2026-12-02) ------------------

(ert-deftest ep-tests-read-control-nil-when-absent ()
  "No control file: nil, no error."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (should (null (emacshell-personalize--read-control "inhibit-splash")))
      (should (null (emacshell-personalize--read-control "startup-buffer")))
      (setenv "HOME" home))))

(ert-deftest ep-tests-branding-inhibit-splash ()
  "The inhibit-splash control sets both splash inhibitors."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (make-directory (expand-file-name "site-lisp" tmp) 'parents)
      (with-temp-file (expand-file-name "site-lisp/inhibit-splash" tmp)
        (insert "true\n"))
      (let ((inhibit-startup-screen nil)
            (inhibit-splash-screen nil))
        ;; noninteractive is t under ERT batch; the guard must still
        ;; let the branding pass run when invoked from an
        ;; interactive Emacs -- so call the interactive path directly.
        (let ((noninteractive nil))
          (emacshell-personalize--apply-branding-controls))
        (should (equal inhibit-startup-screen t))
        (should (equal inhibit-splash-screen t)))
      (setenv "HOME" home))))

(ert-deftest ep-tests-branding-startup-buffer ()
  "The startup-buffer control installs a FUNCTION returning the
named buffer (never a plain string: strings get visited as files)."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (make-directory (expand-file-name "site-lisp" tmp) 'parents)
      (with-temp-file (expand-file-name "site-lisp/startup-buffer" tmp)
        (insert "*a-branded-buffer*\n"))
      (let ((initial-buffer-choice nil))
        (let ((noninteractive nil))
          (emacshell-personalize--apply-branding-controls))
        (should (functionp initial-buffer-choice))
        (should (equal (buffer-name (funcall initial-buffer-choice))
                       "*a-branded-buffer*")))
      (setenv "HOME" home))))

(ert-deftest ep-tests-branding-no-controls-leaves-vars ()
  "Without control files, the startup variables stay untouched."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (let ((initial-buffer-choice 'untouched))
        (let ((noninteractive nil))
          (emacshell-personalize--apply-branding-controls))
        (should (equal initial-buffer-choice 'untouched)))
      (setenv "HOME" home))))

;;; emacshell-personalize-tests.el ends here
