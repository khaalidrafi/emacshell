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
;; format is deliberately pkg-agnostic.
;;
;; THIS PACKAGE BUILDS ON THE EXISTING WHEELS, it does not replace
;; them (Owner order 2026-11-29: "Don't reinvent the wheel"):
;;
;; * auth-source (Emacs built-in; GNU Emacs Manual, "auth-source",
;;   chapters `Help for users' and `Help for developers'): the store
;;   is exposed as an auth-source BACKEND, exactly the way the
;;   built-in auth-source-pass exposes the Unix password store
;;   (chapter `The Unix password store': add the symbol
;;   `password-store' to `auth-sources').  Here the symbol is
;;   `autofill'.  Any Elisp that goes through `auth-source-search'
;;   (Gnus, tramp, smtpmail, magit-forge, any pkg) reads the autofill
;;   store through the same door; nothing about the service knows
;;   about any package.
;; * pass(1) and the existing `password-store' Emacs pkg (and its
;;   `pass' / `helm-pass' friends, listed as Related Packages in the
;;   manual): the wheel for gpg-based storage stays pass.  Interop is
;;   by BRIDGING, both directions -- `autofill-import-pass' follows
;;   the pass(1) conventions (first line = password, `login:'/`user:'
;;   and `url:' lines, the same entry layout `password-store' wraps)
;;   and the password-store-android pkg offers `pass-android
;;   import-pass' / `export-pass'.  We never re-implement gpg or the
;;   pass CLI.
;;
;; Manual sections this code was written against: (auth) `Help for
;; users', (auth) `The Unix password store', (auth) `Help for
;; developers' (the `auth-source-search' spec, `:secret' as a function,
;; the nnimap example), and the pass(1) man page (data model).

;;; Code:

(require 'json)
(require 'auth-source)
(require 'cl-lib)

(defgroup emacshell-autofill nil
  "Read and write the autofill credential store."
  :prefix "autofill-"
  :group 'applications)

(defgroup auth-source-autofill nil
  "The autofill credential store within auth-source."
  :prefix "auth-source-autofill-"
  :group 'auth-source)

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
          ;; json-read-file returns arrays as VECTORS by default;
          ;; bind `json-array-type' so URIS lands as a proper list
          ;; (a plain `listp' guard silently drops vectors -- a real
          ;; bug the ERT suite caught in the first version).
          (let* ((json-array-type 'list)
                 (json (json-read-file file))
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
  ;; The store changed under auth-source's nose: drop cached secrets
  ;; so the next `auth-source-search' sees the new state.
  (auth-source-forget-all-cached)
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
               (auth-source-forget-all-cached)
               (message "Autofill entry %s deleted" label))
      (user-error "No autofill entry named %s" label))))

;; -------------------------------------------------------------------
;; auth-source backend.
;;
;; Same shape as the built-in auth-source-pass (Emacs 26+): a backend
;; object, a parser keyed on an `auth-sources' symbol, and a search
;; function honoring the `auth-source-search' spec documented in the
;; `Help for developers' chapter of the auth-source manual.
;; -------------------------------------------------------------------

(defun auth-source-autofill--normalize-host (s)
  "Downcase S and strip any scheme and path, like the Java matcher."
  (replace-regexp-in-string
   "/.*$" ""
   (replace-regexp-in-string "^https?://" "" (downcase s))))

(defun auth-source-autofill--host-match-p (uri host)
  "Return non-nil when entry URI matches HOST (AutofillStore.match).
Same semantics as the Android service: scheme and path are stripped
from URI, then exact match, host-wise suffix match (\"example.com\"
matches \"login.example.com\") or the \"*\" wildcard."
  (let* ((u (auth-source-autofill--normalize-host uri))
         (h (auth-source-autofill--normalize-host host)))
    (or (string= u "*")
        (string= u h)
        (and (< (length u) (length h))
             (string-suffix-p (concat "." u) h)))))

(defun auth-source-autofill--rank (uris host)
  "Rank how specifically URIS match HOST (lower = better).
0 exact, 1 domain suffix, 2 wildcard, 3 universal (no uris)."
  (cond ((null uris) 3)
        (t
         (let ((best 4))
           (dolist (u uris best)
             (let* ((h (downcase host))
                    (v (replace-regexp-in-string "/.*$" ""
                            (replace-regexp-in-string "^https?://" ""
                                                       (downcase u)))))
               (cond ((string= v h) (when (> best 0) (setq best 0)))
                     ((string= v "*") (when (> best 2) (setq best 2)))
                     ((and (< (length v) (length h))
                           (string-suffix-p (concat "." v) h))
                      (when (> best 1) (setq best 1))))))))))

(cl-defun auth-source-autofill-search
    (&rest spec &key backend type host user port require max
           &allow-other-keys)
  "Given a search query, return matching autofill credentials.

See `auth-source-search' for the SPEC, BACKEND, TYPE, HOST, USER,
PORT, REQUIRE and MAX parameters.  Entries are ranked exact uri >
domain suffix > wildcard > universal (the manual's rule: the entry
matching the most items wins).  The secret is returned as a
function per the `Help for developers' chapter."
  (cl-assert (or (null type) (eq type (oref backend type)))
             t "Invalid autofill search: %s %s")
  (cond
   ((eq host t)
    (warn "auth-source-autofill does not handle host wildcards.")
    nil)
   ((null host) nil)
   (t
    (let* ((hosts (if (listp host) host (list host)))
           (users (delq nil (if (listp user) user (list user))))
           (need-user (and require (memq :user require)))
           (limit (or max 1))
           (results '())
           seen-labels)
      (dolist (h hosts)
        (let ((ranked
               (sort
                (copy-sequence
                 (mapcar (lambda (e)
                           (cons (auth-source-autofill--rank
                                  (nth 2 (cdr e)) h) e))
                         (autofill-entries)))
                (lambda (a b) (< (car a) (car b))))))
          (pcase-dolist (`(_rank . (,label . (,euser . ,_rest))) ranked)
            (when (and (< (length results) limit)
                       (not (member label seen-labels))
                       (or (null user)
                           (member euser users)
                           ;; auth-source-pass: an entry without a
                           ;; user is a candidate for any :user ask.
                           (equal euser ""))
                       (not (and need-user (equal euser ""))))
              (push label seen-labels)
              (push (list :host h
                          :port port
                          :user (if (equal euser "") (car users) euser)
                          :secret (lambda ()
                                    (nth 1 (autofill-read-entry label))))
                    results)))))
      ;; First host first, best rank first: stable enough for a
      ;; per-entry store where labels are unique.
      (nreverse results)))))

