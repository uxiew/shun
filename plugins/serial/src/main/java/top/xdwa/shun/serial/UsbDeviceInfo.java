// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.Objects;

/**
 * 与 Android 框架解耦的 USB 设备快照（R48）：方便在 JVM 单测里覆盖复合接口、多串口与非串口外设识别。
 */
public final class UsbDeviceInfo {
    /** USB 协议规范定义的接口类别与端点传输常量（不依赖 android.jar stub 实现）。 */
    public static final int USB_CLASS_COMM = 0x02;
    public static final int USB_SUBCLASS_ACM = 0x02;
    public static final int USB_CLASS_CDC_DATA = 0x0A;
    public static final int USB_CLASS_HID = 0x03;
    public static final int USB_CLASS_MASS_STORAGE = 0x08;
    public static final int USB_CLASS_HUB = 0x09;
    public static final int USB_CLASS_VENDOR_SPEC = 0xFF;

    public static final class EndpointInfo {
        public final int address;
        public final boolean directionIn;
        public final boolean bulk;
        public final int maxPacketSize;

        public EndpointInfo(int address, boolean directionIn, boolean bulk, int maxPacketSize) {
            this.address = address;
            this.directionIn = directionIn;
            this.bulk = bulk;
            this.maxPacketSize = Math.max(1, maxPacketSize);
        }
    }

    public static final class InterfaceInfo {
        public final int id;
        public final int interfaceClass;
        public final int interfaceSubclass;
        public final int interfaceProtocol;
        public final List<EndpointInfo> endpoints;

        public InterfaceInfo(
                int id,
                int interfaceClass,
                int interfaceSubclass,
                int interfaceProtocol,
                List<EndpointInfo> endpoints) {
            this.id = id;
            this.interfaceClass = interfaceClass;
            this.interfaceSubclass = interfaceSubclass;
            this.interfaceProtocol = interfaceProtocol;
            this.endpoints = Collections.unmodifiableList(Objects.requireNonNull(endpoints));
        }

        public EndpointInfo firstBulkIn() {
            for (EndpointInfo ep : endpoints) {
                if (ep.bulk && ep.directionIn) return ep;
            }
            return null;
        }

        public EndpointInfo firstBulkOut() {
            for (EndpointInfo ep : endpoints) {
                if (ep.bulk && !ep.directionIn) return ep;
            }
            return null;
        }
    }

    public final String deviceName;
    public final int vendorId;
    public final int productId;
    public final int deviceClass;
    public final int deviceSubclass;
    public final String productName;
    public final String serialNumber;
    public final boolean hasPermission;
    public final List<InterfaceInfo> interfaces;

    public UsbDeviceInfo(
            String deviceName,
            int vendorId,
            int productId,
            int deviceClass,
            int deviceSubclass,
            String productName,
            String serialNumber,
            boolean hasPermission,
            List<InterfaceInfo> interfaces) {
        this.deviceName = Objects.requireNonNull(deviceName, "缺少 deviceName");
        this.vendorId = vendorId & 0xFFFF;
        this.productId = productId & 0xFFFF;
        this.deviceClass = deviceClass;
        this.deviceSubclass = deviceSubclass;
        this.productName = productName == null ? "" : productName.trim();
        this.serialNumber = serialNumber == null ? "" : serialNumber.trim();
        this.hasPermission = hasPermission;
        this.interfaces = Collections.unmodifiableList(Objects.requireNonNull(interfaces));
    }

    public String vidPidHex() {
        return String.format(Locale.ROOT, "%04x:%04x", vendorId, productId);
    }

    /**
     * 用于跨插拔识别目标适配器的稳定键：
     * 已授权且硬件带非空序列号时用 {@code vid:pid#serial}，否则退回本次内核总线路径 {@code vid:pid@deviceName}。
     */
    public String selectionKey() {
        if (!serialNumber.isEmpty()) {
            return vidPidHex() + "#" + serialNumber;
        }
        return vidPidHex() + "@" + deviceName;
    }

    public String displayLabel(UsbSerialProber.UsbChipFamily family) {
        StringBuilder sb = new StringBuilder();
        sb.append(family.displayName).append(" (").append(vidPidHex()).append(")");
        if (!productName.isEmpty()) {
            sb.append(" · ").append(productName);
        }
        sb.append(hasPermission ? " [已获 USB 权限]" : " [未获 USB 权限]");
        return sb.toString();
    }
}
