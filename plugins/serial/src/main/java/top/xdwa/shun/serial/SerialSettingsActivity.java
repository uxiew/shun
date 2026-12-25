// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import android.app.Activity;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.hardware.usb.UsbManager;
import android.os.Build;
import android.os.Bundle;
import android.text.InputType;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.RadioButton;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;

import java.util.ArrayList;
import java.util.List;

/**
 * 串口 / USB 插件自己的设置页（R48）：
 * <ul>
 *   <li>在插件进程内枚举受支持的 USB-OTG 串口适配器（CDC-ACM、FTDI、CP210x、CH34x），
 *       并由本插件自己调用 {@link UsbManager#requestPermission} 向系统申请 USB 访问权限（主 App 不拿任何 USB 权限）；
 *   <li>设置波特率、数据位、停止位、校验、流控以及打开时的 DTR/RTS 电平，仅保存在本插件自己的 {@code SharedPreferences} 内。
 * </ul>
 */
public final class SerialSettingsActivity extends Activity {
    private LinearLayout deviceContainer;
    private RadioGroup deviceGroup;
    private TextView deviceEmptyHint;
    private String selectedDeviceKey = "";
    private List<UsbSerialProber.Match> currentMatches = new ArrayList<>();
    private boolean usbReceiverRegistered;

    private final UsbPermissionReceiver.Listener permissionListener =
            (deviceName, granted) ->
                    runOnUiThread(
                            () -> {
                                Toast.makeText(
                                                this,
                                                granted ? "已获得 USB 串口访问权限" : "未授予 USB 串口访问权限",
                                                Toast.LENGTH_SHORT)
                                        .show();
                                refreshDevices();
                            });

    private final BroadcastReceiver hotplugReceiver =
            new BroadcastReceiver() {
                @Override
                public void onReceive(Context context, Intent intent) {
                    refreshDevices();
                }
            };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        SerialConfig initial;
        try {
            initial = SerialProviderService.loadConfig(this);
        } catch (RuntimeException e) {
            initial = SerialConfig.defaults();
        }
        selectedDeviceKey = initial.targetDeviceKey;

        int pad = (int) (20 * getResources().getDisplayMetrics().density);
        int gap = (int) (12 * getResources().getDisplayMetrics().density);

        ScrollView scroll = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(pad, pad, pad, pad);
        scroll.addView(root);

        TextView title = new TextView(this);
        title.setText("串口 / USB（独立 USB-OTG 插件）");
        title.setTextSize(20);
        root.addView(title);

        TextView note = new TextView(this);
        note.setPadding(0, gap / 2, 0, gap);
        note.setText(
                "支持 CDC-ACM、FTDI、CP210x、CH34x 四类 USB-OTG 串口适配器。"
                        + "本插件未申请网络与存储权限；USB 访问权限由本插件直接向系统申请，拔出适配器时会话立即结束。");
        root.addView(note);

        // 1. USB 设备选择与授权区块
        TextView usbSection = sectionTitle("1. 选择 USB-OTG 串口设备并授予权限", gap);
        root.addView(usbSection);

        deviceEmptyHint = new TextView(this);
        root.addView(deviceEmptyHint);

        deviceContainer = new LinearLayout(this);
        deviceContainer.setOrientation(LinearLayout.VERTICAL);
        root.addView(deviceContainer);

        LinearLayout usbButtons = new LinearLayout(this);
        usbButtons.setOrientation(LinearLayout.HORIZONTAL);
        Button refreshButton = new Button(this);
        refreshButton.setText("刷新设备");
        refreshButton.setOnClickListener(v -> refreshDevices());
        usbButtons.addView(refreshButton);

        Button grantButton = new Button(this);
        grantButton.setText("申请所选设备 USB 权限");
        grantButton.setOnClickListener(v -> requestSelectedDevicePermission());
        usbButtons.addView(grantButton);
        root.addView(usbButtons);

        // 2. 波特率
        root.addView(sectionTitle("2. 波特率（300 – 3000000 bps）", gap));
        EditText baudInput = new EditText(this);
        baudInput.setInputType(InputType.TYPE_CLASS_NUMBER);
        baudInput.setSingleLine(true);
        baudInput.setText(Integer.toString(initial.baudRate));
        root.addView(baudInput);

