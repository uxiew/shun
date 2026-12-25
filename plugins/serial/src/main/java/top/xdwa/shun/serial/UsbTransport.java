// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.Closeable;
import java.io.IOException;

/**
 * USB 控制传输与批量传输抽象（R48）：运行时对接 Android {@code UsbDeviceConnection}，单测中可注入协议级桩以核对寄存器帧。
 */
public interface UsbTransport extends Closeable {
    void claimInterface(int interfaceId) throws IOException;

    void releaseInterface(int interfaceId);

    int controlTransfer(
            int requestType,
            int request,
            int value,
            int index,
            byte[] buffer,
            int length,
            int timeoutMs)
            throws IOException;

    /**
     * 读取一帧批量输入数据。
     *
     * @return {@code > 0} 为读到的字节数；{@code 0} 表示本次超时内对端无新字节但设备仍在线；
     * @throws UsbDisconnectedException 设备已物理拔出或 USB 权限被收回
     * @throws IOException 其他不可恢复的 USB 传输错误
     */
    int bulkRead(int endpointAddress, byte[] buffer, int length, int timeoutMs) throws IOException;

    void bulkWrite(int endpointAddress, byte[] buffer, int offset, int length, int timeoutMs)
            throws IOException;

    @Override
    void close();
}
