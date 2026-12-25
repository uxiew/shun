// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.util.ArrayList;
import java.util.List;
import java.util.Objects;

/**
 * USB-OTG 串口适配器识别器与目标设备选择器（R48）。
 *
 * <p>严格只识别四类串口协议/芯片族：CDC-ACM、FTDI、CP210x、CH34x；
 * HID（如 FIDO2 安全密钥、键盘）、大容量存储、USB Hub 等非串口外设一律跳过，绝不碰其他 USB 设备。
 */
public final class UsbSerialProber {
    public static final int VID_FTDI = 0x0403;
    public static final int VID_SILABS = 0x10C4;
    public static final int VID_QINHENG = 0x1A86;

    public enum UsbChipFamily {
        CDC_ACM("CDC-ACM"),
        FTDI("FTDI"),
        CP210X("CP210x"),
        CH34X("CH34x");

        public final String displayName;

        UsbChipFamily(String displayName) {
            this.displayName = displayName;
        }
    }

    public static final class Match {
        public final UsbDeviceInfo device;
        public final UsbChipFamily family;
        public final int controlInterfaceId;
        public final int dataInterfaceId;
        public final int ftdiChannelIndex;
        public final UsbDeviceInfo.EndpointInfo bulkIn;
        public final UsbDeviceInfo.EndpointInfo bulkOut;

        public Match(
                UsbDeviceInfo device,
                UsbChipFamily family,
                int controlInterfaceId,
                int dataInterfaceId,
                int ftdiChannelIndex,
                UsbDeviceInfo.EndpointInfo bulkIn,
                UsbDeviceInfo.EndpointInfo bulkOut) {
            this.device = Objects.requireNonNull(device);
            this.family = Objects.requireNonNull(family);
            this.controlInterfaceId = controlInterfaceId;
            this.dataInterfaceId = dataInterfaceId;
            this.ftdiChannelIndex = ftdiChannelIndex;
            this.bulkIn = Objects.requireNonNull(bulkIn);
            this.bulkOut = Objects.requireNonNull(bulkOut);
        }
    }

    private UsbSerialProber() {}

    /** 识别单个 USB 设备；非受支持串口设备返回 {@code null}。 */
    public static Match probe(UsbDeviceInfo device) {
        if (device == null || device.interfaces.isEmpty()) return null;
        if (device.deviceClass == UsbDeviceInfo.USB_CLASS_HID
                || device.deviceClass == UsbDeviceInfo.USB_CLASS_MASS_STORAGE
                || device.deviceClass == UsbDeviceInfo.USB_CLASS_HUB) {
            return null;
        }

        // 1. 先查标准 CDC-ACM（含复合设备，以及走 CDC-ACM 的 CH9102/CH343 0x1A86:0x55D4、ESP32-S3、STM32、RP2040）。
        Match cdc = probeCdcAcm(device);
        if (cdc != null) return cdc;

        // 2. FTDI 厂商协议（0x0403）。
        if (device.vendorId == VID_FTDI && isFtdiProduct(device.productId)) {
            return probeVendorBulk(device, UsbChipFamily.FTDI, true);
        }

        // 3. Silicon Labs CP210x（0x10C4）。
        if (device.vendorId == VID_SILABS && isCp210xProduct(device.productId)) {
            return probeVendorBulk(device, UsbChipFamily.CP210X, false);
        }

        // 4. WinChipHead / 沁恒 CH340 / CH341A（0x1A86）。
        if (device.vendorId == VID_QINHENG && isCh34xVendorProduct(device.productId)) {
            return probeVendorBulk(device, UsbChipFamily.CH34X, false);
        }

        return null;
    }

    public static List<Match> probeAll(List<UsbDeviceInfo> devices) {
        List<Match> matches = new ArrayList<>();
        if (devices == null) return matches;
        for (UsbDeviceInfo device : devices) {
            Match match = probe(device);
            if (match != null) {
                matches.add(match);
            }
        }
        return matches;
    }

