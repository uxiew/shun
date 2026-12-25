// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.IOException;

/**
 * USB-OTG 适配器被物理拔出或系统收回了本插件的 USB 设备访问权限（R48）。
 *
 * <p>捕获到该异常时会话必须立即以 {@code failed:usb-detached} 如实结束，绝不能假装仍处于连接状态。
 */
public final class UsbDisconnectedException extends IOException {
    public UsbDisconnectedException(String message) {
        super(message);
    }

    public UsbDisconnectedException(String message, Throwable cause) {
        super(message, cause);
    }
}
