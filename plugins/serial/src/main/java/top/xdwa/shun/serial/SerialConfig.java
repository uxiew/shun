// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/**
 * 串口线路参数与目标 USB 设备选择配置（R48）。
 *
 * <p>保存在插件自己的 {@code SharedPreferences} 内，宿主不可见也不透传。
 */
public final class SerialConfig {
    public static final int MIN_BAUD_RATE = 300;
    public static final int MAX_BAUD_RATE = 3_000_000;
    public static final int DEFAULT_BAUD_RATE = 115200;

    public static final int[] COMMON_BAUD_RATES = {
        1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600, 1500000
    };

    public static final String KEY_BAUD_RATE = "baud_rate";
    public static final String KEY_DATA_BITS = "data_bits";
    public static final String KEY_STOP_BITS = "stop_bits";
    public static final String KEY_PARITY = "parity";
    public static final String KEY_FLOW_CONTROL = "flow_control";
    public static final String KEY_DTR_ON_OPEN = "dtr_on_open";
    public static final String KEY_RTS_ON_OPEN = "rts_on_open";
    public static final String KEY_SHOW_BANNER = "show_banner";
    public static final String KEY_TARGET_DEVICE = "target_device_key";

    public enum DataBits {
        BITS_5(5),
        BITS_6(6),
        BITS_7(7),
        BITS_8(8);

        public final int bits;

        DataBits(int bits) {
            this.bits = bits;
        }

        public static DataBits fromBits(int bits) {
            for (DataBits candidate : values()) {
                if (candidate.bits == bits) return candidate;
            }
            throw new IllegalArgumentException("不支持的数据位：" + bits + "（仅支持 5 / 6 / 7 / 8）");
        }
    }

    public enum StopBits {
        STOP_1("1", 0),
        STOP_1_5("1.5", 1),
        STOP_2("2", 2);

        public final String label;
        public final int cdcCode;

        StopBits(String label, int cdcCode) {
            this.label = label;
            this.cdcCode = cdcCode;
        }

        public static StopBits parse(String raw) {
            if (raw == null) return STOP_1;
            String trimmed = raw.trim();
            for (StopBits candidate : values()) {
                if (candidate.name().equalsIgnoreCase(trimmed) || candidate.label.equals(trimmed)) {
                    return candidate;
                }
            }
            throw new IllegalArgumentException("不支持的停止位：" + raw + "（仅支持 1 / 1.5 / 2）");
        }
    }

    public enum Parity {
        NONE("无", "N", 0),
        ODD("奇校验 (Odd)", "O", 1),
        EVEN("偶校验 (Even)", "E", 2),
        MARK("Mark", "M", 3),
        SPACE("Space", "S", 4);

        public final String label;
        public final String shortCode;
        public final int cdcCode;

        Parity(String label, String shortCode, int cdcCode) {
            this.label = label;
            this.shortCode = shortCode;
            this.cdcCode = cdcCode;
        }

        public static Parity parse(String raw) {
            if (raw == null || raw.trim().isEmpty()) return NONE;
            String trimmed = raw.trim();
            for (Parity candidate : values()) {
                if (candidate.name().equalsIgnoreCase(trimmed)
                        || candidate.shortCode.equalsIgnoreCase(trimmed)) {
                    return candidate;
                }
            }
            throw new IllegalArgumentException("不支持的校验方式：" + raw);
        }
    }

    public enum FlowControl {
        NONE("无"),
        RTS_CTS("硬件 RTS/CTS"),
        DTR_DSR("硬件 DTR/DSR"),
        XON_XOFF("软件 XON/XOFF");

        public final String label;

        FlowControl(String label) {
            this.label = label;
        }

        public static FlowControl parse(String raw) {
            if (raw == null || raw.trim().isEmpty()) return NONE;
            String trimmed = raw.trim();
            for (FlowControl candidate : values()) {
                if (candidate.name().equalsIgnoreCase(trimmed)) {
                    return candidate;
                }
            }
            throw new IllegalArgumentException("不支持的流控方式：" + raw);
        }
    }

    public final int baudRate;
    public final DataBits dataBits;
    public final StopBits stopBits;
    public final Parity parity;
    public final FlowControl flowControl;
    public final boolean dtrOnOpen;
    public final boolean rtsOnOpen;
    public final boolean showBanner;
    /** 空串表示在仅插入单个受支持适配器时自动选用该设备；多个设备时要求用户在设置页明确指定。 */
    public final String targetDeviceKey;

