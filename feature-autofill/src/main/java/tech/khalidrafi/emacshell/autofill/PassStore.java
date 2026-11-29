package tech.khalidrafi.emacshell.autofill;

/* PassStore -- the standard Unix password store (pass(1)) on Android.
 *
 * Owner order (Discord #hq, 2026-11-30): the autofill provider uses
 * THE PASSWORD STORE ITSELF as the credential store -- not a parallel
 * private format.  This is the wheel we build upon and never
 * reinvent:
 *
 *   ~/.password-store/<path>/<entry>.gpg
 *
 *   first line        the password
 *   `login:'/'user:'  the user name
 *   `url:'            a URI/host the entry is good for
 *
 * -- the pass(1) data model (man pass, DATA MODEL; the same layout
 * the MELPA `password-store' pkg and Emacs' built-in auth-source-pass
 * read and write; GNU Emacs Manual "auth-source", chapter `The Unix
 * password store').  The gpg work is delegated to gpg(1) from the
 * app's own Termux prefix ($PREFIX/bin/gpg), so encryption, key
 * handling and gpg-agent work exactly as for pass(1) on any machine.
 * The store is managed with `pass', `pass-android' or the
 * password-store pkgs; this class only READS and, for saves, WRITES
 * standard pass entries (encrypted to the recipients in .gpg-id, the
 * pass(1) convention).
 *
 * HOME is the app files dir (the Emacs Android port sets HOME to
 * it), so Emacs, the pass(1) CLI and this class all see the same
 * ~/.password-store and ~/.gnupg.
 *
* API floor: this module compiles at the app floor (24).  Do NOT
 * use the NIO Files API here -- it is API 26+ and the repo shipped
 * that bug once already (v0.1.5, TermuxInstaller).
 */

import android.content.Context;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

public final class PassStore {

    /** pass(1) store directory, under $HOME. */
    public static final String STORE_DIR_NAME = ".password-store";
    /** gpg(1) inside the app's Termux prefix: $HOME/usr/bin/gpg. */
    public static final String GPG_PATH = "usr/bin/gpg";

    private final File home;
    private final File dir;
    private final File gpg;

    private PassStore(File home, File dir, File gpg) {
        this.home = home;
        this.dir = dir;
        this.gpg = gpg;
    }

    public static PassStore open(Context context) {
        File home = context.getFilesDir();
        return new PassStore(home,
                new File(home, STORE_DIR_NAME),
                new File(home, GPG_PATH));
    }

    /** One pass entry, decrypted. */
    public static final class Entry {
        public final String label;    /* "github.com/khalid" */
        public final String user;     /* from login:/user: line */
        public final String password; /* first line */
        public final List<String> uris; /* url: lines + host in the name */

        Entry(String label, String user, String password, List<String> uris) {
            this.label = label;
            this.user = user;
            this.password = password;
            this.uris = uris;
        }
    }

    /* ----------------------------------------------------------- gpg */

    /** The gpg(1) binary of the app's Termux prefix, when usable. */
    public File gpg() {
        return (gpg.isFile() && gpg.canExecute()) ? gpg : null;
    }

    /** Whether the store can serve: gpg present, store directory present. */
    public boolean available() {
        return gpg() != null && dir.isDirectory();
    }

    /**
     * Run gpg(1) with the given arguments, feeding stdin (may be
     * null) and capturing stdout.  HOME is the app files dir, so
     * gpg reads the same ~/.gnupg keyring as in Emacs/pass(1).
     * Returns stdout, or null on any failure (wrong exit, no gpg).
     */
    private byte[] runGpg(String[] args, byte[] stdin) {
        File g = gpg();
        if (g == null)
            return null;
        String[] cmd = new String[args.length + 1];
        cmd[0] = g.getAbsolutePath();
        System.arraycopy(args, 0, cmd, 1, args.length);
        try {
            ProcessBuilder pb = new ProcessBuilder(cmd);
            Map<String, String> env = pb.environment();
            env.put("HOME", home.getAbsolutePath());
            env.put("GNUPGHOME", new File(home, ".gnupg").getAbsolutePath());
            env.put("PATH", new File(home, "usr/bin").getAbsolutePath()
                    + ":" + System.getenv("PATH"));
            /* No tty on a service thread; gpg must never prompt. */
            env.put("GPG_TTY", "");
            pb.redirectErrorStream(false);
            Process p = pb.start();
            OutputStream in = p.getOutputStream();
            if (stdin != null) {
                in.write(stdin);
                in.flush();
            }
            in.close();
            byte[] out = readAll(p.getInputStream());
            readAll(p.getErrorStream()); /* drain, never shown */
            if (p.waitFor() != 0)
                return null;
            return out;
        } catch (IOException e) {
            return null;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return null;
        }
    }

