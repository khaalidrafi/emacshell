;;; emacshell-autofill.el --- the autofill store, from Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Shipped by the `autofill' BUILD FLAG (feature-autofill; see
;; FEATURES.md).  EmacshellApplication installs every directory under
;; assets/emacshell/ as site-lisp, so this package appears only in
;; builds assembled with -Pemacs.features=autofill.
;;
;; The store is the SAME plain per-entry JSON the Android
;; AutofillService reads and writes:
;;
;;   ~/.password-store-android/<label>.json
;;     {"user": "joe", "password": "s3cret", "uris": ["example.com"]}
;;
;; Consumers: the AutofillService (fill + save), this package (Elisp),
;; and the pass-android CLI (password-store-android apt pkg).  The
;; format is deliberately pkg-agnostic: auth-source and password-store
;; packages bridge through it instead of the service knowing about any
;; Elisp package.

;;; Code:

(require 'json)
(require 'auth-source)
(require 'cl-lib)

(defgroup emacshell-autofill nil
  "Read and write the Khalidmacs autofill credential store."
  :prefix "autofill-"
  :group 'applications)

(defun autofill-store-dir ()
  "Return the autofill store directory (~/.password-store-android)."
  (expand-file-name "password-store-android"
                    (or (getenv "HOME") (expand-file-name "~/"))))

(defun autofill--file (label)
  "Return the JSON file name for LABEL."
  (expand-file-name (concat (replace-regexp-in-string
                             "[^[:alnum:]_.@-]" "_" label)
                            ".json")
                    (autofill-store-dir)))

(defun autofill-entries ()
  "Return all store entries as an alist ((LABEL USER PASSWORD URIS)...)."
  (let ((dir (autofill-store-dir)) entries)
    (when (file-directory-p dir)
      (dolist (f (directory-files dir nil "\\.json\\'"))
        (let* ((label (substring f 0 (- (length f) 5)))
               (entry (autofill-read-entry label)))
          (when entry (push (cons label entry) entries)))))
    (nreverse entries)))

(defun autofill-read-entry (label)
  "Return (USER PASSWORD URIS) for LABEL, or nil when absent/invalid."
  (let ((file (autofill--file label)))
    (when (file-readable-p file)
      (condition-case nil
          (let* ((json (json-read-file file))
                 (user (cdr (assq 'user json)))
                 (pass (cdr (assq 'password json)))
                 (uris (cdr (assq 'uris json))))
            (list (if (stringp user) user "")
                  (if (stringp pass) pass "")
                  (delq nil
                        (mapcar (lambda (u) (and (stringp u) u))
                                (when (listp uris) uris)))))
        (error nil)))))

;;;###autoload
(defun autofill-list-entries ()
  "List autofill store entries (label, user, uris) in a help buffer."
  (interactive)
  (with-output-to-temp-buffer "*autofill-entries*"
    (princ "label  user  uris\n")
    (dolist (e (autofill-entries))
      (princ (format "%s  %s  %s\n"
                     (car e)
                     (nth 0 (cdr e))
                     (mapconcat #'identity (nth 2 (cdr e)) ", "))))))

;;;###autoload
(defun autofill-get (label)
  "Return the PASSWORD stored under LABEL; insert it at point."
  (interactive
   (list (completing-read "Autofill entry: "
                          (mapcar #'car (autofill-entries)))))
  (let ((entry (autofill-read-entry label)))
    (if (not entry)
        (user-error "No autofill entry named %s" label)
      (when (called-interactively-p 'any)
        (insert (nth 1 entry)))
      (nth 1 entry))))

;;;###autoload
(defun autofill-add-entry (label user password &optional uris)
  "Add or replace the autofill store entry LABEL (USER, PASSWORD, URIS).
URIS is a list of hosts the entry applies to (suffix match)."
  (interactive
   (let ((label (read-string "Entry label: ")))
     (list label
           (read-string "User: ")
           (read-passwd "Password: ")
           (split-string
            (read-string "URIs (comma-separated hosts, empty = universal): ")
            "[[:space:],]+" t))))
  (let ((dir (autofill-store-dir)))
    (unless (file-directory-p dir) (mkdir dir t)))
  (let ((json-encoding-pretty-print t))
    (with-temp-file (autofill--file label)
      (insert (json-encode
               `((user . ,user)
                 (password . ,password)
                 (uris . ,(if (listp uris) uris (list uris))))))))
  (set-file-modes (autofill--file label) #o600)
  (message "Autofill entry %s saved" label))

