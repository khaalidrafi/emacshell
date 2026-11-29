;;; emacshell-bridge.el --- Elisp side of the feature bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; PLATFORM SITE-LISP (the app's own glue, like the `emacshell' pkg:
;; not a personal package).  The client half of FeatureBridgeServer
;; (app/src/main/java/.../FeatureBridgeServer.java): a token-gated
;; loopback server the APP starts whenever at least one feature
;; module contributed a handler.  Its port and secret live in HOME
;; as emacshell-bridge-port / emacshell-bridge-secret -- private to
;; the app, and HOME on the Android port of Emacs IS the app's
;; files dir, so we read them with zero configuration.
;;
;; OWNER ORDER (Discord #hq, 2026-11-30): "We need to have ways for
;; Elisp to communicate with Android features.  In fact, all the
;; Emacshell feature patches should work like this."  This file is
;; THE way.  Features expose handlers on the server (e.g. the
;; `autofill' feature answers list/get/put/rm/match/service, so
;; password-store pkgs drive Android autofill over Elisp); new
;; features register the same way and need no client change here.
;;
;; Wire protocol (one request per connection, one line each way):
;;   "PING SECRET\n"                    -> {"ok":true,"features":[...]}
;;   "CALL SECRET FEATURE METHOD ARGS\n" -> the handler's JSON value,
;;                                          or {"error":"..."}.
;; ARGS is compact JSON for an object; omitted when there are none.

;;; Code:

(require 'json)

(defgroup emacshell-bridge nil
  "Call Android features of the Emacshell app over Elisp."
  :prefix "emacshell-bridge-"
  :group 'applications)

(defconst emacshell-bridge--port-file "emacshell-bridge-port"
  "Port file name, relative to HOME (written by the app).")

(defconst emacshell-bridge--secret-file "emacshell-bridge-secret"
  "Secret file name, relative to HOME (written by the app).")

(defun emacshell-bridge--home ()
  "Return HOME, defaulting to ~ when unset."
  (or (getenv "HOME") (expand-file-name "~/")))

(defun emacshell-bridge--read-home-file (name)
  "Return the first line of the HOME file NAME, or nil."
  (let ((f (expand-file-name name (emacshell-bridge--home))))
    (when (file-readable-p f)
      (with-temp-buffer
        (insert-file-contents-literally f)
        (goto-char (point-min))
        (buffer-substring-no-properties
         (point) (progn (end-of-line) (point)))))))

(defun emacshell-bridge--request (line)
  "Send one protocol LINE to the bridge, return the parsed JSON."
  (let ((port (emacshell-bridge--read-home-file
               emacshell-bridge--port-file))
        (secret (emacshell-bridge--read-home-file
                 emacshell-bridge--secret-file)))
    (unless (and port secret)
      (error "No feature bridge (not an Emacshell app, or no feature built in)"))
    (let ((port-n (condition-case nil (string-to-number port) (error 0))))
      (when (<= port-n 0)
        (error "Bad bridge port file")))
    (with-temp-buffer
      (let ((proc (open-network-stream
                   "emacshell-bridge" (current-buffer)
                   "127.0.0.1" (string-to-number port))))
        (unwind-protect
            (let ((tries 0))
              (process-send-string proc (concat line "\n"))
              (while (and (not (search-forward "\n" nil t))
                          (< (setq tries (1+ tries)) 40))
                (accept-process-output proc 1))
              (unless (looking-back "\n" nil)
                (error "Feature bridge did not answer (timeout)")))
          (delete-process proc))
        (goto-char (point-min))
        (json-read)))))

(defun emacshell-bridge--format-line (secret feature method args)
  "Build the CALL request line for FEATURE/METHOD/ARGS."
  (format "CALL %s %s %s %s" secret feature method
          (if args (json-encode-alist args) "{}")))

;;;###autoload
(defun emacshell-bridge-p ()
  "Return the list of registered feature names, or nil."
  (let ((secret (emacshell-bridge--read-home-file
                 emacshell-bridge--secret-file)))
    (unless secret
      (error "No feature bridge secret file in HOME"))
    (let ((resp (emacshell-bridge--request
                 (concat "PING " secret))))
      (when (eq (cdr (assq 'ok resp)) t)
        (append (cdr (assq 'features resp)) nil)))))  ; vectors -> list)

;;;###autoload
(defun emacshell-bridge-call (feature method &optional args)
  "Call FEATURE's METHOD with an ARGS alist over the feature bridge.
Return the parsed JSON response; an `error' key in the response is
signaled as an Emacs error.  Example:

  (emacshell-bridge-call \\='autofill \\='match \\='((domain . \"github.com\")))"
  (let* ((secret (emacshell-bridge--read-home-file
                  emacshell-bridge--secret-file))
         (resp (emacshell-bridge--request
                (emacshell-bridge--format-line secret feature method args))))
    (let ((err (cdr (assq 'error resp))))
      (when err
        (error "emacshell-bridge: %s %s: %s" feature method err)))
    resp))

(provide 'emacshell-bridge)
;;; emacshell-bridge.el ends here
