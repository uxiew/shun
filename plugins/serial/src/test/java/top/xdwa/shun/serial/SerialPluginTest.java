// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

import org.junit.Test;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PipedInputStream;
import java.io.PipedOutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

public final class SerialPluginTest {

    private static final class ControlCall {
        final int requestType;
        final int request;
        final int value;
        final int index;
        final byte[] payload;

        ControlCall(int requestType, int request, int value, int index, byte[] buffer, int length) {
            this.requestType = requestType;
            this.request = request;
            this.value = value;
            this.index = index;
            if (buffer == null || length <= 0) {
                this.payload = new byte[0];
            } else {
                this.payload = Arrays.copyOf(buffer, length);
            }
        }
    }

    private static final class FakeUsbTransport implements UsbTransport {
        final List<Integer> claimed = new CopyOnWriteArrayList<>();
        final List<Integer> released = new CopyOnWriteArrayList<>();
        final List<ControlCall> controls = new CopyOnWriteArrayList<>();
        final BlockingQueue<Object> inboundQueue = new LinkedBlockingQueue<>();
        final ByteArrayOutputStream outboundBytes = new ByteArrayOutputStream();
        final CountDownLatch outboundLatch;
        final AtomicBoolean closed = new AtomicBoolean(false);
        volatile boolean detached;

        FakeUsbTransport() {
            this(1);
        }

        FakeUsbTransport(int expectedWrites) {
            this.outboundLatch = new CountDownLatch(expectedWrites);
        }

        @Override
        public void claimInterface(int interfaceId) {
            claimed.add(interfaceId);
        }

        @Override
        public void releaseInterface(int interfaceId) {
            released.add(interfaceId);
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
            if (detached) throw new UsbDisconnectedException("device detached");
            controls.add(new ControlCall(requestType, request, value, index, buffer, length));
            if ((requestType & 0x80) != 0 && buffer != null && length >= 2) {
                buffer[0] = 0x31;
                buffer[1] = 0x00;
            }
            return length;
        }

        @Override
        public int bulkRead(int endpointAddress, byte[] buffer, int length, int timeoutMs)
                throws IOException {
            if (detached || closed.get()) {
                throw new UsbDisconnectedException("USB adapter unplugged");
            }
            try {
                Object item = inboundQueue.poll(25, TimeUnit.MILLISECONDS);
                if (item == null) {
                    if (detached) throw new UsbDisconnectedException("USB adapter unplugged");
                    return 0;
                }
                if (item instanceof IOException) {
                    throw (IOException) item;
                }
                byte[] chunk = (byte[]) item;
                int n = Math.min(length, chunk.length);
                System.arraycopy(chunk, 0, buffer, 0, n);
                return n;
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return 0;
            }
        }

        @Override
        public void bulkWrite(
                int endpointAddress, byte[] buffer, int offset, int length, int timeoutMs)
                throws IOException {
            if (detached || closed.get()) {
                throw new UsbDisconnectedException("USB adapter unplugged");
            }
            synchronized (outboundBytes) {
                outboundBytes.write(buffer, offset, length);
            }
            outboundLatch.countDown();
        }

        @Override
        public void close() {
            closed.set(true);
        }
    }

    private static UsbDeviceInfo vendorSerialDevice(
            String path, int vid, int pid, String serial, boolean permitted, int inMaxPacket) {
        UsbDeviceInfo.EndpointInfo bulkIn =
                new UsbDeviceInfo.EndpointInfo(0x81, true, true, inMaxPacket);
        UsbDeviceInfo.EndpointInfo bulkOut =
                new UsbDeviceInfo.EndpointInfo(0x02, false, true, 64);
        UsbDeviceInfo.InterfaceInfo iface =
                new UsbDeviceInfo.InterfaceInfo(
                        0,
                        UsbDeviceInfo.USB_CLASS_VENDOR_SPEC,
                        0,
                        0,
                        Arrays.asList(bulkIn, bulkOut));
        return new UsbDeviceInfo(
                path,
                vid,
                pid,
                UsbDeviceInfo.USB_CLASS_VENDOR_SPEC,
                0,
                "USB Serial",
                serial,
                permitted,
                Collections.singletonList(iface));
    }