    private static byte[] readAll(InputStream in) throws IOException {
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int n;
        while ((n = in.read(buf)) > 0)
            bos.write(buf, 0, n);
        in.close();
        return bos.toByteArray();
    }

    /* -------------------------------------------------------- entries */

    /** All entry names (relative paths without .gpg), sorted. */
    public List<String> listNames() {
        List<String> out = new ArrayList<>();
        collect(dir, "", out);
        java.util.Collections.sort(out);
        return out;
    }

    private static void collect(File root, String prefix, List<String> out) {
        File[] files = root.listFiles();
        if (files == null)
            return;
        for (File f : files) {
            String name = f.getName();
            if (name.startsWith("."))
                continue; /* .gpg-id and friends are not entries */
            String rel = prefix.isEmpty() ? name : prefix + "/" + name;
            if (f.isDirectory())
                collect(f, rel, out);
            else if (name.endsWith(".gpg"))
                out.add(rel.substring(0, rel.length() - 4));
        }
    }

    /** The .gpg file for an entry name, or null when not present. */
    public File fileFor(String name) {
        if (!validName(name))
            return null;
        File f = new File(dir, name + ".gpg");
        return f.isFile() ? f : null;
    }

    /** pass(1) entry names: path-ish, no leading '/' or "..". */
    private static boolean validName(String name) {
        if (name == null || name.isEmpty()
                || name.startsWith("/") || name.contains(".."))
            return false;
        for (char c : name.toCharArray())
            if (c != '/' && c != '.' && c != '_' && c != '-'
                    && c != '@' && c != '+' && c != ' '
                    && !Character.isLetterOrDigit(c))
                return false;
        return true;
    }

    /** Decrypt and parse one entry by name; null when unreadable. */
    public Entry get(String name) {
        File f = fileFor(name);
        if (f == null)
            return null;
        byte[] plain = runGpg(new String[]{"--batch", "--quiet",
                "--decrypt", f.getAbsolutePath()}, null);
        if (plain == null)
            return null;
        return parse(name, new String(plain, java.nio.charset.StandardCharsets.UTF_8));
    }

    /** All entries, decrypted (unreadable ones are skipped). */
    public List<Entry> list() {
        List<Entry> out = new ArrayList<>();
        for (String name : listNames()) {
            Entry e = get(name);
            if (e != null)
                out.add(e);
        }
        return out;
    }

    /**
     * The pass(1) entry model: first line = password, `login:'/`user:'
     * = user, `url:' = URIs (man pass, DATA MODEL).
     */
    static Entry parse(String label, String text) {
        String password = "";
        String user = "";
        List<String> uris = new ArrayList<>();
        String[] lines = text.split("\n", -1);
        for (int i = 0; i < lines.length; i++) {
            String line = lines[i].replaceFirst("\r$", "");
            if (i == 0) {
                password = line;
                continue;
            }
            String l = line.toLowerCase();
            if (l.startsWith("login:") || l.startsWith("user:"))
                user = line.substring(line.indexOf(':') + 1).trim();
            else if (l.startsWith("url:") || l.startsWith("uri:")) {
                String u = line.substring(line.indexOf(':') + 1).trim();
                if (!u.isEmpty())
                    uris.add(u);
            }
        }
        /* A host as the first path segment (github.com/khalid) is the
         * pass(1) convention for web logins; treat it as a uri too. */
        int slash = label.indexOf('/');
        if (slash > 0) {
            String head = label.substring(0, slash);
            if (head.indexOf('.') >= 0 && !uris.contains(head))
                uris.add(head);
        }
        return new Entry(label, user, password, uris);
    }

