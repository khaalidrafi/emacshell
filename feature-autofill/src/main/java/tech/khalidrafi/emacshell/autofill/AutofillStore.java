package tech.khalidrafi.emacshell.autofill;

/* AutofillStore -- the on-device credential store shared by the
 * autofill service, Emacs and the pass-android CLI.
 *
 * Owner order 2026-11-29: the store is PLAIN PER-ENTRY JSON so that
 * every consumer can read and write it without a bridge:
 *
 *   $HOME/.password-store-android/<label>.json
 *     {"user": "joe", "password": "s3cret", "uris": ["example.com"]}
 *
 * HOME is the app files dir (the Emacs Android port sets HOME to it),
 * so Emacs sees the store as ~/.password-store-android and the
 * emacshell-autofill.el site-lisp package reads exactly these files.
 *
 * A concurrent Emacs/CLI write is a whole-file rename-free overwrite
 * of one entry file; entries are independent so worst case a reader
 * sees the previous version of one entry.  Files are created
 * owner-only (0600) and the directory owner-only (0700).
 */

import android.content.Context;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

public final class AutofillStore {

    public static final String STORE_DIR_NAME = "password-store-android";

    private final File dir;

    private AutofillStore(File dir) {
        this.dir = dir;
    }

    public static AutofillStore open(Context context) {
        File home = context.getFilesDir();
        return new AutofillStore(new File(home, STORE_DIR_NAME));
    }

    /** One credential entry, as stored in JSON. */
    public static final class Entry {
        public final String label;
        public final String user;
        public final String password;
        public final List<String> uris;

        Entry(String label, String user, String password, List<String> uris) {
            this.label = label;
            this.user = user;
            this.password = password;
            this.uris = uris;
        }
    }

    /** The store directory (created owner-only on demand). */
    public File dir() {
        if (!dir.isDirectory() && !dir.mkdirs())
            return null;
        dir.setReadable(false, false);
        dir.setReadable(true, true);
        dir.setWritable(false, false);
        dir.setWritable(true, true);
        dir.setExecutable(false, false);
        dir.setExecutable(true, true);
        return dir;
    }

    /** All entries, sorted by label.  Unreadable files are skipped. */
    public List<Entry> list() {
        List<Entry> out = new ArrayList<>();
        File[] files = dir.listFiles();
        if (files == null)
            return out;
        for (File f : files) {
            Entry e = read(f);
            if (e != null)
                out.add(e);
        }
        out.sort((a, b) -> a.label.compareTo(b.label));
        return out;
    }

    /** Read one entry by label, or null. */
    public Entry get(String label) {
        return read(fileFor(label));
    }

    /** Insert or replace an entry (whole-file, owner-only). */
    public boolean put(String label, String user, String password,
                       List<String> uris) {
        File d = dir();
        if (d == null)
            return false;
        JSONObject o = new JSONObject();
        try {
            o.put("user", user == null ? "" : user);
            o.put("password", password == null ? "" : password);
            JSONArray a = new JSONArray();
            for (String u : uris == null ? new ArrayList<String>() : uris)
                if (u != null && !u.trim().isEmpty())
                    a.put(u.trim());
            o.put("uris", a);
        } catch (JSONException e) {
            return false;
        }
        File tmp = new File(d, "." + safeName(label) + ".tmp");
        File dst = fileFor(label);
        try (FileOutputStream os = new FileOutputStream(tmp)) {
            os.write(o.toString().getBytes(StandardCharsets.UTF_8));
            os.flush();
            tmp.setReadable(false, false);
            tmp.setReadable(true, true);
            tmp.setWritable(true, true);
            if (!tmp.renameTo(dst)) {
                tmp.delete();
                return false;
            }
            return true;
        } catch (IOException e) {
            tmp.delete();
            return false;
        }
    }

    /** Delete an entry; true when it existed and was removed. */
    public boolean delete(String label) {
        File f = fileFor(label);
        return f.isFile() && f.delete();
    }

    /**
     * Match entries against a web domain / app package.  An entry
     * matches when any of its uris equals or is a suffix of the
     * domain (host-wise: "example.com" matches
     * "login.example.com"), or when it has no uris (a universal
     * entry).  A null domain matches only universal entries.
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
                String u = uri.toLowerCase();
                String d = domain.toLowerCase();
                /* Accept bare hosts, scheme+host and wildcards. */
                u = u.replaceFirst("^https?://", "").replaceFirst("/.*$", "");
                if (d.equals(u) || d.endsWith("." + u) || u.equals("*")) {
                    out.add(e);
                    break;
                }
            }
        }
        return out;
    }

    /* ------------------------------------------------------------ */

    private File fileFor(String label) {
        return new File(dir, safeName(label) + ".json");
    }

    private static String safeName(String label) {
        StringBuilder b = new StringBuilder();
        for (char c : label.toCharArray()) {
            if (Character.isLetterOrDigit(c) || c == '-' || c == '_'
                    || c == '.' || c == '@')
                b.append(c);
            else
                b.append('_');
        }
        if (b.length() == 0)
            b.append("entry");
        return b.toString();
    }

    private static Entry read(File f) {
        if (f == null || !f.isFile())
            return null;
        String name = f.getName();
        if (!name.endsWith(".json"))
            return null;
        try {
            /* FileInputStream, NOT java.nio.file.Files: the latter is
             * API 26+ and this module compiles at the app floor (24)
             * -- the repo already shipped that bug once (v0.1.5,
             * TermuxInstaller on API 24/25). */
            java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
            try (java.io.FileInputStream in = new java.io.FileInputStream(f)) {
                byte[] buf = new byte[4096];
                int n;
                while ((n = in.read(buf)) > 0)
                    bos.write(buf, 0, n);
            }
            JSONObject o = new JSONObject(new String(bos.toByteArray(),
                    StandardCharsets.UTF_8));
            String label = name.substring(0, name.length() - 5);
            JSONArray a = o.optJSONArray("uris");
            List<String> uris = new ArrayList<>();
            if (a != null)
                for (int i = 0; i < a.length(); i++)
                    uris.add(a.getString(i));
            return new Entry(label,
                    o.optString("user", ""),
                    o.optString("password", ""),
                    uris);
        } catch (IOException | JSONException e) {
            return null;
        }
    }
}
