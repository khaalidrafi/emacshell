package tech.khalidrafi.emacshell.autofill;

/* EmacshellAutofillService -- the Android autofill PROVIDER
 * (feature flag `autofill', Owner orders 2026-11-29/30).
 *
 * OWNER'S PURPOSE: fill and save credentials SYSTEM-WIDE, in OTHER
 * apps (browsers, banking apps, any app), from the standard Unix
 * password store (pass(1)).  The user enables this service under
 * Settings > System > Autofill service, and every app's password
 * fields are served from ~/.password-store -- the SAME store
 * password-store pkgs (MELPA `password-store', built-in
 * auth-source-pass) and the pass(1)/pass-android CLIs use inside
 * Emacshell.  One store, everywhere; no parallel format.
 *
 * Deliberately minimal and hint-driven: the service looks for fields
 * carrying the standard AUTOFILL_HINT_USERNAME / EMAIL_ADDRESS /
 * PASSWORD hints (falling back to inputType heuristics), matches the
 * screen's web domain (or app package) against the entries' uris,
 * and returns one dataset per matching entry.  Saving writes back a
 * standard pass entry (first line password, `login:'/`url:' lines),
 * gpg-encrypted to the .gpg-id recipients -- the pass(1) data model.
 *
 * The component exists only when the app was built with
 * -Pemacs.features=autofill, and the system binds it only on API 26+.
 */

import android.annotation.TargetApi;
import android.app.assist.AssistStructure;
import android.os.CancellationSignal;
import android.service.autofill.AutofillService;
import android.service.autofill.Dataset;
import android.service.autofill.FillCallback;
import android.service.autofill.FillContext;
import android.service.autofill.FillRequest;
import android.service.autofill.FillResponse;
import android.service.autofill.SaveCallback;
import android.service.autofill.SaveInfo;
import android.service.autofill.SaveRequest;
import android.text.InputType;
import android.view.View;
import android.view.autofill.AutofillId;
import android.view.autofill.AutofillValue;
import android.widget.RemoteViews;

import java.util.ArrayList;
import java.util.List;

@TargetApi(26)
public final class EmacshellAutofillService extends AutofillService {

    /* Fields of the current screen that matter to us. */
    private static final class Screen {
        final AutofillId usernameId;
        final AutofillId passwordId;
        final String domain;

        Screen(AutofillId usernameId, AutofillId passwordId, String domain) {
            this.usernameId = usernameId;
            this.passwordId = passwordId;
            this.domain = domain;
        }
    }

    @Override
    public void onFillRequest(FillRequest request,
                              CancellationSignal cancellationSignal,
                              FillCallback callback) {
        List<FillContext> ctxs = request.getFillContexts();
        AssistStructure structure = ctxs.get(ctxs.size() - 1).getStructure();
        Screen screen = scan(structure);

        if (screen == null || screen.passwordId == null) {
            /* Nothing fillable: a password field is the contract for
             * both filling and saving. */
            callback.onSuccess(null);
            return;
        }

        PassStore store = PassStore.open(this);
        if (!store.available()) {
            /* No gpg or no ~/.password-store: nothing to serve.  The
             * password-store-android pkg docs the setup (pass init). */
            callback.onSuccess(null);
            return;
        }
        List<PassStore.Entry> matches = store.match(screen.domain);

        FillResponse.Builder response = new FillResponse.Builder();

        for (PassStore.Entry e : matches) {
            Dataset.Builder b = new Dataset.Builder();
            if (screen.usernameId != null && !e.user.isEmpty())
                b.setValue(screen.usernameId,
                           AutofillValue.forText(e.user),
                           present(e.user + " — " + e.label));
            b.setValue(screen.passwordId,
                       AutofillValue.forText(e.password),
                       present((e.user.isEmpty() ? "" : e.user + " — ")
                               + e.label));
            response.addDataset(b.build());

        }

        /* Offer to SAVE whatever the user ends up typing (also when
         * there was nothing to fill). */
        List<AutofillId> required = new ArrayList<>();
        required.add(screen.passwordId);
        List<AutofillId> optional = new ArrayList<>();
        if (screen.usernameId != null)
            optional.add(screen.usernameId);
        response.setSaveInfo(new SaveInfo.Builder(
                SaveInfo.SAVE_DATA_TYPE_PASSWORD,
                required.toArray(new AutofillId[0]))
                .setOptionalIds(optional.toArray(new AutofillId[0]))
                .build());

        /* Datasets (possibly zero) + the save offer travel together; a
         * FillResponse carrying only SaveInfo is valid, and the save
         * offer must survive even when there was nothing to fill. */
        callback.onSuccess(response.build());
    }

