#!/usr/bin/env python3
"""check-bootstrap-prefix.py -- a bootstrap zip must match its applicationId.

WHY (Owner report 2026-11-30: a personalized downstream build
crashed at launch, moments after startup, while installing the
bootstrap packages).  Root cause: every file inside the custom-prefix
bootstrap carries the application's data-directory prefix BAKED IN:

  * every ELF's DT_RUNPATH is  /data/data/<appId>/files/usr/lib
  * SYMLINKS.txt absolute targets live under /data/data/<appId>/
  * baked-in script/config paths name the same prefix

The personalized releases (applicationId tech.khalidrafi.<base>.*)
had reused the EMACSHELL-prefixed pinned zip -- the same sha256 pin, so no
pin check complained -- and every prefix binary was dead on device
("CANNOT LINK EXECUTABLE ... library not found").  A sha256 pin only
proves the zip is the EXPECTED one; it proves nothing about WHICH
applicationId the zip was built for.  This gate does.

Usage (exit 0 = the prefix matches; non-zero = refuse to ship):
  check-bootstrap-prefix.py <bootstrap.zip> <applicationId>

Examples:
  check-bootstrap-prefix.py bootstrap/termux/bootstrap-aarch64.zip \\
      tech.khalidrafi.emacshell.termux
  check-bootstrap-prefix.py bootstrap/termux/bootstrap-aarch64.zip \\
      tech.khalidrafi.<other-base>.termux   # must FAIL on an emacshell zip

Wired into CI before any APK is assembled (build.yml, packages.yml, and
any personalized downstream builder), so a prefix mismatch can never
reach a release again.
"""
import struct
import sys
import zipfile

# PT_* dynamic tags whose values are strings we check for baked prefixes.
DT_NEEDED = 1
DT_RPATH = 15
DT_RUNPATH = 29