    private static UsbDeviceInfo cdcAcmCompositeDevice(String path, boolean permitted) {
        UsbDeviceInfo.EndpointInfo notifyIn =
                new UsbDeviceInfo.EndpointInfo(0x82, true, false, 16);
        UsbDeviceInfo.InterfaceInfo control =
                new UsbDeviceInfo.InterfaceInfo(
                        0,
                        UsbDeviceInfo.USB_CLASS_COMM,
                        UsbDeviceInfo.USB_SUBCLASS_ACM,
                        1,
                        Collections.singletonList(notifyIn));
        UsbDeviceInfo.EndpointInfo dataIn =
                new UsbDeviceInfo.EndpointInfo(0x81, true, true, 64);
        UsbDeviceInfo.EndpointInfo dataOut =
                new UsbDeviceInfo.EndpointInfo(0x01, false, true, 64);
        UsbDeviceInfo.InterfaceInfo data =
                new UsbDeviceInfo.InterfaceInfo(
                        1,
                        UsbDeviceInfo.USB_CLASS_CDC_DATA,
                        0,
                        0,
                        Arrays.asList(dataIn, dataOut));
        return new UsbDeviceInfo(
                path,
                0x1A86,
                0x55D4,
                0xEF,
                0x02,
                "USB Single Serial (CH9102)",
                "SN-CDC-01",
                permitted,
                Arrays.asList(control, data));
    }

    @Test
    public void serialConfigValidatesBoundsStopBitsAndRoundTripsMap() {
        SerialConfig cfg =
                new SerialConfig(
                        921600,
                        SerialConfig.DataBits.BITS_7,
                        SerialConfig.StopBits.STOP_2,
                        SerialConfig.Parity.EVEN,
                        SerialConfig.FlowControl.RTS_CTS,
                        true,
                        false,
                        true,
                        "0403:6001#FT123456");
        assertEquals("921600 7E2 · 流控 硬件 RTS/CTS", cfg.shortSummary());

        SerialConfig reloaded = SerialConfig.fromMap(cfg.toMap());
        assertEquals(921600, reloaded.baudRate);
        assertEquals(SerialConfig.DataBits.BITS_7, reloaded.dataBits);
        assertEquals(SerialConfig.StopBits.STOP_2, reloaded.stopBits);
        assertEquals(SerialConfig.Parity.EVEN, reloaded.parity);
        assertEquals(SerialConfig.FlowControl.RTS_CTS, reloaded.flowControl);
        assertTrue(reloaded.dtrOnOpen);
        assertFalse(reloaded.rtsOnOpen);
        assertEquals("0403:6001#FT123456", reloaded.targetDeviceKey);

        try {
            new SerialConfig(
                    115200,
                    SerialConfig.DataBits.BITS_8,
                    SerialConfig.StopBits.STOP_1_5,
                    SerialConfig.Parity.NONE,
                    SerialConfig.FlowControl.NONE,
                    true,
                    true,
                    true,
                    "");
            fail("8 数据位不应允许配 1.5 停止位");
        } catch (IllegalArgumentException expected) {
            assertTrue(expected.getMessage().contains("1.5"));
        }

        try {
            new SerialConfig(
                    100,
                    SerialConfig.DataBits.BITS_8,
                    SerialConfig.StopBits.STOP_1,
                    SerialConfig.Parity.NONE,
                    SerialConfig.FlowControl.NONE,
                    true,
                    true,
                    true,
                    "");
            fail("低于 300 的波特率应拒绝");
        } catch (IllegalArgumentException expected) {
            assertTrue(expected.getMessage().contains("波特率"));
        }
    }

