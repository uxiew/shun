// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import android.os.ParcelFileDescriptor;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import java.io.Closeable;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 单个 USB-OTG 串口终端会话（R48）：连接宿主 {@code socketpair} 字节流与 {@link UsbSerialDriver}。
 *
 * <p>生命周期保证：
 * <ul>
 *   <li>拔出适配器（系统 {@code ACTION_USB_DEVICE_DETACHED} 广播或批量传输检测到 {@link UsbDisconnectedException}）时，
 *       先向终端写明断开提示，并立即先发 {@code onSessionEvent("failed:usb-detached")} 再关闭流与驱动，绝不假装还连着；
 *   <li>宿主主动关闭（{@code closeSession} 或宿主进程退出）时，停止读写线程、释放 USB 接口并回报 {@code "closed"}；
 *   <li>在未原生处理软件流控的芯片（{@code CDC-ACM}、{@code CH34x}）上启用 {@code XON/XOFF} 时，
 *       会话层自动识别对端发来的 {@code XOFF (0x13)} / {@code XON (0x11)} 暂停与恢复发送。
 * </ul>
 */
public final class SerialSession {
    static final byte ASCII_XON = 0x11;
    static final byte ASCII_XOFF = 0x13;
    private static final int READ_TIMEOUT_MS = 150;
    private static final int WRITE_TIMEOUT_MS = 1500;
    private static final long XOFF_POLL_MS = 20;

    public interface Events {
        void send(SerialSession session, String state);
    }

    public interface StreamEndpoint extends Closeable {
        InputStream input();

        OutputStream output();

        @Override
        void close();
    }

    public final String handle;
    public final long generation;
    public final int ownerUid;

    private final StreamEndpoint hostEndpoint;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private final AtomicBoolean hostRequestedStop = new AtomicBoolean(false);
    private final AtomicBoolean ended = new AtomicBoolean(false);
    private final AtomicLong sequence = new AtomicLong();
    private final Object xoffMonitor = new Object();

    private volatile UsbSerialDriver activeDriver;
    private volatile String boundDeviceName = "";
    private volatile Events eventSink;
    private volatile Runnable onEndCallback;
    private volatile boolean softwareXonXoff;
    private volatile boolean txPausedByPeer;
    private volatile Thread rxThread;
    private volatile Thread txThread;

    public SerialSession(
            String handle, long generation, int ownerUid, StreamEndpoint hostEndpoint) {
        this.handle = Objects.requireNonNull(handle);
        this.generation = generation;
        this.ownerUid = ownerUid;
        this.hostEndpoint = Objects.requireNonNull(hostEndpoint);
    }

    public static SerialSession fromParcelFd(
            String handle, long generation, int ownerUid, ParcelFileDescriptor hostStream) {
        Objects.requireNonNull(hostStream, "缺少宿主数据流");
        return new SerialSession(
                handle,
                generation,
                ownerUid,
                new StreamEndpoint() {
                    private final InputStream in =
                            new FileInputStream(hostStream.getFileDescriptor());
                    private final OutputStream out =
                            new FileOutputStream(hostStream.getFileDescriptor());
                    private final AtomicBoolean closed = new AtomicBoolean(false);

                    @Override
                    public InputStream input() {
                        return in;
                    }

                    @Override
                    public OutputStream output() {
                        return out;
                    }

                    @Override
                    public void close() {
                        if (!closed.compareAndSet(false, true)) return;
                        try {
                            Os.shutdown(hostStream.getFileDescriptor(), OsConstants.SHUT_RDWR);
                        } catch (ErrnoException ignored) {
                            // 已断
                        }
                        try {
                            in.close();
                        } catch (IOException ignored) {
                        }
                        try {
                            out.close();
                        } catch (IOException ignored) {
                        }
                        try {
                            hostStream.close();
                        } catch (IOException ignored) {
                        }
                    }
                });
    }

    public long nextSequence() {
        return sequence.incrementAndGet();
    }

    public String boundDeviceName() {
        return boundDeviceName;
    }

