// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/**
 * Silicon Labs CP210x（CP2102 / CP2102N / CP2104 / CP2105 / CP2108）USB 转串口驱动（R48）。
 *
 * <p>遵循 Silicon Labs AN571 接口规范（{@code IFC_ENABLE}、{@code SET_BAUDRATE}、{@code SET_LINE_CTL}、
 * {@code SET_CHARS}、16 字节 {@code SET_FLOW} 与 {@code SET_MHS}）。
 */
public final class Cp210xSerialDriver implements UsbSerialDriver {
    static final int REQTYPE_HOST_TO_INTERFACE = 0x41;
    static final int REQ_IFC_ENABLE = 0x00;
    static final int REQ_SET_LINE_CTL = 0x03;
    static final int REQ_SET_MHS = 0x07;
    static final int REQ_SET_FLOW = 0x13;
    static final int REQ_SET_CHARS = 0x19;
    static final int REQ_SET_BAUDRATE = 0x1E;

    private static final int UART_ENABLE = 0x0001;
    private static final int UART_DISABLE = 0x0000;
    private static final int MHS_DTR_ON = 0x0001;
    private static final int MHS_RTS_ON = 0x0002;
    private static final int MHS_WRITE_DTR = 0x0100;
    private static final int MHS_WRITE_RTS = 0x0200;
    private static final int CONTROL_TIMEOUT_MS = 2000;

    private final UsbSerialProber.Match match;
    private final UsbTransport transport;
    private boolean opened;

    public Cp210xSerialDriver(UsbSerialProber.Match match, UsbTransport transport) {
        this.match = match;
        this.transport = transport;
    }

    @Override
    public UsbSerialProber.UsbChipFamily family() {
        return UsbSerialProber.UsbChipFamily.CP210X;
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
        transport.claimInterface(match.controlInterfaceId);
        try {
            controlOut(REQ_IFC_ENABLE, UART_ENABLE, null, "IFC_ENABLE");

            byte[] baudBytes =
                    ByteBuffer.allocate(4)
                            .order(ByteOrder.LITTLE_ENDIAN)
                            .putInt(config.baudRate)
                            .array();
            controlOut(REQ_SET_BAUDRATE, 0, baudBytes, "SET_BAUDRATE");

            int lineCtl = encodeLineControl(config);
            controlOut(REQ_SET_LINE_CTL, lineCtl, null, "SET_LINE_CTL");

            if (config.flowControl == SerialConfig.FlowControl.XON_XOFF) {
                byte[] chars = new byte[] {0, 0, 0, 0, 0x11, 0x13};
                controlOut(REQ_SET_CHARS, 0, chars, "SET_CHARS");
            }
            byte[] flowPayload = encodeFlowControl(config);
            controlOut(REQ_SET_FLOW, 0, flowPayload, "SET_FLOW");

            if (config.flowControl == SerialConfig.FlowControl.NONE
                    || config.flowControl == SerialConfig.FlowControl.XON_XOFF) {
                setModemHandshake(config.dtrOnOpen, config.rtsOnOpen);
            }
            opened = true;
        } catch (IOException | RuntimeException e) {
            transport.releaseInterface(match.controlInterfaceId);
            throw e;
        }
    }

    static int encodeLineControl(SerialConfig config) {
        int stopCode;
        switch (config.stopBits) {
            case STOP_1:
                stopCode = 0;
                break;
            case STOP_1_5:
                stopCode = 1;
                break;
            case STOP_2:
                stopCode = 2;
                break;
            default:
                throw new IllegalArgumentException("未知停止位：" + config.stopBits);
        }
        return (config.dataBits.bits << 8) | (config.parity.cdcCode << 4) | stopCode;
    }

    static byte[] encodeFlowControl(SerialConfig config) {
        int controlHandshake;
        int flowReplace;
        switch (config.flowControl) {
            case NONE:
                controlHandshake = config.dtrOnOpen ? 0x01 : 0x00;
                flowReplace = config.rtsOnOpen ? 0x40 : 0x00;
                break;
            case RTS_CTS:
                // SERIAL_CTS_HANDSHAKE (0x08), SERIAL_RTS_HANDSHAKE (0x80)
                controlHandshake = (config.dtrOnOpen ? 0x01 : 0x00) | 0x08;
                flowReplace = 0x80;
                break;
            case DTR_DSR:
                // SERIAL_DTR_HANDSHAKE (0x02) | SERIAL_DSR_HANDSHAKE (0x10)
                controlHandshake = 0x02 | 0x10;
                flowReplace = config.rtsOnOpen ? 0x40 : 0x00;
                break;
            case XON_XOFF:
                // SERIAL_AUTO_TRANSMIT (0x01) | SERIAL_AUTO_RECEIVE (0x02)
                controlHandshake = config.dtrOnOpen ? 0x01 : 0x00;
                flowReplace = (config.rtsOnOpen ? 0x40 : 0x00) | 0x01 | 0x02;
                break;
            default:
                throw new IllegalArgumentException("未知流控：" + config.flowControl);
        }
        return ByteBuffer.allocate(16)
                .order(ByteOrder.LITTLE_ENDIAN)
                .putInt(controlHandshake)
                .putInt(flowReplace)
                .putInt(128)
                .putInt(128)
                .array();
    }

    private void setModemHandshake(boolean dtr, boolean rts) throws IOException {
        int value =
                MHS_WRITE_DTR
                        | MHS_WRITE_RTS
                        | (dtr ? MHS_DTR_ON : 0)
                        | (rts ? MHS_RTS_ON : 0);
        controlOut(REQ_SET_MHS, value, null, "SET_MHS");
    }

    private void controlOut(int request, int value, byte[] payload, String label)
            throws IOException {
        int expected = payload == null ? 0 : payload.length;
        int rc =
                transport.controlTransfer(
                        REQTYPE_HOST_TO_INTERFACE,
                        request,
                        value,
                        match.controlInterfaceId,
                        payload,
                        expected,
                        CONTROL_TIMEOUT_MS);
        if (rc < expected) {
            throw new IOException("CP210x " + label + " 失败（返回 " + rc + "）");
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
                setModemHandshake(false, false);
                controlOut(REQ_IFC_ENABLE, UART_DISABLE, null, "IFC_DISABLE");
            } catch (IOException ignored) {
                // 已拔出
            }
            transport.releaseInterface(match.controlInterfaceId);
        }
        transport.close();
    }
}
