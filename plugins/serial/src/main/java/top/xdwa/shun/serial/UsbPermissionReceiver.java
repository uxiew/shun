// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbManager;
import android.os.Build;

import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;

/**
 * 接收本插件自己发起的 {@link UsbManager#requestPermission} 系统授权结果回调（R48）。
 *
 * <p>在 {@code AndroidManifest.xml} 中设为 {@code android:exported="false"}，
 * 既满足 Android 14+ 对可变 {@code PendingIntent} 显式组件的要求，也防止第三方 App 伪造授权结果广播。
 */
public final class UsbPermissionReceiver extends BroadcastReceiver {
    static final String ACTION_USB_PERMISSION = "top.xdwa.shun.serial.USB_PERMISSION";

    public interface Listener {
        void onPermissionResult(String deviceName, boolean granted);
    }

    private static final List<Listener> LISTENERS = new CopyOnWriteArrayList<>();

    public static void addListener(Listener listener) {
        if (listener != null) {
            LISTENERS.add(listener);
        }
    }

    public static void removeListener(Listener listener) {
        LISTENERS.remove(listener);
    }

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent == null || !ACTION_USB_PERMISSION.equals(intent.getAction())) {
            return;
        }
        UsbDevice device = extractUsbDevice(intent);
        boolean granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false);
        String name = device != null ? device.getDeviceName() : "";
        for (Listener listener : LISTENERS) {
            listener.onPermissionResult(name, granted);
        }
    }

    @SuppressWarnings("deprecation")
    static UsbDevice extractUsbDevice(Intent intent) {
        if (intent == null) return null;
        if (Build.VERSION.SDK_INT >= 33) {
            return intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice.class);
        }
        return intent.getParcelableExtra(UsbManager.EXTRA_DEVICE);
    }
}