;;;###autoload
(defun autofill-delete-entry (label)
  "Delete the autofill store entry LABEL."
  (interactive
   (list (completing-read "Delete autofill entry: "
                          (mapcar #'car (autofill-entries)))))
  (let ((file (autofill--file label)))
    (if (file-exists-p file)
        (progn (delete-file file)
               (message "Autofill entry %s deleted" label))
      (user-error "No autofill entry named %s" label))))

;;;###autoload
(defun autofill-export-auth-source (host &optional user port)
  "Export an auth-source secret for HOST into the autofill store.
Looks the secret up with `auth-source-search' (netrc, plist, gpg
sources -- whatever `auth-sources' configures) and writes it as an
autofill entry labelled \"HOST — USER\" with HOST as its uri."
  (interactive
   (let ((host (read-string "Auth-source host: ")))
     (list host (read-string "User (empty = any): ")
           (read-string "Port (empty = any): "))))
  (let* ((found (auth-source-search :host host
                                    :user (when (and user (not (string= user ""))) user)
                                    :port (when (and port (not (string= port ""))) port)
                                    :max 1 :require '(:secret :user)))
         (entry (car found)))
    (unless entry
      (user-error "auth-source has no entry for %s" host))
    (let* ((secret (plist-get entry :secret))
           (password (if (functionp secret) (funcall secret) secret))
           (auser (or (plist-get entry :user) user "")))
      (unless (and password (stringp password) (not (string= password "")))
        (user-error "auth-source returned no secret for %s" host))
      (autofill-add-entry (concat host " — " auser)
                          auser password
                          (list host)))))

;;;###autoload
(defun autofill-import-pass (prefix)
  "Import pass(1) entries under PREFIX from ~/.password-store.
Each entry's first line is the password; a \"login:\" or \"user:\"
line supplies the user.  Requires the password-store-android pkg (or
any pass) on PATH.  Entries land in the autofill store as
\"pass/<name>\"."
  (interactive "sImport pass entries under: ")
  (let* ((pass-dir (expand-file-name ".password-store"
                                     (or (getenv "HOME") "~")))
         (names (when (file-directory-p pass-dir)
                  (delq nil
                        (mapcar (lambda (f)
                                  (when (string-match
                                         (concat "\\`" (regexp-quote prefix)
                                                 ".*\\.gpg\\'")
                                         f)
                                    (replace-regexp-in-string
                                     "\\.gpg\\'" "" f)))
                                (directory-files-recursively pass-dir "\\.gpg\\'"))))))
    (unless names (user-error "No pass entries under %s in %s" prefix pass-dir))
    (dolist (rel names)
      (let* ((name (replace-regexp-in-string
                    (concat "\\`" (regexp-quote (file-name-as-directory pass-dir))) ""
                    rel))
             (plain (shell-command-to-string
                     (concat "pass show " (shell-quote-argument name))))
             (lines (split-string plain "\n" t))
             (password (car lines))
             (user-line (car (cdr (cl-member-if
                                   (lambda (l)
                                     (string-match-p "\\`\\(login\\|user\\):" l))
                                   lines))))
             (user (if user-line
                       (replace-regexp-in-string "\\`\\(login\\|user\\):[[:space:]]*" ""
                                                 user-line)
                     "")))
        (when (and password (not (string= password "")))
          (autofill-add-entry (concat "pass/" name) user password
                              (list (replace-regexp-in-string
                                     "/.*" "" name))))))))

(provide 'emacshell-autofill)

;;; emacshell-autofill.el ends here