    /**
     * Write an entry the pass(1) way: gpg-encrypt the text to the
     * recipients of the nearest .gpg-id (store root or the entry's
     * directory), then atomically replace the .gpg file.
     */
    public boolean put(String name, String user, String password,
                       List<String> uris) {
        if (!validName(name) || password == null || password.isEmpty())
            return false;
        List<String> recipients = gpgIdFor(name);
        if (recipients.isEmpty())
            return false; /* pass(1) refuses too: no recipients */
        StringBuilder text = new StringBuilder();
        text.append(password).append('\n');
        if (user != null && !user.isEmpty())
            text.append("login: ").append(user).append('\n');
        if (uris != null)
            for (String u : uris)
                if (u != null && !u.trim().isEmpty())
                    text.append("url: ").append(u.trim()).append('\n');

        File file = new File(dir, name + ".gpg");
        File parent = file.getParentFile();
        if (parent != null && !parent.isDirectory() && !parent.mkdirs())
            return false;
        File tmp = new File(parent, "." + name.replace('/', '_')
                + ".gpg.tmp");
        String[] full = new String[6 + 2 * recipients.size()];
        full[0] = "--batch";
        full[1] = "--yes";
        full[2] = "--trust-model";
        full[3] = "always";
        int i = 4;
        for (String r : recipients) {
            full[i++] = "--recipient";
            full[i++] = r;
        }
        full[i++] = "--output";
        full[i++] = tmp.getAbsolutePath();
        byte[] out = runGpg(full, text.toString()
                .getBytes(java.nio.charset.StandardCharsets.UTF_8));
        if (out == null) {
            tmp.delete();
            return false;
        }
        if (!tmp.renameTo(file)) {
            tmp.delete();
            return false;
        }
        return true;
    }

    /** Delete an entry; true when it existed and was removed. */
    public boolean delete(String name) {
        File f = fileFor(name);
        if (f == null)
            return false;
        if (!f.delete())
            return false;
        /* Prune now-empty directories up to the store root. */
        File parent = f.getParentFile();
        while (parent != null && !parent.equals(dir)) {
            File[] left = parent.listFiles();
            if (left != null && left.length > 0)
                break;
            parent.delete();
            parent = parent.getParentFile();
        }
        return true;
    }

    /**
     * The nearest .gpg-id recipients for an entry (pass(1) walks
     * from the entry's directory up to the store root; the first
     * non-empty .gpg-id wins).  Empty when the store was never
     * `pass init'ed.
     */
    private List<String> gpgIdFor(String name) {
        File d = new File(dir, name).getParentFile();
        while (d != null) {
            File id = new File(d, ".gpg-id");
            if (id.isFile()) {
                List<String> rs = new ArrayList<>();
                try {
                    String text = new String(readAll(
                            new FileInputStream(id)),
                            java.nio.charset.StandardCharsets.UTF_8);
                    for (String line : text.split("\n")) {
                        String r = line.trim();
                        if (!r.isEmpty() && !r.startsWith("#"))
                            rs.add(r);
                    }
                } catch (IOException e) {
                    /* unreadable .gpg-id: no recipients */
                }
                if (!rs.isEmpty())
                    return rs;
            }
            if (d.equals(dir))
                break;
            d = d.getParentFile();
        }
        return new ArrayList<>();
    }

    /**
     * Match entries against a web domain / app package, the same
     * semantics the Elisp side (password-store-android pkg) asserts
     * in tests: an entry matches when any of its uris equals or is
     * a host-suffix of the domain ("example.com" matches
     * "login.example.com"), or is "*", or when it carries no uris at
     * all (a universal entry).  A null domain matches only universal
     * entries.
     */
    public List<Entry> match(String domain) {
        List<Entry> out = new ArrayList<>();
        for (Entry e : list()) {
            if (e.uris.isEmpty()) {
                out.add(e);
                continue;
            }
            if (domain == null)
                continue;
            for (String uri : e.uris) {
                String u = normalize(uri);
                String d = domain.toLowerCase();
                if ("*".equals(u) || d.equals(u) || d.endsWith("." + u)) {
                    out.add(e);
                    break;
                }
            }
        }
        return out;
    }

    /** "https://Example.com/login" -> "example.com". */
    static String normalize(String uri) {
        String u = uri.toLowerCase().trim();
        if (u.startsWith("http://"))
            u = u.substring(7);
        else if (u.startsWith("https://"))
            u = u.substring(8);
        int slash = u.indexOf('/');
        if (slash >= 0)
            u = u.substring(0, slash);
        int colon = u.indexOf(':');
        if (colon >= 0)
            u = u.substring(0, colon);
        return u;
    }
}