    public SerialConfig(
            int baudRate,
            DataBits dataBits,
            StopBits stopBits,
            Parity parity,
            FlowControl flowControl,
            boolean dtrOnOpen,
            boolean rtsOnOpen,
            boolean showBanner,
            String targetDeviceKey) {
        if (baudRate < MIN_BAUD_RATE || baudRate > MAX_BAUD_RATE) {
            throw new IllegalArgumentException(
                    "波特率超出允许范围（" + MIN_BAUD_RATE + "–" + MAX_BAUD_RATE + "）：" + baudRate);
        }
        this.baudRate = baudRate;
        this.dataBits = Objects.requireNonNull(dataBits, "缺少数据位");
        this.stopBits = Objects.requireNonNull(stopBits, "缺少停止位");
        this.parity = Objects.requireNonNull(parity, "缺少校验位");
        this.flowControl = Objects.requireNonNull(flowControl, "缺少流控设置");
        if (stopBits == StopBits.STOP_1_5 && dataBits != DataBits.BITS_5) {
            throw new IllegalArgumentException("1.5 停止位按 UART 标准仅允许与 5 位数据位搭配");
        }
        this.dtrOnOpen = dtrOnOpen;
        this.rtsOnOpen = rtsOnOpen;
        this.showBanner = showBanner;
        this.targetDeviceKey = sanitizeTargetKey(targetDeviceKey);
    }

    public static SerialConfig defaults() {
        return new SerialConfig(
                DEFAULT_BAUD_RATE,
                DataBits.BITS_8,
                StopBits.STOP_1,
                Parity.NONE,
                FlowControl.NONE,
                true,
                true,
                true,
                "");
    }

    private static String sanitizeTargetKey(String raw) {
        if (raw == null) return "";
        String trimmed = raw.trim();
        for (int i = 0; i < trimmed.length(); i++) {
            char c = trimmed.charAt(i);
            if (c < 0x20 || c == 0x7f) {
                throw new IllegalArgumentException("目标设备标识含控制字符");
            }
        }
        return trimmed.length() > 256 ? trimmed.substring(0, 256) : trimmed;
    }

    /** 例如 {@code 115200 8N1 · 流控 无}。 */
    public String shortSummary() {
        return baudRate
                + " "
                + dataBits.bits
                + parity.shortCode
                + stopBits.label
                + " · 流控 "
                + flowControl.label;
    }

    public String welcomeBanner(UsbDeviceInfo device, UsbSerialProber.Match match) {
        if (!showBanner) return "";
        return "串口 / USB（"
                + match.family.displayName
                + " · "
                + device.vidPidHex()
                + " · "
                + shortSummary()
                + " · 独立插件直连，无网络权限）\r\n";
    }

    public Map<String, String> toMap() {
        Map<String, String> out = new LinkedHashMap<>();
        out.put(KEY_BAUD_RATE, Integer.toString(baudRate));
        out.put(KEY_DATA_BITS, Integer.toString(dataBits.bits));
        out.put(KEY_STOP_BITS, stopBits.label);
        out.put(KEY_PARITY, parity.name());
        out.put(KEY_FLOW_CONTROL, flowControl.name());
        out.put(KEY_DTR_ON_OPEN, Boolean.toString(dtrOnOpen));
        out.put(KEY_RTS_ON_OPEN, Boolean.toString(rtsOnOpen));
        out.put(KEY_SHOW_BANNER, Boolean.toString(showBanner));
        out.put(KEY_TARGET_DEVICE, targetDeviceKey);
        return out;
    }

    public static SerialConfig fromMap(Map<String, String> raw) {
        if (raw == null || raw.isEmpty()) return defaults();
        int baud = parseIntOrDefault(raw.get(KEY_BAUD_RATE), DEFAULT_BAUD_RATE);
        int data = parseIntOrDefault(raw.get(KEY_DATA_BITS), 8);
        StopBits stop = StopBits.parse(raw.getOrDefault(KEY_STOP_BITS, "1"));
        Parity parity = Parity.parse(raw.getOrDefault(KEY_PARITY, Parity.NONE.name()));
        FlowControl flow =
                FlowControl.parse(raw.getOrDefault(KEY_FLOW_CONTROL, FlowControl.NONE.name()));
        boolean dtr = parseBoolOrDefault(raw.get(KEY_DTR_ON_OPEN), true);
        boolean rts = parseBoolOrDefault(raw.get(KEY_RTS_ON_OPEN), true);
        boolean banner = parseBoolOrDefault(raw.get(KEY_SHOW_BANNER), true);
        String target = raw.getOrDefault(KEY_TARGET_DEVICE, "");
        return new SerialConfig(
                baud, DataBits.fromBits(data), stop, parity, flow, dtr, rts, banner, target);
    }

    private static int parseIntOrDefault(String value, int fallback) {
        if (value == null || value.trim().isEmpty()) return fallback;
        try {
            return Integer.parseInt(value.trim());
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("整数格式无效：" + value);
        }
    }

    private static boolean parseBoolOrDefault(String value, boolean fallback) {
        if (value == null || value.trim().isEmpty()) return fallback;
        return Boolean.parseBoolean(value.trim());
    }
}
