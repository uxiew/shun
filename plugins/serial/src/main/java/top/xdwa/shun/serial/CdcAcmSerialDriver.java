// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.IOException;

/**
 * USB CDC-ACM（Communications Device Class - Abstract Control Model）标准串口驱动（R48）。
 *
 * <p>遵循 USB PSTN Subclass 1.2 规范：
 * <ul>
 *   <li>{@code SET_LINE_CODING (0x20)}：7 字节小端帧（4B 波特率 + 1B 停止位 + 1B 校验 + 1B 数据位）；
 *   <li>{@code SET_CONTROL_LINE_STATE (0x22)}：bit0=DTR，bit1=RTS。
 * </ul>
 */
public final class CdcAcmSerialDriver implements UsbSerialDriver {
    static final int REQTYPE_HOST_TO_INTERFACE = 0x21;
    static final int REQ_SET_LINE_CODING = 0x20;
    static final int REQ_SET_CONTROL_LINE_STATE = 0x22;
    private static final int CONTROL_TIMEOUT_MS = 2000;

    private final UsbSerialProber.Match match;
    private final UsbTransport transport;
    private boolean opened;

    public CdcAcmSerialDriver(UsbSerialProber.Match match, UsbTransport transport) {
        this.match = match;
        this.transport = transport;
    }

    @Override
    public UsbSerialProber.UsbChipFamily family() {
        return UsbSerialProber.UsbChipFamily.CDC_ACM;
    }

    @Override
    public String deviceName() {
        return match.device.deviceName;
    }

    @Override
    public boolean handlesSoftwareFlowInHardware() {
        return false;
    }

    @Override
    public void open(SerialConfig config) throws IOException {
        if (config.flowControl == SerialConfig.FlowControl.RTS_CTS
                || config.flowControl == SerialConfig.FlowControl.DTR_DSR) {
            throw new IllegalArgumentException(
                    "标准 USB CDC-ACM 协议没有统一的硬件 RTS/CTS 或 DTR/DSR 流控指令，请改用「无」或「软件 XON/XOFF」");
        }

        transport.claimInterface(match.controlInterfaceId);
        boolean claimedData = false;
        try {
            if (match.dataInterfaceId != match.controlInterfaceId) {
                transport.claimInterface(match.dataInterfaceId);
                claimedData = true;
            }

            byte[] lineCoding = encodeLineCoding(config);
            int rc =
                    transport.controlTransfer(
                            REQTYPE_HOST_TO_INTERFACE,
                            REQ_SET_LINE_CODING,
                            0,
                            match.controlInterfaceId,
                            lineCoding,
                            lineCoding.length,
                            CONTROL_TIMEOUT_MS);
            if (rc < lineCoding.length) {
                throw new IOException("CDC-ACM SET_LINE_CODING 失败（返回 " + rc + "）");
            }

            setControlLines(config.dtrOnOpen, config.rtsOnOpen);
            opened = true;
        } catch (IOException | RuntimeException e) {
            if (claimedData) {
                transport.releaseInterface(match.dataInterfaceId);
            }
            transport.releaseInterface(match.controlInterfaceId);
            throw e;
        }
    }

    static byte[] encodeLineCoding(SerialConfig config) {
        int baud = config.baudRate;
        return new byte[] {
            (byte) (baud & 0xFF),
            (byte) ((baud >> 8) & 0xFF),
            (byte) ((baud >> 16) & 0xFF),
            (byte) ((baud >> 24) & 0xFF),
            (byte) config.stopBits.cdcCode,
            (byte) config.parity.cdcCode,
            (byte) config.dataBits.bits,
        };
    }

    private void setControlLines(boolean dtr, boolean rts) throws IOException {
        int value = (dtr ? 0x01 : 0) | (rts ? 0x02 : 0);
        int rc =
                transport.controlTransfer(
                        REQTYPE_HOST_TO_INTERFACE,
                        REQ_SET_CONTROL_LINE_STATE,
                        value,
                        match.controlInterfaceId,
                        null,
                        0,
                        CONTROL_TIMEOUT_MS);
        if (rc < 0) {
            throw new IOException("CDC-ACM SET_CONTROL_LINE_STATE 失败（返回 " + rc + "）");
        }
    }

    @Override
    public int read(byte[] dest, int timeoutMs) throws IOException {
        return transport.bulkRead(match.bulkIn.address, dest, dest.length, timeoutMs);
    }

    @Override
    public void write(byte[] src, int offset, int length, int timeoutMs) throws IOException {
        transport.bulkWrite(match.bulkOut.address, src, offset, length, timeoutMs);
    }

    @Override
    public void close() {
        if (opened) {
            opened = false;
            try {
                setControlLines(false, false);
            } catch (IOException ignored) {
                // 拔出触发关闭时设备已不在，忽略
            }
            if (match.dataInterfaceId != match.controlInterfaceId) {
                transport.releaseInterface(match.dataInterfaceId);
            }
            transport.releaseInterface(match.controlInterfaceId);
        }
        transport.close();
    }
}
