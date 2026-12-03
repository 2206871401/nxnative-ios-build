package org.nxnative.botwkeygen;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.Color;
import android.graphics.Typeface;
import android.os.Bundle;
import android.text.InputType;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import org.json.JSONArray;
import org.json.JSONObject;

import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

/** BotW 授权码（Android 版）：粘机器码 → 出授权码 → 自动复制。界面全代码构建，无 XML 布局。 */
public class MainActivity extends Activity {

    private static final String PREF = "botw.keygen.history.v1";
    private static final int BG = 0xFF0E1113;
    private static final int PANEL = 0xFF171B1F;
    private static final int FG = 0xFFE6EDF3;
    private static final int MUTED = 0xFF8B949E;
    private static final int ACCENT = 0xFF3FB950;
    private static final int DANGER = 0xFFF85149;

    private EditText codeInput;
    private TextView tokenView;
    private TextView statusView;
    private LinearLayout historyBox;
    private String keyProblem = "";

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        buildUi();
        checkKey();
    }

    private void buildUi() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(BG);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(18), dp(22), dp(18), dp(28));
        scroll.addView(root);

        TextView title = new TextView(this);
        title.setText("BotW 授权码");
        title.setTextColor(FG);
        title.setTextSize(24);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        root.addView(title);

        root.addView(hint("把买家外壳里显示的机器码粘进来，点生成，授权码会自动复制。", 12, MUTED, 6));

        codeInput = new EditText(this);
        codeInput.setHint("XXXX-XXXX-XXXX-XXXX");
        codeInput.setHintTextColor(MUTED);
        codeInput.setTextColor(FG);
        codeInput.setTypeface(Typeface.MONOSPACE);
        codeInput.setTextSize(18);
        codeInput.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS);
        codeInput.setSingleLine(true);
        codeInput.setBackgroundColor(PANEL);
        codeInput.setPadding(dp(12), dp(10), dp(12), dp(10));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(4);
        root.addView(codeInput, lp);

        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(10);
        root.addView(row, lp);

        Button paste = button("从剪贴板粘贴", false);
        paste.setOnClickListener(v -> {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            ClipData clip = cm == null ? null : cm.getPrimaryClip();
            if (clip != null && clip.getItemCount() > 0) {
                CharSequence s = clip.getItemAt(0).coerceToText(this);
                if (s != null) {
                    codeInput.setText(s.toString());
                }
            }
        });
        row.addView(paste, weight());

        Button clear = button("清空", false);
        clear.setOnClickListener(v -> {
            codeInput.setText("");
            tokenView.setText("");
            statusView.setText("");
        });
        row.addView(clear, weight());

        Button gen = button("生成并复制授权码", true);
        gen.setTextColor(Color.BLACK);
        lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(14);
        root.addView(gen, lp);
        gen.setOnClickListener(v -> generate());

        tokenView = hint("", 12, FG, 14);
        tokenView.setTypeface(Typeface.MONOSPACE);
        tokenView.setTextIsSelectable(true);
        root.addView(tokenView);

        Button recopy = button("再复制一次", false);
        recopy.setOnClickListener(v -> {
            String t = tokenView.getText().toString();
            if (!t.isEmpty()) {
                copy(t);
                toast("已复制");
            }
        });
        lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(8);
        root.addView(recopy, lp);

        statusView = hint("", 13, MUTED, 10);
        root.addView(statusView);

        root.addView(hint("最近生成（点一下重新复制）", 13, MUTED, 20));
        historyBox = new LinearLayout(this);
        historyBox.setOrientation(LinearLayout.VERTICAL);
        root.addView(historyBox);

        Button wipe = button("清空记录", false);
        lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(10);
        root.addView(wipe, lp);
        wipe.setOnClickListener(v -> {
            getSharedPreferences(PREF, MODE_PRIVATE).edit().clear().apply();
            refreshHistory();
        });

        root.addView(hint("私钥公钥指纹（自检用）", 13, MUTED, 22));
        TextView pubView = hint("—", 11, FG, 6);
        pubView.setTypeface(Typeface.MONOSPACE);
        pubView.setTextIsSelectable(true);
        root.addView(pubView);

        root.addView(hint("本机安装包内含签发私钥（XOR 掩码）。只装在自己的设备上，别把这个 APK 发给买家。", 11, MUTED, 12));

        pubViewRef = pubView;
        setContentView(scroll);
        refreshHistory();
    }

    private TextView pubViewRef;

    private void checkKey() {
        try {
            String pub = KeyStore.publicKeyHex();
            pubViewRef.setText(pub);
            if (!pub.equals(EmbeddedKey.EXPECTED_PUBLIC_HEX)) {
                keyProblem = "公钥与预期不一致，请检查掩码：" + pub;
                statusView.setTextColor(DANGER);
                statusView.setText(keyProblem);
            }
        } catch (RuntimeException e) {
            keyProblem = e.getMessage();
            pubViewRef.setText("—");
            statusView.setTextColor(DANGER);
            statusView.setText(keyProblem);
        }
    }

    private void generate() {
        if (!keyProblem.isEmpty()) {
            return;
        }
        String code = KeyStore.normalize(codeInput.getText().toString());
        if (code.isEmpty()) {
            flash("请先输入机器码", true);
            return;
        }
        try {
            String token = KeyStore.issue(code);
            if (!KeyStore.verify(code, token)) {
                flash("自校验失败，请检查内置私钥", true);
                return;
            }
            codeInput.setText(code);
            tokenView.setText(token);
            copy(token);
            flash("✅ 自校验通过，已复制到剪贴板", false);
            saveHistory(code, token);
            refreshHistory();
        } catch (RuntimeException e) {
            flash("签名失败：" + e.getMessage(), true);
        }
    }

    private void flash(String msg, boolean error) {
        statusView.setTextColor(error ? DANGER : ACCENT);
        statusView.setText(msg);
    }

    private void copy(String text) {
        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm != null) {
            cm.setPrimaryClip(ClipData.newPlainText("授权码", text));
        }
    }

    private void toast(String msg) {
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show();
    }

    // ------------------------------------------------------------ 历史记录

    private void saveHistory(String code, String token) {
        try {
            JSONArray arr = new JSONArray(
                    getSharedPreferences(PREF, MODE_PRIVATE).getString("items", "[]"));
            JSONArray out = new JSONArray();
            JSONObject rec = new JSONObject();
            rec.put("code", code);
            rec.put("token", token);
            rec.put("at", new SimpleDateFormat("MM-dd HH:mm", Locale.US).format(new Date()));
            out.put(rec);
            for (int i = 0; i < arr.length() && i < 29; i++) {
                out.put(arr.getJSONObject(i));
            }
            getSharedPreferences(PREF, MODE_PRIVATE).edit().putString("items", out.toString()).apply();
        } catch (Exception ignored) {
            // 记录失败不影响发码
        }
    }

    private void refreshHistory() {
        historyBox.removeAllViews();
        JSONArray arr;
        try {
            arr = new JSONArray(getSharedPreferences(PREF, MODE_PRIVATE).getString("items", "[]"));
        } catch (Exception e) {
            arr = new JSONArray();
        }
        if (arr.length() == 0) {
            historyBox.addView(hint("（暂无）", 12, MUTED, 4));
            return;
        }
        for (int i = 0; i < arr.length(); i++) {
            try {
                JSONObject rec = arr.getJSONObject(i);
                String code = rec.getString("code");
                String token = rec.getString("token");
                String at = rec.optString("at", "");

                LinearLayout item = new LinearLayout(this);
                item.setOrientation(LinearLayout.VERTICAL);
                item.setBackgroundColor(PANEL);
                item.setPadding(dp(12), dp(10), dp(12), dp(10));
                LinearLayout.LayoutParams ilp = new LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
                ilp.topMargin = dp(6);
                historyBox.addView(item, ilp);

                TextView head = hint(code + "   " + at, 12, FG, 0);
                head.setTypeface(Typeface.MONOSPACE);
                item.addView(head);

                TextView tk = hint(token, 10, MUTED, 2);
                tk.setTypeface(Typeface.MONOSPACE);
                item.addView(tk);

                item.setOnClickListener(v -> {
                    copy(token);
                    flash("已复制 " + code, false);
                });
            } catch (Exception ignored) {
                // 单条损坏就跳过
            }
        }
    }

    // ------------------------------------------------------------ 小工具

    private TextView hint(String text, int sp, int color, int topMargin) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(topMargin);
        t.setLayoutParams(lp);
        return t;
    }

    private Button button(String label, boolean accent) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        b.setTextColor(accent ? Color.BLACK : FG);
        b.setBackgroundColor(accent ? ACCENT : PANEL);
        b.setGravity(Gravity.CENTER);
        b.setPadding(dp(12), dp(6), dp(12), dp(6));
        return b;
    }

    private LinearLayout.LayoutParams weight() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0,
                LinearLayout.LayoutParams.WRAP_CONTENT, 1f);
        lp.rightMargin = dp(4);
        return lp;
    }

    private int dp(int v) {
        return Math.round(getResources().getDisplayMetrics().density * v);
    }

    @Override
    public void onBackPressed() {
        super.onBackPressed();
    }

    @SuppressWarnings("unused")
    private void noop(View v) {
    }
}
