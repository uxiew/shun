// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.Closeable;
import java.io.IOException;

/**
 * 具体 USB 转串口芯片驱动（R48）。
 */
public interface UsbSerialDriver extends Closeable {
    UsbSerialProber.UsbChipFamily family();

    String deviceName();

    /** 芯片本身是否在硬件里原生处理了软件 XON/XOFF（若为 false，则由 {@link SerialSession} 在会话层处理）。 */
    boolean handlesSoftwareFlowInHardware();

    /** 认领 USB 接口并按 {@link SerialConfig} 下发波特率、数据位、停止位、校验、流控与初始 DTR/RTS。 */
    void open(SerialConfig config) throws IOException;

    /**
     * 读取解码后的纯净串口载荷字节（例如 FTDI 驱动已剥除每包前 2 字节调制解调器状态头）。
     *
     * @return {@code > 0} 实际串口数据字节数；{@code 0} 空闲超时无数据
     */
    int read(byte[] dest, int timeoutMs) throws IOException;

    void write(byte[] src, int offset, int length, int timeoutMs) throws IOException;

    @Override
    void close();
}
