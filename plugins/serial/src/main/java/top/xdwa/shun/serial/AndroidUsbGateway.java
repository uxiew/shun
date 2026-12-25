// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.hardware.usb.UsbConstants;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbDeviceConnection;
import android.hardware.usb.UsbEndpoint;
import android.hardware.usb.UsbInterface;
import android.hardware.usb.UsbManager;
import android.os.Build;
import android.os.SystemClock;

import java.io.IOException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Android {@link UsbManager} 适配层（R48）：所有 USB 设备枚举、权限申请与连接打开均在插件进程内完成。
 */
final class AndroidUsbGateway {
    private AndroidUsbGateway() {}

    static List<UsbDeviceInfo> snapshotDevices(Context context) {
        UsbManager manager = (UsbManager) context.getSystemService(Context.USB_SERVICE);
        if (manager == null) return Collections.emptyList();
        Map<String, UsbDevice> rawMap = manager.getDeviceList();
        if (rawMap == null || rawMap.isEmpty()) return Collections.emptyList();

        List<UsbDeviceInfo> out = new ArrayList<>(rawMap.size());
        for (UsbDevice device : rawMap.values()) {
            out.add(toDeviceInfo(manager, device));
        }
        out.sort(Comparator.comparing(d -> d.deviceName));
        return out;
    }

    static boolean requestPermission(Context context, String deviceName) {
        UsbManager manager = (UsbManager) context.getSystemService(Context.USB_SERVICE);
        if (manager == null || deviceName == null) return false;
        UsbDevice target = manager.getDeviceList().get(deviceName);
        if (target == null) return false;
        if (manager.hasPermission(target)) return true;

        Intent intent = new Intent(context, UsbPermissionReceiver.class);
        intent.setAction(UsbPermissionReceiver.ACTION_USB_PERMISSION);
        int flags = PendingIntent.FLAG_UPDATE_CURRENT;
        if (Build.VERSION.SDK_INT >= 31) {
            flags |= PendingIntent.FLAG_MUTABLE;
        }
        PendingIntent pending =
                PendingIntent.getBroadcast(context, target.getDeviceId(), intent, flags);
        manager.requestPermission(target, pending);
        return true;
    }

    static UsbTransport openTransport(Context context, String deviceName) throws IOException {
        UsbManager manager = (UsbManager) context.getSystemService(Context.USB_SERVICE);
        if (manager == null) {
            throw new IOException("当前设备不支持 Android USB 主机服务（UsbManager 不可用）");
        }
        UsbDevice device = manager.getDeviceList().get(deviceName);
        if (device == null) {
            throw new UsbDisconnectedException("USB 串口适配器已拔出：" + deviceName);
        }
        if (!manager.hasPermission(device)) {
            throw new IOException("尚未获得该 USB 串口设备的访问权限");
        }
        UsbDeviceConnection connection = manager.openDevice(device);
        if (connection == null) {
            throw new IOException("系统拒绝打开 USB 设备连接：" + deviceName);
        }
        return new AndroidUsbTransport(manager, device, connection);
    }

    private static UsbDeviceInfo toDeviceInfo(UsbManager manager, UsbDevice device) {
        boolean permitted = manager.hasPermission(device);
        String productName = "";
        String serialNumber = "";
        try {
            String p = device.getProductName();
            if (p != null) productName = p;
        } catch (SecurityException ignored) {
        }
        if (permitted) {
            try {
                String s = device.getSerialNumber();
                if (s != null) serialNumber = s;
            } catch (SecurityException ignored) {
                // Android 10+ 未授权前读序列号抛 SecurityException，已按 permitted 门控并兜底
            }
        }

        int ifaceCount = device.getInterfaceCount();
        List<UsbDeviceInfo.InterfaceInfo> interfaces = new ArrayList<>(ifaceCount);
        for (int i = 0; i < ifaceCount; i++) {
            UsbInterface iface = device.getInterface(i);
            int epCount = iface.getEndpointCount();
            List<UsbDeviceInfo.EndpointInfo> endpoints = new ArrayList<>(epCount);
            for (int j = 0; j < epCount; j++) {
                UsbEndpoint ep = iface.getEndpoint(j);
                boolean isBulk = ep.getType() == UsbConstants.USB_ENDPOINT_XFER_BULK;
                boolean isIn = ep.getDirection() == UsbConstants.USB_DIR_IN;
                endpoints.add(
                        new UsbDeviceInfo.EndpointInfo(
                                ep.getAddress(), isIn, isBulk, ep.getMaxPacketSize()));
            }
            interfaces.add(
                    new UsbDeviceInfo.InterfaceInfo(
                            iface.getId(),
                            iface.getInterfaceClass(),
                            iface.getInterfaceSubclass(),
                            iface.getInterfaceProtocol(),
                            endpoints));
        }

        return new UsbDeviceInfo(
                device.getDeviceName(),
                device.getVendorId(),
                device.getProductId(),
                device.getDeviceClass(),
                device.getDeviceSubclass(),
                productName,
                serialNumber,
                permitted,
                interfaces);
    }

    private static final class AndroidUsbTransport implements UsbTransport {
        /** 连续极快返回 -1（如 ENODEV）达到阈值时复核设备在线状态，避免拔线瞬间在广播到达前空转。 */
        private static final int FAST_FAILURE_STREAK_LIMIT = 6;

