// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.localshell;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.IOException;

/**
 * 本地 Shell 插件自己的设置页（R47）：
 * 设置仅保存在本插件自己的 {@link SharedPreferences} 与私有沙箱目录内，不读取启动 Intent 参数，宿主也看不到。
 */
public final class LocalShellSettingsActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        SharedPreferences prefs = getSharedPreferences(LocalShellProviderService.PREFS, MODE_PRIVATE);

        int pad = (int) (20 * getResources().getDisplayMetrics().density);
        int gap = (int) (12 * getResources().getDisplayMetrics().density);

        ScrollView scroll = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(pad, pad, pad, pad);
        scroll.addView(root);

        TextView title = new TextView(this);
        title.setText("本地 Shell（独立插件沙箱）");
        title.setTextSize(20);
        root.addView(title);

        File homeDir = new File(getFilesDir(), "home");
        TextView note = new TextView(this);
        note.setPadding(0, gap / 2, 0, gap);
        note.setText("本插件运行系统 /system/bin/sh，未申请网络与外部存储权限；文件仅保存在本插件自己的沙箱目录（"
                + homeDir.getPath() + "），下次新开会话生效。");
        root.addView(note);

        CheckBox banner = new CheckBox(this);
        banner.setText("新开会话时显示沙箱路径提示");
        banner.setChecked(prefs.getBoolean(LocalShellProviderService.KEY_SHOW_BANNER, true));
        banner.setOnCheckedChangeListener((view, checked) ->
                prefs.edit().putBoolean(LocalShellProviderService.KEY_SHOW_BANNER, checked).apply());
        root.addView(banner);

        TextView localeLabel = new TextView(this);
        localeLabel.setPadding(0, gap, 0, gap / 3);
        localeLabel.setText("UTF-8 语言环境（LANG）");
        root.addView(localeLabel);

        RadioGroup localeGroup = new RadioGroup(this);
        String currentLocale = LocalShellEnvironment.sanitizeLocale(
                prefs.getString(LocalShellProviderService.KEY_LOCALE, LocalShellEnvironment.DEFAULT_LOCALE));
        for (String candidate : LocalShellEnvironment.ALLOWED_LOCALES) {
            RadioButton radio = new RadioButton(this);
            radio.setText(candidate);
            radio.setTag(candidate);
            localeGroup.addView(radio);
            if (candidate.equals(currentLocale)) {
                localeGroup.check(radio.getId());
            }
        }
        localeGroup.setOnCheckedChangeListener((group, checkedId) -> {
            RadioButton selected = group.findViewById(checkedId);
            if (selected != null && selected.getTag() instanceof String) {
                prefs.edit()
                        .putString(LocalShellProviderService.KEY_LOCALE, (String) selected.getTag())
                        .apply();
            }
        });
        root.addView(localeGroup);

        TextView subdirLabel = new TextView(this);
        subdirLabel.setPadding(0, gap, 0, gap / 3);
        subdirLabel.setText("启动子目录（相对沙箱 home，留空直接在 home 启动）");
        root.addView(subdirLabel);

        EditText subdirInput = new EditText(this);
        subdirInput.setSingleLine(true);
        subdirInput.setHint("例如：scripts");
        subdirInput.setText(prefs.getString(LocalShellProviderService.KEY_SUBDIR, ""));
        root.addView(subdirInput);

        Button saveSubdir = new Button(this);
        saveSubdir.setText("保存启动子目录");
        saveSubdir.setOnClickListener(v -> {
            String raw = subdirInput.getText() == null ? "" : subdirInput.getText().toString().trim();
            try {
                LocalShellEnvironment.prepare(
                        getFilesDir(),
                        getCacheDir(),
                        raw,
                        currentLocale,
                        banner.isChecked());
                prefs.edit().putString(LocalShellProviderService.KEY_SUBDIR, raw).apply();
                Toast.makeText(this, "已保存启动子目录", Toast.LENGTH_SHORT).show();
            } catch (IOException | IllegalArgumentException e) {
                Toast.makeText(this, "目录无效：" + e.getMessage(), Toast.LENGTH_LONG).show();
            }
        });
        root.addView(saveSubdir);

        Button clearSandbox = new Button(this);
        clearSandbox.setText("清空沙箱 home 目录文件…");
        clearSandbox.setOnClickListener(v -> new AlertDialog.Builder(this)
                .setTitle("清空沙箱 home 目录？")
                .setMessage("这会删除本插件私有沙箱 home 下的全部脚本和文件，不影响宿主保险库或手机其他目录。")
                .setNegativeButton("取消", null)
                .setPositiveButton("清空", (dialog, which) -> {
                    try {
                        int count = LocalShellEnvironment.clearHomeContents(getFilesDir());
                        prefs.edit().putString(LocalShellProviderService.KEY_SUBDIR, "").apply();
                        subdirInput.setText("");
                        Toast.makeText(this, "已清理沙箱文件（" + count + " 项）", Toast.LENGTH_SHORT).show();
                    } catch (IOException | IllegalArgumentException e) {
                        Toast.makeText(this, "清理失败：" + e.getMessage(), Toast.LENGTH_LONG).show();
                    }
                })
                .show());
        root.addView(clearSandbox);

        setContentView(scroll);
    }
}