    @Test
    public void proberRecognizesFourChipFamiliesSkipsFidoHidAndEnforcesPermission() {
        UsbDeviceInfo fidoKey =
                new UsbDeviceInfo(
                        "/dev/bus/usb/001/002",
                        0x1050,
                        0x0407,
                        UsbDeviceInfo.USB_CLASS_HID,
                        0,
                        "YubiKey FIDO",
                        "",
                        true,
                        Collections.singletonList(
                                new UsbDeviceInfo.InterfaceInfo(
                                        0,
                                        UsbDeviceInfo.USB_CLASS_HID,
                                        0,
                                        0,
                                        Collections.emptyList())));
        assertNull("绝不能触碰 FIDO2 HID 安全密钥", UsbSerialProber.probe(fidoKey));

        UsbDeviceInfo cdc = cdcAcmCompositeDevice("/dev/bus/usb/001/003", true);
        UsbDeviceInfo ftdi =
                vendorSerialDevice("/dev/bus/usb/001/004", 0x0403, 0x6001, "FT01", true, 64);
        UsbDeviceInfo cp2102 =
                vendorSerialDevice("/dev/bus/usb/001/005", 0x10C4, 0xEA60, "CP01", false, 64);
        UsbDeviceInfo ch340 =
                vendorSerialDevice("/dev/bus/usb/001/006", 0x1A86, 0x7523, "", true, 32);

        assertEquals(UsbSerialProber.UsbChipFamily.CDC_ACM, UsbSerialProber.probe(cdc).family);
        assertEquals(UsbSerialProber.UsbChipFamily.FTDI, UsbSerialProber.probe(ftdi).family);
        assertEquals(UsbSerialProber.UsbChipFamily.CP210X, UsbSerialProber.probe(cp2102).family);
        assertEquals(UsbSerialProber.UsbChipFamily.CH34X, UsbSerialProber.probe(ch340).family);

        // 存在多个串口适配器且未指定目标设备时，拒绝盲猜。
        try {
            UsbSerialProber.selectAuthorizedTarget(Arrays.asList(cdc, ftdi), "");
            fail("多个串口设备并存时未指定设备应拒绝连接");
        } catch (IllegalStateException expected) {
            assertTrue(expected.getMessage().contains("2 个"));
        }

        // 选定设备尚未获得插件自己的 USB 权限时必须明确阻断。
        try {
            UsbSerialProber.selectAuthorizedTarget(
                    Arrays.asList(ftdi, cp2102), cp2102.selectionKey());
            fail("未获 USB 权限时必须阻断");
        } catch (IllegalStateException expected) {
            assertTrue(expected.getMessage().contains("尚未获得 USB 设备"));
        }

        UsbSerialProber.Match authorized =
                UsbSerialProber.selectAuthorizedTarget(
                        Arrays.asList(fidoKey, ftdi, cp2102), ftdi.selectionKey());
        assertEquals("0403:6001", authorized.device.vidPidHex());
    }

    @Test
    public void cdcAcmDriverEncodesLineCodingAndControlLines() throws IOException {
        UsbSerialProber.Match match =
                UsbSerialProber.probe(cdcAcmCompositeDevice("/dev/bus/usb/001/003", true));
        assertNotNull(match);
        FakeUsbTransport transport = new FakeUsbTransport();
        CdcAcmSerialDriver driver = new CdcAcmSerialDriver(match, transport);

        SerialConfig cfg =
                new SerialConfig(
                        115200,
                        SerialConfig.DataBits.BITS_8,
                        SerialConfig.StopBits.STOP_1,
                        SerialConfig.Parity.ODD,
                        SerialConfig.FlowControl.NONE,
                        true,
                        false,
                        false,
                        "");
        driver.open(cfg);

        assertEquals(Arrays.asList(0, 1), transport.claimed);
        assertEquals(2, transport.controls.size());
        ControlCall lineCoding = transport.controls.get(0);
        assertEquals(0x21, lineCoding.requestType);
        assertEquals(0x20, lineCoding.request);
        assertArrayEquals(
                new byte[] {0x00, (byte) 0xC2, 0x01, 0x00, 0x00, 0x01, 0x08},
                lineCoding.payload);

        ControlCall lineState = transport.controls.get(1);
        assertEquals(0x22, lineState.request);
        assertEquals(0x01, lineState.value); // DTR=1, RTS=0

        driver.close();
        assertEquals(Arrays.asList(1, 0), transport.released);
    }