(defvar auth-source-autofill-backend
  (auth-source-backend
   :source "." ;; not used
   :type 'autofill
   :search-function #'auth-source-autofill-search)
  "Auth-source backend for the autofill credential store.")

(defun auth-source-autofill-backend-parse (entry)
  "Create an autofill auth-source backend from ENTRY."
  (when (eq entry 'autofill)
    (auth-source-backend-parse-parameters entry auth-source-autofill-backend)))

(if (boundp 'auth-source-backend-parser-functions)
    (add-hook 'auth-source-backend-parser-functions
              #'auth-source-autofill-backend-parse)
  (advice-add 'auth-source-backend-parse :before-until
              #'auth-source-autofill-backend-parse))

;;;###autoload
(defun autofill-enable ()
  "Enable the autofill store as an auth-source backend.
Adds the symbol `autofill' to `auth-sources' (the auth-source manual
chapter `The Unix password store' uses the same mechanism for
`password-store') and clears the auth-source cache.  Every package
going through `auth-source-search' then sees the autofill store."
  (interactive)
  (add-to-list 'auth-sources 'autofill)
  (auth-source-forget-all-cached)
  (message "autofill added to auth-sources"))

;; -------------------------------------------------------------------
;; Bridges to the existing wheels: auth-source and pass(1).
;; -------------------------------------------------------------------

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

(defun autofill--pass-show (name)
  "Return the pass(1) entry NAME as a list of lines, or nil on failure.
Uses `pass show' (the CLI the existing `password-store' Emacs pkg
wraps); a non-zero exit means no such entry -- never treat shell
error text as a password."
  (let ((buf (generate-new-buffer " *pass*"))
        lines)
    (unwind-protect
        (when (zerop (condition-case nil
                          (apply #'call-process "pass" nil buf nil
                                 "show" (split-string name "/" t))
                        ;; `pass' missing from PATH: a missing program
                        ;; signals file-missing -- that is a failed
                        ;; read, not a password.
                        (file-missing -1)))
          (with-current-buffer buf
            (setq lines (split-string (buffer-string) "\n" t)))
          lines)
      (kill-buffer buf))))

(defun autofill--pass-field (lines key)
  "Return the value of the pass(1) `KEY:' line in LINES, or nil."
  (let ((line (car (cl-member-if
                    (lambda (l)
                      (string-match-p (concat "\\`" key "[[:space:]]*:") l))
                    lines))))
    (when line
      (replace-regexp-in-string
       (concat "\\`" key "[[:space:]]*:[[:space:]]*") "" line))))

(defun autofill--pass-parse (lines name)
  "Parse a pass(1) entry (NAME, LINES from `pass show') into fields.
Follows the pass(1) data model: the first line is the password,
`login:'/`user:' supplies the user name, `url:' supplies the web
origin.  Return (USER PASSWORD URI-OR-NIL), with the uri taken from
the `url:' line's host or the first path segment of NAME (the
convention auth-source-pass documents with `gnu.org/rms.gpg')."
  (let* ((password (car lines))
         (user (or (autofill--pass-field lines "login")
                   (autofill--pass-field lines "user")
                   ""))
         (url (autofill--pass-field lines "url"))
         (uri (or (and url
                       (replace-regexp-in-string
                        "/.*$" ""
                        (replace-regexp-in-string "^https?://" "" url)))
                  (and name (not (string= name ""))
                       (replace-regexp-in-string "/.*" "" name)))))
    (list user password uri)))

;;;###autoload
(defun autofill-import-pass (prefix)
  "Import pass(1) entries under PREFIX from ~/.password-store.
The entry follows the pass(1) data model: the first line is the
password; `login:'/`user:' supplies the user name; `url:' supplies
the web origin (its host becomes the entry uri, falling back to the
first path segment of the name).  Requires the `pass' CLI (the
`password-store' apt pkg); entries land in the autofill store as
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
             (user-password-uri
              (autofill--pass-parse (autofill--pass-show name) name)))
        (pcase-let ((`(,user ,password ,uri) user-password-uri))
          (when (and password (not (string= password "")))
            (autofill-add-entry (concat "pass/" name)
                                user password
                                (if (or (null uri) (string= uri ""))
                                    nil
                                  (list uri)))))))))

(provide 'emacshell-autofill)

;;; emacshell-autofill.el ends here
