;;; init.el --- Emacshell user init (distro flavor)  -*- lexical-binding: t; -*-

;; Installed by EmacshellApplication on first boot; from then on this
;; file belongs to the user and is never overwritten by an upgrade.
;; Everything below is plain Emacs Lisp: delete or edit freely.
;;
;; This flavor additionally bundles an Alpine minirootfs (staged into
;; $PREFIX/var/lib/proot-distro/installed-rootfs/alpine on first boot)
;; and a bootstrap that includes proot and proot-distro.
;;
;; This file is DELIBERATELY slim (Owner order, Discord 2026-12-05:
;; the app's internal EL lives in site-lisp, not in init.el): the
;; app-shipped commands -- M-x termux, M-x termux-activity, M-x
;; termux-setup-storage, M-x termux-fix-repo, M-x termux-repair and
;; the proot-distro machinery M-x emacshell-distro-list /
;; emacshell-distro-install / emacshell-distro-login (the bundled
;; "alpine" rootfs logs in offline; any other distro installs over
;; the network first) -- are defined in the site-lisp `emacshell'
;; package, which the app re-installs on every start, so they stay
;; current on every install regardless of this file's age.  Add YOUR
;; configuration below.

;;; Code:

;; Startup probe (see early-init.el): name this stage and the
;; load-path that reached user init.
(unless noninteractive
  (ignore-errors
    (princ (format "EMACSHELL_INIT loaded load-path=%s\n"
                   (mapconcat #'identity load-path ":"))
           'external-debugging-output)))

;;; init.el ends here