    /**
     * 按配置选定要打开的串口适配器，并校验本插件已拿到该设备的系统 USB 权限。
     *
     * @throws IllegalStateException 无适配器、存在多个适配器但未选定、选定设备未插上或未获系统 USB 授权
     */
    public static Match selectAuthorizedTarget(List<UsbDeviceInfo> devices, String targetKey) {
        List<Match> matches = probeAll(devices);
        if (matches.isEmpty()) {
            throw new IllegalStateException(
                    "未检测到受支持的 USB-OTG 串口适配器（支持 CDC-ACM、FTDI、CP210x、CH34x）");
        }

        String wanted = targetKey == null ? "" : targetKey.trim();
        Match chosen = null;
        if (wanted.isEmpty()) {
            if (matches.size() > 1) {
                throw new IllegalStateException(
                        "检测到 "
                                + matches.size()
                                + " 个 USB 串口适配器，请先在「串口 / USB 设置」里明确选择要连接的那一个");
            }
            chosen = matches.get(0);
        } else {
            for (Match candidate : matches) {
                if (candidate.device.selectionKey().equals(wanted)
                        || candidate.device.deviceName.equals(wanted)) {
                    chosen = candidate;
                    break;
                }
            }
            if (chosen == null) {
                // 若配置里记录的是旧总线号（例如 0403:6001@/dev/bus/usb/001/002），重新插拔后总线号变了，
                // 仅当当前恰好只有一个同 VID:PID 设备在线时才匹配它，否则提示去设置页重新确认。
                String vidPidPrefix = extractVidPidPrefix(wanted);
                if (!vidPidPrefix.isEmpty()) {
                    List<Match> sameVidPid = new ArrayList<>();
                    for (Match candidate : matches) {
                        if (candidate.device.vidPidHex().equalsIgnoreCase(vidPidPrefix)) {
                            sameVidPid.add(candidate);
                        }
                    }
                    if (sameVidPid.size() == 1) {
                        chosen = sameVidPid.get(0);
                    }
                }
            }
            if (chosen == null) {
                throw new IllegalStateException(
                        "未找到设置里选定的 USB 串口适配器（"
                                + wanted
                                + "），请确认已插好或到「串口 / USB 设置」重新选择");
            }
        }

        if (!chosen.device.hasPermission) {
            throw new IllegalStateException(
                    "插件尚未获得 USB 设备 "
                            + chosen.device.vidPidHex()
                            + " 的系统访问权限：请先打开「串口 / USB 设置」点「申请 USB 权限」");
        }
        return chosen;
    }

    public static UsbSerialDriver createDriver(Match match, UsbTransport transport) {
        Objects.requireNonNull(match, "缺少设备匹配结果");
        Objects.requireNonNull(transport, "缺少 USB 传输通道");
        switch (match.family) {
            case CDC_ACM:
                return new CdcAcmSerialDriver(match, transport);
            case FTDI:
                return new FtdiSerialDriver(match, transport);
            case CP210X:
                return new Cp210xSerialDriver(match, transport);
            case CH34X:
                return new Ch34xSerialDriver(match, transport);
            default:
                throw new IllegalArgumentException("未知芯片类型：" + match.family);
        }
    }

    private static Match probeCdcAcm(UsbDeviceInfo device) {
        UsbDeviceInfo.InterfaceInfo controlIface = null;
        UsbDeviceInfo.InterfaceInfo dataIface = null;
        for (UsbDeviceInfo.InterfaceInfo iface : device.interfaces) {
            if (iface.interfaceClass == UsbDeviceInfo.USB_CLASS_COMM
                    && iface.interfaceSubclass == UsbDeviceInfo.USB_SUBCLASS_ACM) {
                if (controlIface == null) controlIface = iface;
                if (iface.firstBulkIn() != null && iface.firstBulkOut() != null) {
                    return new Match(
                            device,
                            UsbChipFamily.CDC_ACM,
                            iface.id,
                            iface.id,
                            0,
                            iface.firstBulkIn(),
                            iface.firstBulkOut());
                }
            } else if (iface.interfaceClass == UsbDeviceInfo.USB_CLASS_CDC_DATA) {
                if (dataIface == null
                        && iface.firstBulkIn() != null
                        && iface.firstBulkOut() != null) {
                    dataIface = iface;
                }
            }
        }
        if (controlIface != null && dataIface != null) {
            return new Match(
                    device,
                    UsbChipFamily.CDC_ACM,
                    controlIface.id,
                    dataIface.id,
                    0,
                    dataIface.firstBulkIn(),
                    dataIface.firstBulkOut());
        }
        return null;
    }

    private static Match probeVendorBulk(
            UsbDeviceInfo device, UsbChipFamily family, boolean ftdiOneBasedChannel) {
        for (int idx = 0; idx < device.interfaces.size(); idx++) {
            UsbDeviceInfo.InterfaceInfo iface = device.interfaces.get(idx);
            if (iface.interfaceClass != UsbDeviceInfo.USB_CLASS_VENDOR_SPEC
                    && iface.interfaceClass != 0x00) {
                continue;
            }
            UsbDeviceInfo.EndpointInfo in = iface.firstBulkIn();
            UsbDeviceInfo.EndpointInfo out = iface.firstBulkOut();
            if (in != null && out != null) {
                int channel = ftdiOneBasedChannel ? (idx + 1) : 0;
                return new Match(device, family, iface.id, iface.id, channel, in, out);
            }
        }
        return null;
    }

    private static boolean isFtdiProduct(int pid) {
        return pid == 0x6001 || pid == 0x6010 || pid == 0x6011 || pid == 0x6014 || pid == 0x6015;
    }

    private static boolean isCp210xProduct(int pid) {
        return pid == 0xEA60 || pid == 0xEA70 || pid == 0xEA71;
    }

    private static boolean isCh34xVendorProduct(int pid) {
        return pid == 0x7523 || pid == 0x5523 || pid == 0x55D4;
    }

    private static String extractVidPidPrefix(String key) {
        int sep = key.indexOf('#');
        if (sep < 0) sep = key.indexOf('@');
        String head = sep >= 0 ? key.substring(0, sep) : key;
        return head.matches("^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$") ? head : "";
    }
}
