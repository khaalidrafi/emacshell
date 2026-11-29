;;; emacshell-bridge-tests.el --- ERT for the feature-bridge client -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Real round-trip tests: an in-process fake FeatureBridgeServer
;; (make-network-process :server t) speaks the exact wire protocol
;; documented in FeatureBridgeServer.java, and the client
;; (emacshell-bridge.el) talks to it over a real loopback socket --
;; the same path Emacs uses inside the app.  HOME is pointed at a
;; temp dir holding the port/secret files the app would write.

;;; Code:

(require 'ert)
(require 'json)
(require 'emacshell-bridge)

(defconst eb-tests--secret "deadbeefcafe0123"
  "Test bridge secret.")

(defvar eb-tests--server nil
  "The fake server process.")

(defvar eb-tests--home nil
  "The temp HOME of the running test.")

(defun eb-tests--handle (proc line)
  "Answer one request LINE on connection PROC like FeatureBridgeServer."
  (let* ((parts (split-string line))
         (verb (nth 0 parts))
         (given (nth 1 parts))
         reply)
    (setq reply
          (cond
           ((not (string= given eb-tests--secret))
            "{\"error\":\"unauthorized or malformed request\"}")
           ((string= verb "PING")
            "{\"ok\":true,\"features\":[\"fake\",\"autofill\"]}")
           ((string= verb "CALL")
            ;; CALL SECRET FEATURE METHOD ARGS -> echo the parsed args
            ;; back under the key the test asked for.
            (let* ((args-json (nth 4 parts))
                   (args (if (> (length args-json) 0)
                             (json-read-from-string args-json)
                           [])))
              (json-encode `((you-called . ,(nth 2 parts))
                            (method . ,(nth 3 parts))
                            (args . ,args)))))
           (t "{\"error\":\"unauthorized or malformed request\"}")))
    (process-send-string proc (concat reply "\n"))
    (delete-process proc)))

(defun eb-tests--start-server ()
  "Start the fake server; return the port."
  (let ((conn-filter (lambda (proc string)
                       (dolist (line (split-string string "\n" t))
                         (eb-tests--handle proc line)))))
    (setq eb-tests--server
          (make-network-process
           :name "eb-fake-server"
           :server t
           :host "127.0.0.1"
           :service 0
           :family 'ipv4
           :coding 'utf-8
           :filter conn-filter
           :sentinel (lambda (_proc _event) nil))))
  (process-contact eb-tests--server :service))

(defun eb-tests--setup-home ()
  "Create a temp HOME with the bridge port/secret files."
  (setq eb-tests--home (make-temp-file "eb-home-" t))
  (let ((port (eb-tests--start-server)))
    (with-temp-file (expand-file-name "emacshell-bridge-port" eb-tests--home)
      (insert (number-to-string port)))
    (with-temp-file (expand-file-name "emacshell-bridge-secret" eb-tests--home)
      (insert eb-tests--secret)))
  (setenv "HOME" eb-tests--home))

(defun eb-tests--teardown ()
  "Stop the fake server and restore HOME."
  (when (and eb-tests--server (process-live-p eb-tests--server))
    (delete-process eb-tests--server))
  (setq eb-tests--server nil)
  (when eb-tests--home
    (setenv "HOME" (or (getenv "EMACS_TEST_REAL_HOME") "/home"))
    (delete-directory eb-tests--home :recursive)
    (setq eb-tests--home nil)))

(ert-deftest eb-ping-returns-features ()
  "PING answers ok and lists the registered features."
  (unwind-protect
      (progn
        (eb-tests--setup-home)
        (should (equal (emacshell-bridge-p) '("fake" "autofill"))))
    (eb-tests--teardown)))

(ert-deftest eb-call-round-trips ()
  "CALL reaches the handler with feature, method and JSON args."
  (unwind-protect
      (progn
        (eb-tests--setup-home)
        (let ((resp (emacshell-bridge-call
                     "fake" "echo" '((domain . "github.com")
                                     (n . 2)))))
          (should (equal (cdr (assq 'you-called resp)) "fake"))
          (should (equal (cdr (assq 'method resp)) "echo"))
          (should (equal (cdr (assq 'domain (cdr (assq 'args resp))))
                         "github.com"))))
    (eb-tests--teardown)))

(ert-deftest eb-call-without-args ()
  "A call with no args sends an empty JSON object."
  (unwind-protect
      (progn
        (eb-tests--setup-home)
        (let ((resp (emacshell-bridge-call "fake" "ping" nil)))
          (should (equal (cdr (assq 'you-called resp)) "fake"))
          (should (equal (cdr (assq 'args resp)) nil))))
    (eb-tests--teardown)))

(ert-deftest eb-wrong-secret-is-refused ()
  "A wrong secret answers an error the client signals."
  (unwind-protect
      (progn
        (eb-tests--setup-home)
        (with-temp-file (expand-file-name "emacshell-bridge-secret"
                                           eb-tests--home)
          (insert "wrong-secret"))
        (should-error (emacshell-bridge-call "fake" "ping" nil)))
    (eb-tests--teardown)))

(ert-deftest eb-no-secret-file-errors ()
  "Without the secret file the client errors cleanly."
  (unwind-protect
      (progn
        (setq eb-tests--home (make-temp-file "eb-home-" t))
        (setenv "HOME" eb-tests--home)
        (should-error (emacshell-bridge-p)))
    (eb-tests--teardown)))

(ert-deftest eb-request-format ()
  "The CALL line format matches the documented protocol exactly."
  (let ((line (emacshell-bridge--format-line
               "s3cret" "autofill" "put"
               '((label . "github.com/khalid") (user . "k")))))
    (should (string-prefix-p "CALL s3cret autofill put " line))
    (should (string-match-p
             "\\`CALL s3cret autofill put {.*}\\'" line))
    ;; compact JSON, no spaces that would break the one-line protocol
    (should-not (string-match-p " : " line))))

;;; emacshell-bridge-tests.el ends here
