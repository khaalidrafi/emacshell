;;; emacshell-distro.el --- the proot-distro commands, app-shipped EL -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is APP CODE, not user config (Owner order, Discord
;; 2026-12-05: Emacshell's internal EL lives in site-lisp, not in the
;; first-boot init.el templates -- init.el is user-owned after first
;; boot and is never rewritten, so anything the app must keep current
;; ships in the site-lisp `emacshell' package, which
;; EmacshellApplication re-installs on every app start).  It carries
;; the proot-distro machinery both flavors' first-boot init.el files
;; used to define inline: existing installs (whose frozen init.el
;; still has the old copies) get the current versions too, and new
;; installs get a slim init.el from day one.
;;
;; The proot distro is a CHOICE (Owner order 2026-11-23: the distro
;; must be selectable).  "alpine" is the one bundled in the distro
;; flavor's APK (staged offline on first boot); every other alias
;; proot-distro knows installs over the network with
;; `emacshell-distro-install' and then logs in the same way.
;; `emacshell-distro-list' shows exactly what this build of
;; proot-distro supports.

;;; Code:

;; No `(require 'emacshell)' here: emacshell.el loads THIS file at its
;; end (before providing its feature), so a require back would recurse.
;; The helpers are declared instead and defined by the loader when
;; these commands run.
(declare-function emacshell--brand-buffer "emacshell" (name))
(declare-function emacshell-prefix "emacshell" ())
;; Defined (with the brand-name control-file reader) by emacshell.el,
;; which loads THIS file at its end; declared here for the compiler.
(defvar emacshell-brand-name)
(require 'term)

(defgroup emacshell-distro nil
  "The proot-distro commands of the Emacshell app."
  :prefix "emacshell-distro-"
  :group 'emacshell)

(defcustom emacshell-distro-name "alpine"
  "The proot-distro rootfs `emacshell-distro-login' enters.
\"alpine\" is bundled in the distro flavor's APK (offline).  Any other
alias known to proot-distro works after `emacshell-distro-install'
fetches it."
  :type '(choice (const "alpine") (const "debian") (const "ubuntu")
                 (const "arch") (const "archlinux") (const "fedora")
                 (const "opensuse") (const "kali") (string :tag "alias"))
  :group 'emacshell-distro)

(defun emacshell--proot-distro ()
  "Return the proot-distro binary path, or signal a helpful error."
  (let ((pd (expand-file-name "bin/proot-distro" (emacshell-prefix))))
    (unless (file-executable-p pd)
      (user-error "proot-distro is not installed in %s (bootstrap still running?)"
                  (emacshell-prefix)))
    pd))

(defun emacshell-distro-installed-p (distro)
  "Non-nil when DISTRO's rootfs is staged (its bin/sh exists)."
  (file-exists-p
   (expand-file-name
    "bin/sh"
    (expand-file-name
     (concat "var/lib/proot-distro/installed-rootfs/" distro)
     (emacshell-prefix)))))

;;;###autoload
(defun emacshell-distro-list ()
  "List the distros this proot-distro knows (installed + installable)."
  (interactive)
  (let ((pd (emacshell--proot-distro)))
    (with-current-buffer (get-buffer-create
                         (emacshell--brand-buffer "distros"))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "$ proot-distro list\n\n"))
      (start-process "emacshell-distro-list" (current-buffer)
                     pd "list")
      (special-mode)
      (pop-to-buffer (current-buffer)))))

;;;###autoload
(defun emacshell-distro-install (distro)
  "Install DISTRO's rootfs with proot-distro (needs the network).
Output streams into the install buffer (named after this build's
brand); when it finishes, `emacshell-distro-login' enters the new
rootfs.  Run `emacshell-distro-list' to see the exact aliases this
build supports (common ones: alpine, debian, ubuntu, arch, fedora,
opensuse, kali)."
  (interactive
   (list (completing-read
          "Install distro (proot-distro alias): "
          '("debian" "ubuntu" "arch" "archlinux" "fedora"
            "opensuse" "kali" "alpine")
          nil nil "debian")))
  (let ((pd (emacshell--proot-distro))
        (buffer (get-buffer-create (emacshell--brand-buffer "distro-install"))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "$ proot-distro install " distro "\n\n"))
      (goto-char (point-max))
      (start-process "emacshell-distro-install" buffer
                     pd "install" distro)
      (pop-to-buffer buffer))))

;;;###autoload
(defun emacshell-distro-login (&optional distro)
  "Open a term buffer logged into DISTRO via proot-distro.
DISTRO defaults to `emacshell-distro-name'; interactively, choose
among the installed rootfs.  The bundled \"alpine\" works offline
(its rootfs is unpacked from the APK on first boot); anything else
needs `emacshell-distro-install' first."
  (interactive
   (let* ((default (or emacshell-distro-name "alpine"))
          (installed
           (mapcar #'file-name-nondirectory
                   (ignore-errors
                     (directory-files
                      (expand-file-name
                       "var/lib/proot-distro/installed-rootfs"
                       (emacshell-prefix))
                      nil "^[^.]")))))
     (unless installed
       (user-error "No rootfs installed yet; M-x emacshell-distro-install"))
     (list (completing-read (format "Distro (default %s): " default)
                            installed nil t nil nil default))))
  (let* ((distro (or distro emacshell-distro-name "alpine"))
         (pd (emacshell--proot-distro)))
    (unless (emacshell-distro-installed-p distro)
      (user-error
       "%s rootfs is not installed; M-x emacshell-distro-install RET %s"
       distro distro))
    (let ((buffer (make-term (format "%s-distro-%s"
                                    (downcase emacshell-brand-name) distro)
                             pd
                             nil "login" distro)))
      (unless (and buffer (bufferp buffer))
        (error "Could not create term buffer"))
      (switch-to-buffer buffer)
      (term-mode)
      (term-char-mode))))

(provide 'emacshell-distro)

;;; emacshell-distro.el ends here