    public void start(
            UsbSerialDriver driver,
            SerialConfig config,
            String banner,
            Events events,
            Runnable onEnd)
            throws IOException {
        Objects.requireNonNull(driver, "缺少串口驱动");
        Objects.requireNonNull(config, "缺少串口配置");
        Objects.requireNonNull(events, "缺少事件回调");
        Objects.requireNonNull(onEnd, "缺少结束回调");

        driver.open(config);
        this.activeDriver = driver;
        this.boundDeviceName = driver.deviceName();
        this.eventSink = events;
        this.onEndCallback = onEnd;
        this.softwareXonXoff =
                config.flowControl == SerialConfig.FlowControl.XON_XOFF
                        && !driver.handlesSoftwareFlowInHardware();
        this.running.set(true);

        events.send(this, "active");

        String safeBanner = banner == null ? "" : banner;
        Thread rx = new Thread(() -> pumpSerialToHost(driver, safeBanner), "serial-rx-" + handle);
        Thread tx = new Thread(() -> pumpHostToSerial(driver), "serial-tx-" + handle);
        this.rxThread = rx;
        this.txThread = tx;
        rx.start();
        tx.start();
    }

    private void pumpSerialToHost(UsbSerialDriver driver, String banner) {
        byte[] raw = new byte[4096];
        byte[] filtered = new byte[4096];
        OutputStream out = hostEndpoint.output();
        try {
            if (!banner.isEmpty()) {
                synchronized (out) {
                    out.write(banner.getBytes(StandardCharsets.UTF_8));
                    out.flush();
                }
            }
            while (running.get()) {
                int n = driver.read(raw, READ_TIMEOUT_MS);
                if (n <= 0) {
                    continue;
                }
                int toWrite;
                byte[] payload;
                if (softwareXonXoff) {
                    toWrite = filterSoftwareFlowBytes(raw, n, filtered);
                    payload = filtered;
                } else {
                    toWrite = n;
                    payload = raw;
                }
                if (toWrite > 0) {
                    synchronized (out) {
                        out.write(payload, 0, toWrite);
                        out.flush();
                    }
                }
            }
        } catch (UsbDisconnectedException e) {
            finishWithFailure("failed:usb-detached", "\r\n\u001b[31m[串口已断开：USB 适配器已拔出]\u001b[0m\r\n");
            return;
        } catch (IOException e) {
            if (running.get() && !hostRequestedStop.get()) {
                finishWithFailure(
                        "failed:usb-io-error",
                        "\r\n\u001b[31m[串口传输中断：" + sanitizeShort(e.getMessage()) + "]\u001b[0m\r\n");
                return;
            }
        }
        if (hostRequestedStop.get()) {
            finishCleanly();
        }
    }

    private int filterSoftwareFlowBytes(byte[] src, int len, byte[] dst) {
        int count = 0;
        for (int i = 0; i < len; i++) {
            byte b = src[i];
            if (b == ASCII_XOFF) {
                synchronized (xoffMonitor) {
                    txPausedByPeer = true;
                }
            } else if (b == ASCII_XON) {
                synchronized (xoffMonitor) {
                    txPausedByPeer = false;
                    xoffMonitor.notifyAll();
                }
            } else {
                dst[count++] = b;
            }
        }
        return count;
    }

    private void pumpHostToSerial(UsbSerialDriver driver) {
        byte[] buffer = new byte[4096];
        InputStream in = hostEndpoint.input();
        try {
            int n;
            while (running.get() && (n = in.read(buffer)) >= 0) {
                if (n == 0) continue;
                if (softwareXonXoff) {
                    awaitPeerXon();
                }
                if (!running.get()) break;
                driver.write(buffer, 0, n, WRITE_TIMEOUT_MS);
            }
        } catch (UsbDisconnectedException e) {
            finishWithFailure("failed:usb-detached", "\r\n\u001b[31m[串口已断开：USB 适配器已拔出]\u001b[0m\r\n");
            return;
        } catch (IOException e) {
            if (running.get() && !hostRequestedStop.get()) {
                finishWithFailure(
                        "failed:usb-io-error",
                        "\r\n\u001b[31m[串口发送失败：" + sanitizeShort(e.getMessage()) + "]\u001b[0m\r\n");
                return;
            }
        }
        // 宿主关掉了它那一端的 socketpair（读到 EOF）或调用了 closeSession。
        stopFromHost();
    }