    @Test
    public void ftdiDriverComputesFractionalBaudAndStripsTwoByteModemHeaderPerPacket()
            throws IOException {
        UsbDeviceInfo dev =
                vendorSerialDevice("/dev/bus/usb/001/004", 0x0403, 0x6001, "FT01", true, 64);
        UsbSerialProber.Match match = UsbSerialProber.probe(dev);
        FakeUsbTransport transport = new FakeUsbTransport();
        FtdiSerialDriver driver = new FtdiSerialDriver(match, transport);

        // 115200 -> 24_000_000 / 115200 = 208.33 -> round = 208 = 26 * 8 + 0 -> wValue = 26 (0x001A)
        int[] baud115200 = FtdiSerialDriver.encodeBaudRate(115200, 0x6001, 1);
        assertEquals(26, baud115200[0]);
        assertEquals(0, baud115200[1]);

        driver.open(
                new SerialConfig(
                        115200,
                        SerialConfig.DataBits.BITS_8,
                        SerialConfig.StopBits.STOP_1,
                        SerialConfig.Parity.NONE,
                        SerialConfig.FlowControl.XON_XOFF,
                        true,
                        true,
                        false,
                        ""));

        // 构造跨越 2 个 64 字节 USB 包的单次 bulkTransfer 返回：每包前 2 字节是调制解调器状态头 0x01, 0x60。
        byte[] multiPacket = new byte[64 + 10];
        multiPacket[0] = 0x01;
        multiPacket[1] = 0x60;
        for (int i = 0; i < 62; i++) {
            multiPacket[2 + i] = (byte) ('A' + (i % 26));
        }
        multiPacket[64] = 0x01;
        multiPacket[65] = 0x60;
        byte[] tail = "ROUTER> ".getBytes(StandardCharsets.US_ASCII);
        System.arraycopy(tail, 0, multiPacket, 66, tail.length);

        transport.inboundQueue.add(multiPacket);
        byte[] out = new byte[128];
        int n = driver.read(out, 100);
        assertEquals(62 + 8, n);
        assertEquals('A', out[0]);
        assertEquals(
                "ROUTER> ",
                new String(out, 62, 8, StandardCharsets.US_ASCII));
    }

    @Test
    public void cp210xAndCh34xDriversEmitExpectedControlRegisters() throws IOException {
        // 1. CP210x RTS/CTS 16 字节 AN571 流控帧校验
        UsbSerialProber.Match cpMatch =
                UsbSerialProber.probe(
                        vendorSerialDevice(
                                "/dev/bus/usb/001/005", 0x10C4, 0xEA60, "CP01", true, 64));
        FakeUsbTransport cpTransport = new FakeUsbTransport();
        Cp210xSerialDriver cpDriver = new Cp210xSerialDriver(cpMatch, cpTransport);
        cpDriver.open(
                new SerialConfig(
                        115200,
                        SerialConfig.DataBits.BITS_8,
                        SerialConfig.StopBits.STOP_1,
                        SerialConfig.Parity.NONE,
                        SerialConfig.FlowControl.RTS_CTS,
                        true,
                        true,
                        false,
                        ""));
        ControlCall setBaud = cpTransport.controls.get(1);
        assertEquals(Cp210xSerialDriver.REQ_SET_BAUDRATE, setBaud.request);
        assertEquals(
                115200,
                ByteBuffer.wrap(setBaud.payload).order(ByteOrder.LITTLE_ENDIAN).getInt());
        ControlCall setFlow = cpTransport.controls.get(3);
        assertEquals(Cp210xSerialDriver.REQ_SET_FLOW, setFlow.request);
        ByteBuffer flowBuf = ByteBuffer.wrap(setFlow.payload).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(0x09, flowBuf.getInt()); // DTR_ACTIVE (0x01) | CTS_HANDSHAKE (0x08)
        assertEquals(0x80, flowBuf.getInt()); // RTS_HANDSHAKE (0x80)
        cpDriver.close();

        // 2. CH34x 115200 8E2 + RTS/CTS 寄存器校验
        UsbSerialProber.Match chMatch =
                UsbSerialProber.probe(
                        vendorSerialDevice(
                                "/dev/bus/usb/001/006", 0x1A86, 0x7523, "", true, 32));
        FakeUsbTransport chTransport = new FakeUsbTransport();
        Ch34xSerialDriver chDriver = new Ch34xSerialDriver(chMatch, chTransport);
        chDriver.open(
                new SerialConfig(
                        115200,
                        SerialConfig.DataBits.BITS_8,
                        SerialConfig.StopBits.STOP_2,
                        SerialConfig.Parity.EVEN,
                        SerialConfig.FlowControl.RTS_CTS,
                        true,
                        true,
                        false,
                        ""));
        boolean sawFlowReg = false;
        boolean sawLcrReg = false;
        for (ControlCall call : chTransport.controls) {
            if (call.request == Ch34xSerialDriver.REQ_WRITE_REG
                    && call.value == Ch34xSerialDriver.REG_FLOW_CTRL) {
                assertEquals(0x0101, call.index);
                sawFlowReg = true;
            }
            if (call.request == Ch34xSerialDriver.REQ_WRITE_REG
                    && call.value == Ch34xSerialDriver.REG_LCR) {
                // RX(0x80) | TX(0x40) | 8-bit(0x03) | 2-stop(0x04) | PAR_EN(0x08) | PAR_EVEN(0x10) = 0xDF
                assertEquals(0xDF, call.index);
                sawLcrReg = true;
            }
        }
        assertTrue(sawFlowReg);
        assertTrue(sawLcrReg);
        chDriver.close();
    }

