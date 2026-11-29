;;; emacshell-autofill-tests.el --- ERT tests for emacshell-autofill -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Run from the repo root:
;;
;;   emacs --batch -L feature-autofill/src/main/assets/emacshell/emacshell-autofill \
;;        -l feature-autofill/tests/emacshell-autofill-tests.el \
;;        -f ert-run-tests-batch-and-exit
;;
;; Every test runs against a TEMPORARY HOME so the real store is
;; never touched.  scripts/check.sh runs this whole file when an
;; Emacs binary is available.

;;; Code:

(require 'ert)
(require 'emacshell-autofill)

(defvar autofill-tests--home nil
  "Temporary HOME of the running test suite.")

(defmacro autofill-tests--with-store (&rest body)
  "Run BODY with a fresh store under a temporary HOME."
  `(let* ((home (make-temp-file "autofill-home-" t))
          (process-environment (cons (concat "HOME=" home)
                                     process-environment))
          ;; call-process runs subprocesses in default-directory; some
          ;; batch environments carry an abbreviated (tilde) cwd there,
          ;; which the child cannot chdir into.  Pin an absolute dir.
          (default-directory "/"))
     (let ((autofill-tests--home home))
       (unwind-protect (progn ,@body)
         (delete-directory home :recursive)))))

(defun autofill-tests--entry (label)
  "Convenience: read LABEL as (USER PASSWORD URIS)."
  (autofill-read-entry label))

(ert-deftest autofill-store-roundtrip ()
  "add -> read -> entries -> delete, through the plain JSON store."
  (autofill-tests--with-store
   (should (null (autofill-entries)))
   (autofill-add-entry "example" "joe" "s3cret" '("example.com"))
   (should (equal (autofill-tests--entry "example")
                  '("joe" "s3cret" ("example.com"))))
   (should (equal (mapcar #'car (autofill-entries)) '("example")))
   ;; The file is the plain per-entry JSON the service reads.
   (should (equal (let ((json-array-type 'list))
                    (with-temp-buffer
                      (insert-file-contents
                       (autofill--file "example"))
                      (goto-char (point-min))
                      (json-read)))
                  '((user . "joe") (password . "s3cret")
                    (uris "example.com"))))
   (autofill-delete-entry "example")
   (should (null (autofill-entries)))))

(ert-deftest autofill-label-sanitizing ()
  "Labels are file-system safe but human-recognizable."
  (autofill-tests--with-store
   (autofill-add-entry "gnu.org — rms" "rms" "pwd" '("gnu.org"))
   (should (file-exists-p (autofill--file "gnu.org — rms")))
   (should (equal (autofill-tests--entry "gnu.org — rms")
                  '("rms" "pwd" ("gnu.org"))))))

(ert-deftest autofill-host-match-parity ()
  "The Elisp matcher mirrors AutofillStore.match (the Java service)."
  (should (auth-source-autofill--host-match-p "example.com" "example.com"))
  (should (auth-source-autofill--host-match-p "example.com" "login.example.com"))
  (should-not (auth-source-autofill--host-match-p "login.example.com" "example.com"))
  (should (auth-source-autofill--host-match-p "https://example.com/x" "example.com"))
  (should-not (auth-source-autofill--host-match-p "example.com" "notexample.com"))
  (should-not (auth-source-autofill--host-match-p "example.com" "example.org"))
  (should (auth-source-autofill--host-match-p "*" "anything.example"))
  ;; Case-insensitive, per the Java matcher.
  (should (auth-source-autofill--host-match-p "Example.COM" "LOGIN.example.com")))

(ert-deftest autofill-auth-source-backend-search ()
  "auth-source-search sees the store once `autofill' is a source."
  (autofill-tests--with-store
   (let ((auth-sources '(autofill)))
     (autofill-add-entry "exact" "joe" "s-e" '("example.com"))
     (autofill-add-entry "sub" "joe" "s-s" '("mail.example.com"))
     (autofill-add-entry "any" "anybody" "s-u" '("*"))
     (let ((found (auth-source-search :host "example.com" :max 10)))
       ;; Ranking: exact before wildcard; every secret is a function.
       (should (equal (plist-get (car found) :user) "joe"))
       (should (equal (funcall (plist-get (car found) :secret)) "s-e"))
       (should (< (length found) 10)))
     ;; Host-wise suffix: mail.example.com matches example.com.
     (let ((found (auth-source-search :host "mail.example.com" :max 10)))
       (should (equal (funcall (plist-get (car found) :secret)) "s-s")))
     ;; :user filters; :require discards empty users.
     (let ((found (auth-source-search :host "mail.example.com"
                                      :user "nobody" :max 10)))
       (should (null found)))
     (let ((found (auth-source-search :host "mail.example.com"
                                      :require '(:user) :max 10)))
       (should found)))))

(ert-deftest autofill-auth-source-no-backend-out-of-the-box ()
  "Without `autofill' in auth-sources the store stays invisible."
  (autofill-tests--with-store
   (let ((auth-sources '()))
     (autofill-add-entry "hidden" "joe" "pwd" '("example.com"))
     (should (null (auth-source-search :host "example.com" :max 10))))))

(ert-deftest autofill-export-from-auth-source ()
  "autofill-export-auth-source pulls a secret FROM auth-source."
  (autofill-tests--with-store
   (let ((auth-sources (list (expand-file-name
                              "authinfo" autofill-tests--home))))
     (with-temp-file (car auth-sources)
       (insert "machine example.com login rms password gnu-pwd\n"))
     (autofill-export-auth-source "example.com")
     (should (equal (autofill-tests--entry "example.com — rms")
                    '("rms" "gnu-pwd" ("example.com")))))))

(ert-deftest autofill-parse-pass-entry ()
  "The pass(1) bridge follows the entry conventions exactly.
No fork involved: the pure parser over `pass show' output lines."
  ;; Full entry: password first line, login:, url: with scheme+path.
  (should (equal (autofill--pass-parse
                  '("first-line-pwd" "login: rms"
                    "url: https://www.gnu.org/x")
                  "gnu.org/rms")
                 '("rms" "first-line-pwd" "www.gnu.org")))
  ;; user: spelling also accepted; no url: -> name's first segment.
  (should (equal (autofill--pass-parse
                  '("pwd2" "user: rms")
                  "gnu.org/rms")
                 '("rms" "pwd2" "gnu.org")))
  ;; Password-only entry: empty user, uri from the name.
  (should (equal (autofill--pass-parse '("pwd3") "gnu.org")
                 '("" "pwd3" "gnu.org")))
  ;; Nothing parseable: empty user, no crash.
  (should (equal (autofill--pass-parse nil "gnu.org/rms")
                 '("" nil "gnu.org"))))

(ert-deftest autofill-pass-show-failure-is-not-a-password ()
  "A failing `pass show' yields nil, never shell error text."
  (autofill-tests--with-store
   (let ((process-environment (cons "PATH=/nonexistent" process-environment))
         (exec-path '("/nonexistent")))
     (should (null (autofill--pass-show "does/not/exist"))))))

;;; emacshell-autofill-tests.el ends here