    private void awaitPeerXon() {
        synchronized (xoffMonitor) {
            while (running.get() && txPausedByPeer) {
                try {
                    xoffMonitor.wait(XOFF_POLL_MS);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return;
                }
            }
        }
    }

    /**
     * 收到系统 {@code ACTION_USB_DEVICE_DETACHED} 广播时立即调用：如实结束会话，不假装还连着。
     */
    public void onAdapterDetached() {
        finishWithFailure("failed:usb-detached", "\r\n\u001b[31m[串口已断开：USB 适配器已拔出]\u001b[0m\r\n");
    }

    /**
     * 串口链路本身没有带外窗口大小控制帧（向物理 UART 注入转义序列会破坏 U-Boot / 交换机控制台输入），
     * 因此不往串口线发额外字节，仅按契约向宿主确认新尺寸。
     */
    public void resize(int cols, int rows) {
        Events sink = eventSink;
        if (sink != null && running.get() && !ended.get()) {
            sink.send(this, "resized:" + cols + "x" + rows);
        }
    }

    public void stopFromHost() {
        hostRequestedStop.set(true);
        finishCleanly();
    }

    public void abandon() {
        running.set(false);
        wakeXoffWaiters();
        UsbSerialDriver d = activeDriver;
        if (d != null) {
            d.close();
        }
        hostEndpoint.close();
    }

    private void finishCleanly() {
        if (!ended.compareAndSet(false, true)) return;
        running.set(false);
        wakeXoffWaiters();
        UsbSerialDriver d = activeDriver;
        if (d != null) {
            d.close();
        }
        Events sink = eventSink;
        if (sink != null) {
            sink.send(this, "closed");
        }
        hostEndpoint.close();
        Runnable cb = onEndCallback;
        if (cb != null) {
            cb.run();
        }
    }

    private void finishWithFailure(String failureState, String terminalNotice) {
        if (!ended.compareAndSet(false, true)) return;
        running.set(false);
        wakeXoffWaiters();

        if (terminalNotice != null && !terminalNotice.isEmpty()) {
            OutputStream out = hostEndpoint.output();
            try {
                synchronized (out) {
                    out.write(terminalNotice.getBytes(StandardCharsets.UTF_8));
                    out.flush();
                }
            } catch (IOException ignored) {
                // 宿主流若已关则忽略
            }
        }

        UsbSerialDriver d = activeDriver;
        if (d != null) {
            d.close();
        }

        // 先通过 Binder 回报具体失败原因（如 failed:usb-detached），再关闭 socketpair，
        // 确保宿主精确记下拔出原因而不是只看到无原因的 EOF 中断（X09 / R48）。
        Events sink = eventSink;
        if (sink != null) {
            sink.send(this, failureState);
        }
        hostEndpoint.close();

        Thread rx = rxThread;
        Thread tx = txThread;
        if (rx != null && rx != Thread.currentThread()) rx.interrupt();
        if (tx != null && tx != Thread.currentThread()) tx.interrupt();

        Runnable cb = onEndCallback;
        if (cb != null) {
            cb.run();
        }
    }

    private void wakeXoffWaiters() {
        synchronized (xoffMonitor) {
            txPausedByPeer = false;
            xoffMonitor.notifyAll();
        }
    }

    private static String sanitizeShort(String msg) {
        if (msg == null || msg.trim().isEmpty()) return "USB I/O 错误";
        String clean = msg.replace('\r', ' ').replace('\n', ' ').trim();
        return clean.length() > 80 ? clean.substring(0, 80) : clean;
    }
}
