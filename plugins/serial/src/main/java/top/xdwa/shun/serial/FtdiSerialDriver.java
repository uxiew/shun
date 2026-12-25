// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.IOException;

/**
 * FTDI（FT232R / FT2232 / FT4232 / FT232H / FT-X）USB 转串口驱动（R48）。
 *
 * <p>关键协议细节：
 * <ul>
 *   <li>3 MHz 基准时钟 1/8 分数分频器（误差超过 3% 直接拒绝，不静默跑偏波特率）；
 *   <li>FTDI 批量输入端点在每个 USB {@code maxPacketSize}（64 或 512 字节）切片开头均附带 2 字节调制解调器状态头，
 *       {@link #read(byte[], int)} 按包边界完整剥除，避免把状态字节污染进终端输出。
 * </ul>
 */
public final class FtdiSerialDriver implements UsbSerialDriver {
    static final int REQTYPE_HOST_TO_DEVICE = 0x40;
    static final int SIO_RESET_REQUEST = 0x00;
    static final int SIO_MODEM_CTRL_REQUEST = 0x01;
    static final int SIO_SET_FLOW_CTRL_REQUEST = 0x02;
    static final int SIO_SET_BAUD_RATE_REQUEST = 0x03;
    static final int SIO_SET_DATA_REQUEST = 0x04;

    private static final int SIO_RESET_SIO = 0;
    private static final int SIO_RESET_PURGE_RX = 1;
    private static final int SIO_RESET_PURGE_TX = 2;
    private static final int MODEM_HEADER_BYTES = 2;
    private static final int CONTROL_TIMEOUT_MS = 2000;

    /** FTDI 1/8 分数分频编码表：余数 0..7 映射到硬件 sub-divisor 位。 */
    private static final int[] SUB_DIVISOR_CODE = {0, 3, 2, 4, 1, 5, 6, 7};

    private final UsbSerialProber.Match match;
    private final UsbTransport transport;
    private final int channelIndex;
    private final int inPacketSize;
    private final byte[] rawReadBuffer;
    private boolean opened;

    public FtdiSerialDriver(UsbSerialProber.Match match, UsbTransport transport) {
        this.match = match;
        this.transport = transport;
        this.channelIndex = Math.max(1, match.ftdiChannelIndex);
        this.inPacketSize = Math.max(64, match.bulkIn.maxPacketSize);
        this.rawReadBuffer = new byte[Math.max(this.inPacketSize * 8, 4096)];
    }

    @Override
    public UsbSerialProber.UsbChipFamily family() {
        return UsbSerialProber.UsbChipFamily.FTDI;
    }

    @Override
    public String deviceName() {
        return match.device.deviceName;
    }

    @Override
    public boolean handlesSoftwareFlowInHardware() {
        return true;
    }

    @Override
    public void open(SerialConfig config) throws IOException {
        if (config.dataBits == SerialConfig.DataBits.BITS_5
                || config.dataBits == SerialConfig.DataBits.BITS_6) {
            throw new IllegalArgumentException("FTDI 串口芯片仅支持 7 或 8 位数据位");
        }
        if (config.stopBits == SerialConfig.StopBits.STOP_1_5) {
            throw new IllegalArgumentException("FTDI 串口芯片不支持 1.5 停止位");
        }
        int[] baudArgs = encodeBaudRate(config.baudRate, match.device.productId, channelIndex);

        transport.claimInterface(match.controlInterfaceId);
        try {
            controlOut(SIO_RESET_REQUEST, SIO_RESET_SIO, channelIndex, "SIO_RESET");
            controlOut(SIO_RESET_REQUEST, SIO_RESET_PURGE_RX, channelIndex, "PURGE_RX");
            controlOut(SIO_RESET_REQUEST, SIO_RESET_PURGE_TX, channelIndex, "PURGE_TX");
            controlOut(SIO_SET_BAUD_RATE_REQUEST, baudArgs[0], baudArgs[1], "SET_BAUD_RATE");

            int dataValue =
                    config.dataBits.bits
                            | (config.parity.cdcCode << 8)
                            | (config.stopBits == SerialConfig.StopBits.STOP_2 ? (2 << 11) : 0);
            controlOut(SIO_SET_DATA_REQUEST, dataValue, channelIndex, "SET_DATA");

            configureFlowControl(config.flowControl);
            setModemLines(config.dtrOnOpen, config.rtsOnOpen);
            opened = true;
        } catch (IOException | RuntimeException e) {
            transport.releaseInterface(match.controlInterfaceId);
            throw e;
        }
    }