    @Override
    public void onSaveRequest(SaveRequest request, SaveCallback callback) {
        List<FillContext> ctxs = request.getFillContexts();
        AssistStructure structure = ctxs.get(ctxs.size() - 1).getStructure();
        Screen screen = scan(structure);
        if (screen == null || screen.passwordId == null) {
            callback.onSuccess();
            return;
        }

        String user = textValue(structure, screen.usernameId);
        String password = textValue(structure, screen.passwordId);
        if (password == null || password.isEmpty()) {
            callback.onSuccess();
            return;
        }

        String domain = screen.domain != null ? screen.domain : "saved";
        List<String> uris = new ArrayList<>();
        if (screen.domain != null)
            uris.add(screen.domain);

        PassStore store = PassStore.open(this);
        if (!store.available())
            callback.onFailure("no gpg or no password store on this device");
        else if (store.put(entryName(domain, user),
                          user == null ? "" : user,
                          password, uris))
            callback.onSuccess();
        else
            callback.onFailure("could not write the pass entry (no .gpg-id recipients? run pass init)");
    }

    /** Entry name for a save: <domain>/<user> (pass(1) convention). */
    private static String entryName(String domain, String user) {
        String d = domain == null || domain.trim().isEmpty()
                ? "saved" : PassStore.normalize(domain);
        String u = (user == null || user.trim().isEmpty())
                ? "" : "/" + user.trim().replaceAll("[^A-Za-z0-9_.@+-]", "_");
        return d + u;
    }

    /* ------------------------------------------------------------ */

    private RemoteViews present(String text) {
        RemoteViews v = new RemoteViews(getPackageName(),
                                        android.R.layout.simple_list_item_1);
        v.setTextViewText(android.R.id.text1, text);
        return v;
    }

    /**
     * Walk the AssistStructure for the username/password fields and
     * the best domain hint (web domain of any node, else the package
     * of the app being filled -- the request's context package).
     */
    private static Screen scan(AssistStructure structure) {
        int windows = structure.getWindowNodeCount();
        AutofillId username = null, password = null;
        String domain = null;
        for (int w = 0; w < windows; w++) {
            AssistStructure.ViewNode root =
                    structure.getWindowNodeAt(w).getRootViewNode();
            List<AutofillId> users = new ArrayList<>();
            List<AutofillId> passes = new ArrayList<>();
            domain = walkCollect(root, users, passes, domain);
            if (username == null && !users.isEmpty())
                username = users.get(0);
            if (password == null && !passes.isEmpty())
                password = passes.get(0);
        }
        if (username == null && password == null)
            return null;
        return new Screen(username, password, domain);
    }

    /** Recursive classification of one node subtree. */
    private static String walkCollect(AssistStructure.ViewNode node,
                                      List<AutofillId> users,
                                      List<AutofillId> passes,
                                      String domain) {
        if (node == null)
            return domain;
        String web = node.getWebDomain();
        if (web != null && domain == null)
            domain = web;

        AutofillId id = node.getAutofillId();
        if (id != null) {
            String[] hints = node.getAutofillHints();
            boolean isPassword = false, isUser = false;
            if (hints != null) {
                for (String h : hints) {
                    if (h == null)
                        continue;
                    if (h.equals(View.AUTOFILL_HINT_PASSWORD))
                        isPassword = true;
                    else if (h.equals(View.AUTOFILL_HINT_USERNAME)
                             || h.equals(View.AUTOFILL_HINT_EMAIL_ADDRESS))
                        isUser = true;
                }
            }
            if (!isPassword && !isUser) {
                int type = node.getInputType();
                int cls = type & InputType.TYPE_MASK_CLASS;
                int var = type & InputType.TYPE_MASK_VARIATION;
                if (cls == InputType.TYPE_CLASS_TEXT
                        && (var == InputType.TYPE_TEXT_VARIATION_PASSWORD
                            || var == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
                            || var == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD))
                    isPassword = true;
            }
            if (isPassword)
                passes.add(id);
            else if (isUser && users.isEmpty())
                users.add(id);
        }

        for (int i = 0; i < node.getChildCount(); i++)
            domain = walkCollect(node.getChildAt(i), users, passes, domain);
        return domain;
    }

    private static String textValue(AssistStructure structure,
                                    AutofillId id) {
        if (id == null)
            return null;
        int windows = structure.getWindowNodeCount();
        for (int w = 0; w < windows; w++) {
            String v = walkValue(
                    structure.getWindowNodeAt(w).getRootViewNode(), id);
            if (v != null)
                return v;
        }
        return null;
    }

    private static String walkValue(AssistStructure.ViewNode node,
                                    AutofillId id) {
        if (node == null)
            return null;
        if (id.equals(node.getAutofillId())) {
            AutofillValue v = node.getAutofillValue();
            if (v != null && v.isText())
                return v.getTextValue().toString();
            return null;
        }
        for (int i = 0; i < node.getChildCount(); i++) {
            String s = walkValue(node.getChildAt(i), id);
            if (s != null)
                return s;
        }
        return null;
    }
}
