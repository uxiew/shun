// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import java.io.IOException;

/**
 * 沁恒 WinChipHead CH340 / CH341A USB 转串口驱动（R48）。
 *
 * <p>对齐 Linux 内核 {@code drivers/usb/serial/ch341.c} 的寄存器初始化、预分频波特率计算、
 * {@code LCR (0x2518)} 线路格式、{@code 0x2727} 硬件 RTS/CTS 流控与 {@code 0xA4} DTR/RTS 握手信号控制。
 */
public final class Ch34xSerialDriver implements UsbSerialDriver {
    static final int REQTYPE_HOST_TO_DEVICE = 0x40;
    static final int REQTYPE_DEVICE_TO_HOST = 0xC0;
    static final int REQ_READ_VERSION = 0x5F;
    static final int REQ_WRITE_REG = 0x9A;
    static final int REQ_SERIAL_INIT = 0xA1;
    static final int REQ_MODEM_CTRL = 0xA4;

    static final int REG_BAUD_FACTOR = 0x1312;
    static final int REG_BAUD_REM = 0x0F2C;
    static final int REG_LCR = 0x2518;
    static final int REG_FLOW_CTRL = 0x2727;

    private static final long BAUDBASE_FACTOR = 1532620800L;
    private static final int BAUDBASE_DIVMAX = 3;

    private static final int LCR_ENABLE_RX = 0x80;
    private static final int LCR_ENABLE_TX = 0x40;
    private static final int LCR_MARK_SPACE = 0x20;
    private static final int LCR_PAR_EVEN = 0x10;
    private static final int LCR_ENABLE_PAR = 0x08;
    private static final int LCR_STOP_BITS_2 = 0x04;

    private static final int BIT_DTR = 1 << 5;
    private static final int BIT_RTS = 1 << 6;
    private static final int CONTROL_TIMEOUT_MS = 2000;

    private final UsbSerialProber.Match match;
    private final UsbTransport transport;
    private boolean opened;

    public Ch34xSerialDriver(UsbSerialProber.Match match, UsbTransport transport) {
        this.match = match;
        this.transport = transport;
    }

    @Override
    public UsbSerialProber.UsbChipFamily family() {
        return UsbSerialProber.UsbChipFamily.CH34X;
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
        if (config.stopBits == SerialConfig.StopBits.STOP_1_5) {
            throw new IllegalArgumentException("CH34x 串口芯片不支持 1.5 停止位");
        }
        if (config.flowControl == SerialConfig.FlowControl.DTR_DSR) {
            throw new IllegalArgumentException(
                    "CH34x 硬件仅提供 RTS/CTS 自动流控，不支持硬件 DTR/DSR 流控");
        }
        int[] baudRegs = encodeBaudRegisters(config.baudRate);
        int lcr = encodeLcr(config);

        transport.claimInterface(match.controlInterfaceId);
        try {
            byte[] version = new byte[2];
            int verRc =
                    transport.controlTransfer(
                            REQTYPE_DEVICE_TO_HOST,
                            REQ_READ_VERSION,
                            0,
                            0,
                            version,
                            version.length,
                            CONTROL_TIMEOUT_MS);
            if (verRc < 0) {
                throw new IOException("CH34x 读取芯片版本失败（返回 " + verRc + "）");
            }

            controlOut(REQ_SERIAL_INIT, 0, 0, "SERIAL_INIT");
            writeReg(REG_BAUD_FACTOR, baudRegs[0], "BAUD_FACTOR");
            writeReg(REG_BAUD_REM, baudRegs[1], "BAUD_REM");
            writeReg(REG_LCR, lcr, "LCR");

            int flowVal = (config.flowControl == SerialConfig.FlowControl.RTS_CTS) ? 0x0101 : 0x0000;
            writeReg(REG_FLOW_CTRL, flowVal, "FLOW_CTRL");
            setModemLines(config.dtrOnOpen, config.rtsOnOpen);
            opened = true;
        } catch (IOException | RuntimeException e) {
            transport.releaseInterface(match.controlInterfaceId);
            throw e;
        }
    }

    /**
     * 计算 CH34x 波特率寄存器 {@code [reg1312Value, reg0f2cValue]}。
     */
    static int[] encodeBaudRegisters(int baudRate) {
        if (baudRate <= 0 || baudRate > 2_000_000) {
            throw new IllegalArgumentException("CH34x 不支持该波特率：" + baudRate);
        }
        long factor = BAUDBASE_FACTOR / baudRate;
        int divisor = BAUDBASE_DIVMAX;
        while (factor > 0xFFF0 && divisor > 0) {
            factor >>= 3;
            divisor--;
        }
        if (factor > 0xFFF0) {
            throw new IllegalArgumentException("CH34x 分频超出上限：" + baudRate);
        }
        long reload = 0x10000L - factor;
        int reg1312 = (int) ((reload & 0xFF00) | divisor | 0x0080);
        int reg0f2c = (int) (reload & 0xFF);
        return new int[] {reg1312, reg0f2c};
    }

    static int encodeLcr(SerialConfig config) {
        int lcr = LCR_ENABLE_RX | LCR_ENABLE_TX;
        lcr |= (config.dataBits.bits - 5) & 0x03;
        if (config.stopBits == SerialConfig.StopBits.STOP_2) {
            lcr |= LCR_STOP_BITS_2;
        }
        switch (config.parity) {
            case NONE:
                break;
            case ODD:
                lcr |= LCR_ENABLE_PAR;
                break;
            case EVEN:
                lcr |= LCR_ENABLE_PAR | LCR_PAR_EVEN;
                break;
            case MARK:
                lcr |= LCR_ENABLE_PAR | LCR_MARK_SPACE;
                break;
            case SPACE:
                lcr |= LCR_ENABLE_PAR | LCR_MARK_SPACE | LCR_PAR_EVEN;
                break;
        }
        return lcr;
    }

    private void setModemLines(boolean dtr, boolean rts) throws IOException {
        int activeLow = ~((dtr ? BIT_DTR : 0) | (rts ? BIT_RTS : 0)) & 0xFF;
        controlOut(REQ_MODEM_CTRL, activeLow, 0, "MODEM_CTRL");
    }

    private void writeReg(int reg, int value, String label) throws IOException {
        controlOut(REQ_WRITE_REG, reg, value, "WRITE_REG_" + label);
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
            throw new IOException("CH34x " + label + " 失败（返回 " + rc + "）");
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
                setModemLines(false, false);
            } catch (IOException ignored) {
                // 已拔出
            }
            transport.releaseInterface(match.controlInterfaceId);
        }
        transport.close();
    }
}