    /**
     * 计算 FTDI {@code SIO_SET_BAUD_RATE} 的 {@code [wValue, wIndex]}。
     */
    static int[] encodeBaudRate(int baudRate, int productId, int channelIndex) {
        if (baudRate <= 0 || baudRate > 3_000_000) {
            throw new IllegalArgumentException("FTDI 不支持该波特率：" + baudRate);
        }
        int encoded;
        double actual;
        if (baudRate >= 2_500_000) {
            encoded = 0;
            actual = 3_000_000.0;
        } else if (baudRate >= 1_750_000) {
            encoded = 1;
            actual = 2_000_000.0;
        } else {
            long divisor8 = Math.round(24_000_000.0 / baudRate);
            if (divisor8 < 16 || divisor8 > (16383L * 8 + 7)) {
                throw new IllegalArgumentException("FTDI 分频器超出范围：" + baudRate);
            }
            int base = (int) (divisor8 >> 3);
            int sub = (int) (divisor8 & 0x07);
            if (base == 1 && sub == 0) {
                encoded = 1;
                actual = 2_000_000.0;
            } else {
                encoded = base | (SUB_DIVISOR_CODE[sub] << 14);
                actual = 24_000_000.0 / divisor8;
            }
        }

        double relativeError = Math.abs(actual - baudRate) / baudRate;
        if (relativeError > 0.03) {
            throw new IllegalArgumentException(
                    "FTDI 波特率分频误差超过 3%（请求 " + baudRate + "，实际 " + Math.round(actual) + "）");
        }

        int value = encoded & 0xFFFF;
        int highBit = (encoded >> 16) & 0x01;
        int index;
        if (productId == 0x6001 && channelIndex <= 1) {
            index = highBit;
        } else {
            index = (highBit << 8) | channelIndex;
        }
        return new int[] {value, index};
    }

    private void configureFlowControl(SerialConfig.FlowControl flow) throws IOException {
        int value = 0;
        int flowFlag;
        switch (flow) {
            case NONE:
                flowFlag = 0x00;
                break;
            case RTS_CTS:
                flowFlag = 0x01;
                break;
            case DTR_DSR:
                flowFlag = 0x02;
                break;
            case XON_XOFF:
                flowFlag = 0x04;
                value = (0x13 << 8) | 0x11;
                break;
            default:
                throw new IllegalArgumentException("未知流控：" + flow);
        }
        controlOut(
                SIO_SET_FLOW_CTRL_REQUEST,
                value,
                (flowFlag << 8) | channelIndex,
                "SET_FLOW_CTRL");
    }

    private void setModemLines(boolean dtr, boolean rts) throws IOException {
        int dtrVal = (dtr ? 0x0001 : 0x0000) | 0x0100;
        int rtsVal = (rts ? 0x0002 : 0x0000) | 0x0200;
        controlOut(SIO_MODEM_CTRL_REQUEST, dtrVal, channelIndex, "MODEM_CTRL_DTR");
        controlOut(SIO_MODEM_CTRL_REQUEST, rtsVal, channelIndex, "MODEM_CTRL_RTS");
    }

    private void controlOut(int request, int value, int index, String label) throws IOException {
        int rc =
                transport.controlTransfer(
                        REQTYPE_HOST_TO_DEVICE,
                        request,
                        value,
                        index,
                        null,
                        0,
                        CONTROL_TIMEOUT_MS);
        if (rc < 0) {
            throw new IOException("FTDI " + label + " 失败（返回 " + rc + "）");
        }
    }

    @Override
    public int read(byte[] dest, int timeoutMs) throws IOException {
        int maxPackets = Math.max(1, dest.length / Math.max(1, inPacketSize - MODEM_HEADER_BYTES));
        int requestLen = Math.min(rawReadBuffer.length, maxPackets * inPacketSize);
        int rawRead = transport.bulkRead(match.bulkIn.address, rawReadBuffer, requestLen, timeoutMs);
        if (rawRead <= 0) return 0;
        return stripModemStatusHeaders(rawReadBuffer, rawRead, inPacketSize, dest);
    }

    /**
     * 按 FTDI {@code maxPacketSize} 包边界剥除每包开头的 2 字节状态头。
     */
    static int stripModemStatusHeaders(byte[] raw, int rawLen, int maxPacketSize, byte[] dest) {
        int outPos = 0;
        for (int packetStart = 0; packetStart < rawLen; packetStart += maxPacketSize) {
            int packetEnd = Math.min(rawLen, packetStart + maxPacketSize);
            int payloadStart = packetStart + MODEM_HEADER_BYTES;
            if (payloadStart >= packetEnd) {
                continue;
            }
            int copyLen = Math.min(packetEnd - payloadStart, dest.length - outPos);
            if (copyLen <= 0) break;
            System.arraycopy(raw, payloadStart, dest, outPos, copyLen);
            outPos += copyLen;
        }
        return outPos;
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
                setModemLines(false, false);
            } catch (IOException ignored) {
                // 已拔出
            }
            transport.releaseInterface(match.controlInterfaceId);
        }
        transport.close();
    }
}
