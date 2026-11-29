TERMUX_PKG_HOMEPAGE="https://github.com/khaalidrafi/emacshell"
TERMUX_PKG_DESCRIPTION="pass(1)-style CLI over the Khalidmacs autofill store, with pass import/export bridges"
TERMUX_PKG_LICENSE="GPL-3.0-or-later"
TERMUX_PKG_MAINTAINER="Khalid Rafi <khaalidrafi@gmail.com>"
TERMUX_PKG_VERSION=0.2.0
TERMUX_PKG_REVISION=1
TERMUX_PKG_PLATFORM_INDEPENDENT=true
TERMUX_PKG_SKIP_SRC_EXTRACT=true
TERMUX_PKG_DEPENDS="bash"
TERMUX_PKG_SUGGESTS="gnupg, password-store"
TERMUX_PKG_AUTO_UPDATE=false
# Optional bridges: `pass-android import-pass` / `export-pass` shell
# out to `pass' (and thus gpg) only when the password-store pkg is
# installed; the core store commands are dependency-free bash.

termux_step_make_install() {
	install -Dm700 "$TERMUX_PKG_BUILDER_DIR/scripts/pass-android" \
		"$TERMUX_PREFIX/bin/pass-android"
	install -Dm644 "$TERMUX_PKG_BUILDER_DIR/emacshell-autofill.el" \
		"$TERMUX_PREFIX/share/emacs/site-lisp/emacshell-autofill.el"
}