        List<String> presetLabels = new ArrayList<>();
        presetLabels.add("常用波特率快捷填入…");
        for (int preset : SerialConfig.COMMON_BAUD_RATES) {
            presetLabels.add(preset + " bps");
        }
        Spinner baudPresets = new Spinner(this);
        baudPresets.setAdapter(
                new ArrayAdapter<>(
                        this, android.R.layout.simple_spinner_dropdown_item, presetLabels));
        baudPresets.setOnItemSelectedListener(
                new android.widget.AdapterView.OnItemSelectedListener() {
                    @Override
                    public void onItemSelected(
                            android.widget.AdapterView<?> parent,
                            android.view.View view,
                            int position,
                            long id) {
                        if (position > 0) {
                            baudInput.setText(
                                    Integer.toString(SerialConfig.COMMON_BAUD_RATES[position - 1]));
                        }
                    }

                    @Override
                    public void onNothingSelected(android.widget.AdapterView<?> parent) {}
                });
        root.addView(baudPresets);

        // 3. 数据位
        root.addView(sectionTitle("3. 数据位", gap));
        Spinner dataBitsSpinner = new Spinner(this);
        SerialConfig.DataBits[] allDataBits = SerialConfig.DataBits.values();
        String[] dataLabels = new String[allDataBits.length];
        int initialDataIdx = 3;
        for (int i = 0; i < allDataBits.length; i++) {
            dataLabels[i] = allDataBits[i].bits + " 位";
            if (allDataBits[i] == initial.dataBits) initialDataIdx = i;
        }
        dataBitsSpinner.setAdapter(
                new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item, dataLabels));
        dataBitsSpinner.setSelection(initialDataIdx);
        root.addView(dataBitsSpinner);

        // 4. 停止位
        root.addView(sectionTitle("4. 停止位", gap));
        Spinner stopBitsSpinner = new Spinner(this);
        SerialConfig.StopBits[] allStopBits = SerialConfig.StopBits.values();
        String[] stopLabels = new String[allStopBits.length];
        int initialStopIdx = 0;
        for (int i = 0; i < allStopBits.length; i++) {
            stopLabels[i] = allStopBits[i].label + " 位";
            if (allStopBits[i] == initial.stopBits) initialStopIdx = i;
        }
        stopBitsSpinner.setAdapter(
                new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item, stopLabels));
        stopBitsSpinner.setSelection(initialStopIdx);
        root.addView(stopBitsSpinner);

        // 5. 校验位
        root.addView(sectionTitle("5. 校验", gap));
        Spinner paritySpinner = new Spinner(this);
        SerialConfig.Parity[] allParities = SerialConfig.Parity.values();
        String[] parityLabels = new String[allParities.length];
        int initialParityIdx = 0;
        for (int i = 0; i < allParities.length; i++) {
            parityLabels[i] = allParities[i].label;
            if (allParities[i] == initial.parity) initialParityIdx = i;
        }
        paritySpinner.setAdapter(
                new ArrayAdapter<>(
                        this, android.R.layout.simple_spinner_dropdown_item, parityLabels));
        paritySpinner.setSelection(initialParityIdx);
        root.addView(paritySpinner);

        // 6. 流控
        root.addView(sectionTitle("6. 流控", gap));
        Spinner flowSpinner = new Spinner(this);
        SerialConfig.FlowControl[] allFlows = SerialConfig.FlowControl.values();
        String[] flowLabels = new String[allFlows.length];
        int initialFlowIdx = 0;
        for (int i = 0; i < allFlows.length; i++) {
            flowLabels[i] = allFlows[i].label;
            if (allFlows[i] == initial.flowControl) initialFlowIdx = i;
        }
        flowSpinner.setAdapter(
                new ArrayAdapter<>(this, android.R.layout.simple_spinner_dropdown_item, flowLabels));
        flowSpinner.setSelection(initialFlowIdx);
        root.addView(flowSpinner);

        // 7. 控制线与提示开关
        CheckBox dtrBox = new CheckBox(this);
        dtrBox.setText("打开会话时拉高 DTR");
        dtrBox.setChecked(initial.dtrOnOpen);
        root.addView(dtrBox);

        CheckBox rtsBox = new CheckBox(this);
        rtsBox.setText("打开会话时拉高 RTS");
        rtsBox.setChecked(initial.rtsOnOpen);
        root.addView(rtsBox);

        CheckBox bannerBox = new CheckBox(this);
        bannerBox.setText("新开会话时在首行显示芯片与串口参数提示");
        bannerBox.setChecked(initial.showBanner);
        root.addView(bannerBox);

        Button saveButton = new Button(this);
        saveButton.setText("保存串口设置");
        saveButton.setOnClickListener(
                v -> {
                    try {
                        String rawBaud =
                                baudInput.getText() == null
                                        ? ""
                                        : baudInput.getText().toString().trim();
                        int baud = Integer.parseInt(rawBaud);
                        SerialConfig updated =
                                new SerialConfig(
                                        baud,
                                        allDataBits[dataBitsSpinner.getSelectedItemPosition()],
                                        allStopBits[stopBitsSpinner.getSelectedItemPosition()],
                                        allParities[paritySpinner.getSelectedItemPosition()],
                                        allFlows[flowSpinner.getSelectedItemPosition()],
                                        dtrBox.isChecked(),
                                        rtsBox.isChecked(),
                                        bannerBox.isChecked(),
                                        selectedDeviceKey);
                        SerialProviderService.saveConfig(this, updated);
                        Toast.makeText(
                                        this,
                                        "已保存：" + updated.shortSummary(),
                                        Toast.LENGTH_SHORT)
                                .show();
                    } catch (IllegalArgumentException e) {
                        Toast.makeText(this, "参数无效：" + e.getMessage(), Toast.LENGTH_LONG).show();
                    }
                });
        root.addView(saveButton);

        setContentView(scroll);
        refreshDevices();
    }

    @Override
    protected void onStart() {
        super.onStart();
        UsbPermissionReceiver.addListener(permissionListener);
        IntentFilter filter = new IntentFilter();
        filter.addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED);
        filter.addAction(UsbManager.ACTION_USB_DEVICE_DETACHED);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(hotplugReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(hotplugReceiver, filter);
        }
        usbReceiverRegistered = true;
        refreshDevices();
    }

    @Override
    protected void onStop() {
        UsbPermissionReceiver.removeListener(permissionListener);
        if (usbReceiverRegistered) {
            usbReceiverRegistered = false;
            try {
                unregisterReceiver(hotplugReceiver);
            } catch (IllegalArgumentException ignored) {
            }
        }
        super.onStop();
    }

    private TextView sectionTitle(String text, int gap) {
        TextView tv = new TextView(this);
        tv.setPadding(0, gap, 0, gap / 3);
        tv.setText(text);
        tv.setTextSize(15);
        return tv;
    }

    private void refreshDevices() {
        List<UsbDeviceInfo> snapshot = AndroidUsbGateway.snapshotDevices(this);
        currentMatches = UsbSerialProber.probeAll(snapshot);
        deviceContainer.removeAllViews();

        deviceGroup = new RadioGroup(this);
        RadioButton autoBtn = new RadioButton(this);
        autoBtn.setText("自动（仅插 1 个受支持串口适配器时自动选用）");
        autoBtn.setTag("");
        deviceGroup.addView(autoBtn);
        if (selectedDeviceKey.isEmpty()) {
            deviceGroup.check(autoBtn.getId());
        }

        if (currentMatches.isEmpty()) {
            deviceEmptyHint.setText("当前未检测到插入的 USB-OTG 串口适配器。插上转接线后点「刷新设备」。");
        } else {
            deviceEmptyHint.setText("已检测到 " + currentMatches.size() + " 个受支持的 USB 串口适配器：");
            for (UsbSerialProber.Match match : currentMatches) {
                String key = match.device.selectionKey();
                RadioButton btn = new RadioButton(this);
                btn.setText(match.device.displayLabel(match.family));
                btn.setTag(key);
                deviceGroup.addView(btn);
                if (key.equals(selectedDeviceKey)) {
                    deviceGroup.check(btn.getId());
                }
            }
        }

        deviceGroup.setOnCheckedChangeListener(
                (group, checkedId) -> {
                    RadioButton checked = group.findViewById(checkedId);
                    if (checked != null && checked.getTag() instanceof String) {
                        selectedDeviceKey = (String) checked.getTag();
                    }
                });
        deviceContainer.addView(deviceGroup);
    }

    private void requestSelectedDevicePermission() {
        if (currentMatches.isEmpty()) {
            Toast.makeText(this, "请先插入 USB-OTG 串口适配器", Toast.LENGTH_SHORT).show();
            return;
        }
        UsbSerialProber.Match target = null;
        if (selectedDeviceKey.isEmpty()) {
            if (currentMatches.size() == 1) {
                target = currentMatches.get(0);
            } else {
                Toast.makeText(this, "检测到多个适配器，请先点选其中一个再申请权限", Toast.LENGTH_LONG).show();
                return;
            }
        } else {
            for (UsbSerialProber.Match match : currentMatches) {
                if (match.device.selectionKey().equals(selectedDeviceKey)) {
                    target = match;
                    break;
                }
            }
        }
        if (target == null) {
            Toast.makeText(this, "所选设备当前未插在手机上，请刷新后重选", Toast.LENGTH_SHORT).show();
            return;
        }
        if (target.device.hasPermission) {
            Toast.makeText(this, "已拥有该设备的 USB 访问权限", Toast.LENGTH_SHORT).show();
            return;
        }
        AndroidUsbGateway.requestPermission(this, target.device.deviceName);
    }
}
