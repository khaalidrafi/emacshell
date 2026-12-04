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

;; --- pack early EL: pure-Elisp branding (Owner order 2026-12-03) -------------
;;
;; "You don't need to modify Android code to change startup buffer.
;; It can be changed through EL": a pack ships <name>-early.el,
;; site-start loads it before user init and the first frame, and
;; everything branding (splash, first buffer, logo) is plain EL.

(ert-deftest ep-tests-early-absent-no-op ()
  "A pack with no early file: no error, nothing recorded."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (make-directory (expand-file-name "site-lisp" tmp) 'parents)
      (with-temp-file (expand-file-name "site-lisp/auto-load-packs" tmp)
        (insert "a-pack\n"))
      (let ((emacshell-personalize--error nil))
        (let ((noninteractive nil))
          (emacshell-personalize--load-early-packs))
        (should (null emacshell-personalize--error)))
      (setenv "HOME" home))))

(ert-deftest ep-tests-early-applied-pure-el ()
  "The early file's EL runs at the early phase: splash inhibited,
the LOGO replaced (fancy-splash-image -- the personalization
feature supports changing the logo), first buffer branded."
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (make-directory (expand-file-name "site-lisp" tmp) 'parents)
      (with-temp-file (expand-file-name "site-lisp/auto-load-packs" tmp)
        (insert "my-brand\n"))
      (with-temp-file (expand-file-name "site-lisp/my-brand.el" tmp)
        (insert "(provide 'my-brand)\n"))
      (with-temp-file (expand-file-name "site-lisp/my-brand-early.el" tmp)
        (insert "\
(setq inhibit-startup-screen t
      inhibit-splash-screen t)
(setq fancy-splash-image
      (expand-file-name \"my-logo.ppm\"
                       (file-name-directory load-file-name)))
(setq initial-buffer-choice
      (lambda () (get-buffer-create \"*my-brand*\")))
"))
      (let ((inhibit-startup-screen nil)
            (inhibit-splash-screen nil)
            (fancy-splash-image nil)
            (initial-buffer-choice nil))
        (let ((noninteractive nil))
          (emacshell-personalize--load-early-packs))
        (should (equal inhibit-startup-screen t))
        (should (equal inhibit-splash-screen t))
        (should (equal fancy-splash-image
                       (expand-file-name "my-logo.ppm"
                                         (expand-file-name "site-lisp" tmp))))
        (should (functionp initial-buffer-choice))
        (should (equal (buffer-name (funcall initial-buffer-choice))
                       "*my-brand*")))
      (setenv "HOME" home))))

(ert-deftest ep-tests-early-error-recorded-not-signaled ()
  "A broken early file records its error; later packs still load."
  ;; Special, so the let-binding below is dynamic: the LOADED file's
  ;; setq reaches it (lexical bindings are invisible to load).
  (defvar ep-tests--good-brand-loaded nil)
  (ep-tests--with-home tmp
    (let ((home (getenv "HOME")))
      (setenv "HOME" tmp)
      (make-directory (expand-file-name "site-lisp" tmp) 'parents)
      (with-temp-file (expand-file-name "site-lisp/auto-load-packs" tmp)
        (insert "broken-brand\ngood-brand\n"))
      (with-temp-file (expand-file-name "site-lisp/broken-brand-early.el" tmp)
        (insert "(this is not elisp\n"))
      (with-temp-file (expand-file-name "site-lisp/good-brand-early.el" tmp)
        (insert "(setq ep-tests--good-brand-loaded t)\n"))
      (let ((ep-tests--good-brand-loaded nil)
            (emacshell-personalize--error nil))
        (let ((noninteractive nil))
          (emacshell-personalize--load-early-packs))
        (should (string-match-p
                 "broken-brand-early"
                 (or emacshell-personalize--error "")))
        (should (equal ep-tests--good-brand-loaded t)))
      (setenv "HOME" home))))

(ert-deftest ep-tests-early-batch-guard ()
  "Batch mode never loads early EL (site-start must stay
side-effect-free for `emacs --batch')."
  (let ((noninteractive t))
    (should (null (emacshell-personalize--load-early-packs)))))

;;; emacshell-personalize-tests.el ends here