    @Test
    public void sessionPumpsBytesHonorsSoftwareXonXoffAndTerminatesHonestlyOnAdapterUnplug()
            throws Exception {
        UsbSerialProber.Match match =
                UsbSerialProber.probe(cdcAcmCompositeDevice("/dev/bus/usb/001/009", true));
        FakeUsbTransport transport = new FakeUsbTransport(1);
        CdcAcmSerialDriver driver = new CdcAcmSerialDriver(match, transport);

        PipedOutputStream hostWriteToPlugin = new PipedOutputStream();
        PipedInputStream pluginReadFromHost = new PipedInputStream(hostWriteToPlugin, 8192);
        PipedOutputStream pluginWriteToHost = new PipedOutputStream();
        PipedInputStream hostReadFromPlugin = new PipedInputStream(pluginWriteToHost, 8192);

        List<String> states = new CopyOnWriteArrayList<>();
        CountDownLatch detachedEventLatch = new CountDownLatch(1);
        CountDownLatch endCallbackLatch = new CountDownLatch(1);

        SerialSession session =
                new SerialSession(
                        "serial-tab-1",
                        1L,
                        10123,
                        new SerialSession.StreamEndpoint() {
                            @Override
                            public InputStream input() {
                                return pluginReadFromHost;
                            }

                            @Override
                            public OutputStream output() {
                                return pluginWriteToHost;
                            }

                            @Override
                            public void close() {
                                try {
                                    pluginReadFromHost.close();
                                } catch (IOException ignored) {
                                }
                                try {
                                    pluginWriteToHost.close();
                                } catch (IOException ignored) {
                                }
                            }
                        });

        SerialConfig cfg =
                new SerialConfig(
                        115200,
                        SerialConfig.DataBits.BITS_8,
                        SerialConfig.StopBits.STOP_1,
                        SerialConfig.Parity.NONE,
                        SerialConfig.FlowControl.XON_XOFF,
                        true,
                        true,
                        true,
                        "");
        session.start(
                driver,
                cfg,
                cfg.welcomeBanner(match.device, match),
                (s, state) -> {
                    states.add(state);
                    if ("failed:usb-detached".equals(state)) {
                        detachedEventLatch.countDown();
                    }
                },
                endCallbackLatch::countDown);

        // 对端发来 XOFF + 控制台提示 + XON：XOFF/XON 控制字节不应漏进终端，且输入能正常下发。
        transport.inboundQueue.add(
                new byte[] {SerialSession.ASCII_XOFF, 'u', 'b', 'o', 'o', 't', '>', ' ', SerialSession.ASCII_XON});
        hostWriteToPlugin.write("help\r".getBytes(StandardCharsets.UTF_8));
        hostWriteToPlugin.flush();
        assertTrue(transport.outboundLatch.await(2, TimeUnit.SECONDS));
        assertEquals("help\r", transport.outboundBytes.toString(StandardCharsets.UTF_8.name()));

        session.resize(120, 40);

        // 模拟物理拔出 USB-OTG 适配器：必须立即上报 failed:usb-detached 并关闭宿主流与底层传输！
        session.onAdapterDetached();
        assertTrue(detachedEventLatch.await(2, TimeUnit.SECONDS));
        assertTrue(endCallbackLatch.await(2, TimeUnit.SECONDS));
        assertTrue(transport.closed.get());

        // 宿主流必须能读到完整提示并立即到达 EOF，绝不悬挂假装还连着。
        ByteArrayOutputStream terminalReceived = new ByteArrayOutputStream();
        byte[] buf = new byte[1024];
        int r;
        while ((r = hostReadFromPlugin.read(buf)) >= 0) {
            terminalReceived.write(buf, 0, r);
        }
        String rendered = terminalReceived.toString(StandardCharsets.UTF_8.name());
        assertTrue(rendered.contains("CDC-ACM"));
        assertTrue(rendered.contains("uboot> "));
        assertFalse("软件流控 XOFF/XON 控制符不应污染终端文本", rendered.contains("\u0013"));
        assertTrue(rendered.contains("USB 适配器已拔出"));
        assertEquals(
                Arrays.asList("active", "resized:120x40", "failed:usb-detached"),
                new ArrayList<>(states));
    }
}