        private final UsbManager manager;
        private final UsbDevice device;
        private final UsbDeviceConnection connection;
        private final Map<Integer, UsbInterface> interfacesById = new HashMap<>();
        private final Map<Integer, UsbEndpoint> endpointsByAddress = new HashMap<>();
        private int fastReadFailureStreak;

        AndroidUsbTransport(UsbManager manager, UsbDevice device, UsbDeviceConnection connection) {
            this.manager = manager;
            this.device = device;
            this.connection = connection;
            for (int i = 0; i < device.getInterfaceCount(); i++) {
                UsbInterface iface = device.getInterface(i);
                interfacesById.put(iface.getId(), iface);
                for (int j = 0; j < iface.getEndpointCount(); j++) {
                    UsbEndpoint ep = iface.getEndpoint(j);
                    endpointsByAddress.put(ep.getAddress(), ep);
                }
            }
        }

        @Override
        public void claimInterface(int interfaceId) throws IOException {
            UsbInterface iface = interfacesById.get(interfaceId);
            if (iface == null) {
                throw new IOException("找不到 USB 接口 #" + interfaceId);
            }
            if (!connection.claimInterface(iface, true)) {
                throw new IOException("无法独占认领 USB 接口 #" + interfaceId);
            }
        }

        @Override
        public void releaseInterface(int interfaceId) {
            UsbInterface iface = interfacesById.get(interfaceId);
            if (iface != null) {
                try {
                    connection.releaseInterface(iface);
                } catch (RuntimeException ignored) {
                }
            }
        }

        @Override
        public int controlTransfer(
                int requestType,
                int request,
                int value,
                int index,
                byte[] buffer,
                int length,
                int timeoutMs)
                throws IOException {
            ensureStillAttached();
            int rc =
                    connection.controlTransfer(
                            requestType, request, value, index, buffer, length, timeoutMs);
            if (rc < 0) {
                ensureStillAttached();
            }
            return rc;
        }

        @Override
        public int bulkRead(int endpointAddress, byte[] buffer, int length, int timeoutMs)
                throws IOException {
            UsbEndpoint endpoint = endpointsByAddress.get(endpointAddress);
            if (endpoint == null) {
                throw new IOException("找不到 USB 输入端点 0x" + Integer.toHexString(endpointAddress));
            }
            long startedAt = SystemClock.elapsedRealtime();
            int rc = connection.bulkTransfer(endpoint, buffer, length, timeoutMs);
            if (rc > 0) {
                fastReadFailureStreak = 0;
                return rc;
            }
            if (rc == 0) {
                fastReadFailureStreak = 0;
                return 0;
            }
            // Android UsbDeviceConnection.bulkTransfer 在空闲超时和拔线 ENODEV 时都返回 -1：
            // 先核对设备是否仍在系统总线上且权限仍有效；若短于超时阈值瞬间返回 -1，做退避防空转。
            ensureStillAttached();
            long elapsed = SystemClock.elapsedRealtime() - startedAt;
            if (timeoutMs >= 80 && elapsed < timeoutMs / 4) {
                fastReadFailureStreak++;
                if (fastReadFailureStreak >= FAST_FAILURE_STREAK_LIMIT) {
                    SystemClock.sleep(15);
                    ensureStillAttached();
                    throw new UsbDisconnectedException("USB 批量端点已失效，串口适配器可能已断开");
                }
            } else {
                fastReadFailureStreak = 0;
            }
            return 0;
        }

        @Override
        public void bulkWrite(
                int endpointAddress, byte[] buffer, int offset, int length, int timeoutMs)
                throws IOException {
            if (length <= 0) return;
            UsbEndpoint endpoint = endpointsByAddress.get(endpointAddress);
            if (endpoint == null) {
                throw new IOException("找不到 USB 输出端点 0x" + Integer.toHexString(endpointAddress));
            }
            ensureStillAttached();
            int remaining = length;
            int cursor = offset;
            while (remaining > 0) {
                int chunkLen = Math.min(remaining, 4096);
                byte[] slice;
                int rc;
                if (cursor == 0 && chunkLen == buffer.length) {
                    rc = connection.bulkTransfer(endpoint, buffer, chunkLen, timeoutMs);
                } else {
                    slice = new byte[chunkLen];
                    System.arraycopy(buffer, cursor, slice, 0, chunkLen);
                    rc = connection.bulkTransfer(endpoint, slice, chunkLen, timeoutMs);
                }
                if (rc <= 0) {
                    ensureStillAttached();
                    throw new IOException("USB 串口写入超时或对端硬件流控未就绪");
                }
                cursor += rc;
                remaining -= rc;
            }
        }

        private void ensureStillAttached() throws UsbDisconnectedException {
            UsbDevice current = manager.getDeviceList().get(device.getDeviceName());
            if (current == null || current.getDeviceId() != device.getDeviceId()) {
                throw new UsbDisconnectedException("USB 串口适配器已拔出");
            }
            if (!manager.hasPermission(current)) {
                throw new UsbDisconnectedException("USB 串口适配器的系统权限已被收回");
            }
        }

        @Override
        public void close() {
            try {
                connection.close();
            } catch (RuntimeException ignored) {
            }
        }
    }
}