def elf_prefix_violations(data, name, prefix_ok, expect_libdir):
    """Yield (file, what, found) for prefix-baked strings in one ELF."""
    try:
        if data[:4] != b"\x7fELF":
            return
        is64 = data[4] == 2
        if is64:
            e_phoff = struct.unpack_from("<Q", data, 0x20)[0]
            e_phentsize = struct.unpack_from("<H", data, 0x36)[0]
            e_phnum = struct.unpack_from("<H", data, 0x38)[0]
            e_shoff = struct.unpack_from("<Q", data, 0x28)[0]
            e_shentsize = struct.unpack_from("<H", data, 0x3A)[0]
            e_shnum = struct.unpack_from("<H", data, 0x3C)[0]
            e_shstrndx = struct.unpack_from("<H", data, 0x3E)[0]
        else:
            e_phoff = struct.unpack_from("<I", data, 0x1C)[0]
            e_phentsize = struct.unpack_from("<H", data, 0x2A)[0]
            e_phnum = struct.unpack_from("<H", data, 0x2C)[0]
            e_shoff = struct.unpack_from("<I", data, 0x20)[0]
            e_shentsize = struct.unpack_from("<H", data, 0x2E)[0]
            e_shnum = struct.unpack_from("<H", data, 0x30)[0]
            e_shstrndx = struct.unpack_from("<H", data, 0x32)[0]

        # Locate PT_DYNAMIC and the .dynstr section.
        dyn_off = dyn_size = None
        for i in range(e_phnum):
            off = e_phoff + i * e_phentsize
            p_type = struct.unpack_from("<I", data, off)[0]
            if p_type == 2:  # PT_DYNAMIC
                if is64:
                    dyn_off = struct.unpack_from("<Q", data, off + 8)[0]
                    dyn_size = struct.unpack_from("<Q", data, off + 32)[0]
                else:
                    dyn_off = struct.unpack_from("<I", data, off + 8)[0]
                    dyn_size = struct.unpack_from("<I", data, off + 20)[0]
        if dyn_off is None or e_shnum == 0:
            return  # static ELF: nothing prefix-baked in dynamic tags

        sections = []
        for i in range(e_shnum):
            off = e_shoff + i * e_shentsize
            sh_name, sh_type = struct.unpack_from("<II", data, off)
            if is64:
                sh_offset = struct.unpack_from("<Q", data, off + 24)[0]
                sh_size = struct.unpack_from("<Q", data, off + 32)[0]
            else:
                sh_offset = struct.unpack_from("<I", data, off + 16)[0]
                sh_size = struct.unpack_from("<I", data, off + 20)[0]
            sections.append((sh_name, sh_type, sh_offset, sh_size))
        shstr_off = sections[e_shstrndx][2]

        def sname(idx):
            end = data.index(b"\0", shstr_off + idx)
            return data[shstr_off + idx:end].decode("utf-8", "replace")

        dynstr = None
        for s in sections:
            if sname(s[0]) == ".dynstr":
                dynstr = s
        if dynstr is None:
            return

        def dstr(val):
            end = data.index(b"\0", dynstr[2] + val)
            return data[dynstr[2] + val:end].decode("utf-8", "replace")

        i = 0
        while i < dyn_size:
            if is64:
                tag, val = struct.unpack_from("<QQ", data, dyn_off + i)
            else:
                tag, val = struct.unpack_from("<II", data, dyn_off + i)
            if tag == 0:
                break
            if tag in (DT_RPATH, DT_RUNPATH):
                path = dstr(val)
                if path.startswith("/") and not path.startswith(prefix_ok):
                    yield (name, "DT_RUNPATH", path)
                elif not path.startswith("/") and path not in ("$ORIGIN", ""):
                    # relative runpaths are fine unless they escaped $ORIGIN
                    if "$ORIGIN" not in path:
                        yield (name, "DT_RUNPATH (relative, not $ORIGIN)", path)
            i += 16 if is64 else 8
    except (struct.error, ValueError, IndexError) as e:
        # A malformed ELF must fail loudly, not silently pass.
        yield (name, "ELF parse error (%s)" % e, data[:16].hex())


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    zip_path, app_id = sys.argv[1], sys.argv[2]
    if not app_id or "/" in app_id or app_id.startswith("."):
        raise SystemExit("error: implausible applicationId %r" % app_id)

    prefix = "/data/data/%s/" % app_id
    expect_libdir = prefix + "files/usr/lib"

    violations = []
    with zipfile.ZipFile(zip_path) as z:
        # 1. SYMLINKS.txt: absolute targets must live under our data dir.
        if "SYMLINKS.txt" in z.namelist():
            for line in z.read("SYMLINKS.txt").decode("utf-8", "replace").splitlines():
                if "←" not in line:
                    continue
                target = line.split("←", 1)[0]
                if target.startswith("/") and not target.startswith(prefix):
                    violations.append(("SYMLINKS.txt", "absolute symlink target", target))
            # Sanity: the bootstrap must HAVE symlinks with absolute
            # targets at all (a bootstrap without them never matched any
            # prefix and the check below would be vacuous).
            absolute = sum(
                1 for line in z.read("SYMLINKS.txt").decode("utf-8", "replace").splitlines()
                if line.startswith("/")
            )
            if absolute == 0:
                violations.append(("SYMLINKS.txt", "no absolute targets found at all", "vacuous check"))
        else:
            violations.append((zip_path, "no SYMLINKS.txt in the bootstrap", "-"))

        # 2. Every ELF's RPATH/RUNPATH must be our libdir (or relative).
        checked = 0
        for name in z.namelist():
            if not name.split("/")[-1].startswith(("lib", "ld-")):
                # Only ELF-looking entries; skip directories and data files.
                if not name.startswith(("bin/", "lib/", "libexec/", "usr/bin/", "usr/lib/")):
                    continue
            info = z.getinfo(name)
            if info.is_dir() or info.file_size < 64:
                continue
            head = z.open(name).read(5)
            if head[:4] != b"\x7fELF":
                continue
            checked += 1
            for v in elf_prefix_violations(z.read(name), name, prefix, expect_libdir):
                violations.append(v)
        if checked == 0:
            violations.append((zip_path, "no ELF files found in the bootstrap", "-"))

    if violations:
        print("FAIL: bootstrap %s does not match applicationId %s" % (zip_path, app_id))
        print("      (the binaries would be dead on device; the 2026-11-30 personalized-build launch bug)")
        for name, what, found in violations[:25]:
            print("  %s: %s: %s" % (name, what, found))
        if len(violations) > 25:
            print("  ... and %d more" % (len(violations) - 25))
        return 1
    print("ok: bootstrap prefix matches %s (%d ELFs checked, SYMLINKS.txt clean)" % (app_id, checked))
    return 0


if __name__ == "__main__":
    sys.exit(main())
