// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.serial;

import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.hardware.usb.UsbDevice;
import android.hardware.usb.UsbManager;
import android.os.Binder;
import android.os.Build;
import android.os.Bundle;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import android.os.RemoteException;
import android.util.Log;
import android.view.Surface;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.atomic.AtomicLong;

import top.xdwa.shun.plugin.v1.CallerVerifier;
import top.xdwa.shun.plugin.v1.IShunHost;
import top.xdwa.shun.plugin.v1.IShunProvider;
import top.xdwa.shun.plugin.v1.PluginContract;
import top.xdwa.shun.plugin.v1.ProviderSessions;

/**
 * 串口 / USB 终端插件服务（R48）：
 * <ul>
 *   <li>每个 AIDL 方法首行通过 {@link CallerVerifier#requireTrustedCaller()} 核对调用方 UID 与签名证书；
 *   <li>USB 设备枚举、系统 USB 权限校验与四种芯片协议驱动（CDC-ACM / FTDI / CP210x / CH34x）全部由插件自己处理，主 App 不拿任何 USB 串口权限；
 *   <li>动态监听 {@link UsbManager#ACTION_USB_DEVICE_DETACHED}，一旦拔出适配器立即调用 {@link SerialSession#onAdapterDetached()}，
 *       向宿主回报 {@code failed:usb-detached} 并关闭流，绝不假装还连着。
 * </ul>
 */
public final class SerialProviderService extends Service {
    static final String TAG = "ShunSerial";
    static final String PREFS = "shun_serial_prefs";
    private static final int MAX_SESSIONS = 2;

    private CallerVerifier verifier;
    private final ProviderSessions<SerialSession> sessions = new ProviderSessions<>(MAX_SESSIONS);
    private final Set<SerialSession> activeSessions = new CopyOnWriteArraySet<>();
    private final AtomicLong providerSequence = new AtomicLong();
    private volatile IShunHost host;
    private volatile IBinder.DeathRecipient hostDeath;
    private boolean detachReceiverRegistered;

    private final BroadcastReceiver detachReceiver =
            new BroadcastReceiver() {
                @Override
                public void onReceive(Context context, Intent intent) {
                    if (intent == null
                            || !UsbManager.ACTION_USB_DEVICE_DETACHED.equals(intent.getAction())) {
                        return;
                    }
                    UsbDevice detached = UsbPermissionReceiver.extractUsbDevice(intent);
                    if (detached == null) return;
                    String detachedName = detached.getDeviceName();
                    for (SerialSession session : new ArrayList<>(activeSessions)) {
                        if (detachedName.equals(session.boundDeviceName())) {
                            Log.w(
                                    TAG,
                                    "USB 适配器 "
                                            + detachedName
                                            + " 已拔出，立即结束会话 "
                                            + session.handle);
                            session.onAdapterDetached();
                        }
                    }
                }
            };

    @Override
    public void onCreate() {
        super.onCreate();
        String[] digests = getString(R.string.shun_trusted_host_sha256).split(",");
        verifier =
                new CallerVerifier(
                        this,
                        getString(R.string.shun_trusted_host_package),
                        new HashSet<>(Arrays.asList(digests)));

        IntentFilter filter = new IntentFilter(UsbManager.ACTION_USB_DEVICE_DETACHED);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(detachReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(detachReceiver, filter);
        }
        detachReceiverRegistered = true;
    }

    @Override
    public void onDestroy() {
        if (detachReceiverRegistered) {
            detachReceiverRegistered = false;
            try {
                unregisterReceiver(detachReceiver);
            } catch (IllegalArgumentException ignored) {
            }
        }
        for (SerialSession session : new ArrayList<>(activeSessions)) {
            session.stopFromHost();
        }
        activeSessions.clear();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return stub;
    }

    private int requireHost(String method) {
        try {
            return verifier.requireTrustedCaller();
        } catch (SecurityException e) {
            Log.w(TAG, method + " 拒绝：" + e.getMessage());
            throw e;
        }
    }

    private final IShunProvider.Stub stub =
            new IShunProvider.Stub() {
                @Override
                public String handshake(int hostApiMajor, int hostApiMinor, IShunHost callback) {
                    int uid = requireHost("handshake");
                    if (hostApiMajor != PluginContract.HOST_API_MAJOR) {
                        throw new IllegalStateException(
                                "串口 / USB 插件只支持宿主 API "
                                        + PluginContract.HOST_API_MAJOR
                                        + ".x，宿主是 "
                                        + hostApiMajor
                                        + "."
                                        + hostApiMinor);
                    }
                    if (callback == null) {
                        throw new IllegalStateException("宿主没有提供回调接口");
                    }
                    watchHost(callback, uid);
                    providerSequence.set(0);
                    sendProviderEvent("ready");
                    return readDescriptor();
                }

                @Override
                public long ping(long nonce) {
                    requireHost("ping");
                    return nonce;
                }

                @Override
                public void openSession(
                        String handle,
                        long generation,
                        int cols,
                        int rows,
                        ParcelFileDescriptor stream) {
                    int uid = requireHost("openSession");
                    if (stream == null) throw new IllegalArgumentException("缺少数据流");
                    if (cols < 1 || rows < 1 || cols > 1000 || rows > 1000) {
                        closeQuietly(stream);
                        throw new IllegalArgumentException("窗口尺寸越界");
                    }
                    if (host == null) {
                        closeQuietly(stream);
                        throw new IllegalStateException("尚未完成握手");
                    }

                    SerialConfig config;
                    UsbSerialProber.Match match;
                    UsbTransport transport = null;
                    long identity = Binder.clearCallingIdentity();
                    try {
                        config = loadConfig(SerialProviderService.this);
                        List<UsbDeviceInfo> devices =
                                AndroidUsbGateway.snapshotDevices(SerialProviderService.this);
                        match = UsbSerialProber.selectAuthorizedTarget(devices, config.targetDeviceKey);
                        for (SerialSession running : activeSessions) {
                            if (match.device.deviceName.equals(running.boundDeviceName())) {
                                throw new IllegalStateException(
                                        "该 USB 串口设备正在被另一个活动标签占用（"
                                                + match.device.vidPidHex()
                                                + "）");
                            }
                        }
                        transport =
                                AndroidUsbGateway.openTransport(
                                        SerialProviderService.this, match.device.deviceName);
                    } catch (IOException | RuntimeException e) {
                        if (transport != null) transport.close();
                        closeQuietly(stream);
                        throw new IllegalStateException(e.getMessage());
                    } finally {
                        Binder.restoreCallingIdentity(identity);
                    }

                    UsbSerialDriver driver = UsbSerialProber.createDriver(match, transport);
                    SerialSession session =
                            SerialSession.fromParcelFd(handle, generation, uid, stream);
                    try {
                        sessions.open(handle, uid, generation, session);
                        activeSessions.add(session);
                    } catch (RuntimeException e) {
                        driver.close();
                        session.abandon();
                        throw e;
                    }

                    try {
                        session.start(
                                driver,
                                config,
                                config.welcomeBanner(match.device, match),
                                SerialProviderService.this::sendSessionEvent,
                                () -> {
                                    activeSessions.remove(session);
                                    sessions.drop(handle);
                                });
                    } catch (IOException | RuntimeException e) {
                        activeSessions.remove(session);
                        sessions.drop(handle);
                        driver.close();
                        session.abandon();
                        Log.w(TAG, "会话 " + handle + " 打开 USB 串口失败：" + e.getMessage());
                        throw new IllegalStateException("打开 USB 串口失败：" + e.getMessage());
                    }
                }

                @Override
                public void resizeSession(String handle, long generation, int cols, int rows) {
                    int uid = requireHost("resizeSession");
                    if (cols < 1 || rows < 1 || cols > 1000 || rows > 1000) {
                        throw new IllegalArgumentException("窗口尺寸越界");
                    }
                    SerialSession session = sessions.require(handle, uid, generation);
                    session.resize(cols, rows);
                }

                @Override
                public void closeSession(String handle, long generation) {
                    int uid = requireHost("closeSession");
                    SerialSession session = sessions.remove(handle, uid, generation);
                    if (session != null) {
                        activeSessions.remove(session);
                        session.stopFromHost();
                    }
                }

                @Override
                public void openMoshSession(
                        String handle,
                        long generation,
                        int cols,
                        int rows,
                        ParcelFileDescriptor stream,
                        String udpHost,
                        int udpPort,
                        byte[] printableKey) {
                    try {
                        requireHost("openMoshSession");
                    } finally {
                        if (printableKey != null) Arrays.fill(printableKey, (byte) 0);
                        closeQuietly(stream);
                    }
                    throw new UnsupportedOperationException("串口 / USB 插件不提供 Mosh 会话");
                }

                @Override
                public void openSurfaceSession(
                        String handle,
                        long generation,
                        Surface outputSurface,
                        ParcelFileDescriptor tunnelStream,
                        ParcelFileDescriptor controlStream,
                        Bundle options,
                        byte[] ephemeralSecret) {
                    try {
                        requireHost("openSurfaceSession");
                    } finally {
                        if (ephemeralSecret != null) Arrays.fill(ephemeralSecret, (byte) 0);
                        closeQuietly(tunnelStream);
                        closeQuietly(controlStream);
                        if (outputSurface != null) outputSurface.release();
                    }
                    throw new UnsupportedOperationException("串口 / USB 插件不提供内嵌远程桌面会话");
                }

                @Override
                public void resizeSurfaceSession(
                        String handle, long generation, int widthPx, int heightPx, int densityDpi) {
                    requireHost("resizeSurfaceSession");
                    throw new UnsupportedOperationException("串口 / USB 插件不提供内嵌远程桌面会话");
                }

                @Override
                public void closeSurfaceSession(String handle, long generation) {
                    requireHost("closeSurfaceSession");
                }
            };

    static SerialConfig loadConfig(Context context) {
        SharedPreferences prefs = context.getSharedPreferences(PREFS, MODE_PRIVATE);
        Map<String, String> raw = new HashMap<>();
        for (Map.Entry<String, ?> entry : prefs.getAll().entrySet()) {
            Object v = entry.getValue();
            if (v != null) {
                raw.put(entry.getKey(), String.valueOf(v));
            }
        }
        return SerialConfig.fromMap(raw);
    }

    static void saveConfig(Context context, SerialConfig config) {
        SharedPreferences.Editor editor = context.getSharedPreferences(PREFS, MODE_PRIVATE).edit();
        for (Map.Entry<String, String> entry : config.toMap().entrySet()) {
            editor.putString(entry.getKey(), entry.getValue());
        }
        editor.apply();
    }

    private void watchHost(IShunHost callback, int hostUid) {
        IShunHost previous = host;
        IBinder.DeathRecipient previousDeath = hostDeath;
        if (previous != null && previousDeath != null) {
            previous.asBinder().unlinkToDeath(previousDeath, 0);
        }
        IBinder.DeathRecipient death =
                () -> {
                    List<SerialSession> dead = sessions.dropOwner(hostUid);
                    for (SerialSession session : dead) {
                        activeSessions.remove(session);
                        session.stopFromHost();
                    }
                    host = null;
                    Log.w(TAG, "宿主已退出，回收 " + dead.size() + " 个 USB 串口会话");
                };
        try {
            callback.asBinder().linkToDeath(death, 0);
        } catch (RemoteException e) {
            throw new IllegalStateException("宿主在握手途中退出了");
        }
        host = callback;
        hostDeath = death;
    }

    private void sendProviderEvent(String event) {
        IShunHost callback = host;
        if (callback == null) return;
        try {
            callback.onProviderEvent(1, providerSequence.incrementAndGet(), event);
        } catch (RemoteException e) {
            Log.w(TAG, "回报 " + event + " 失败：宿主已不在");
        }
    }

    private void sendSessionEvent(SerialSession session, String state) {
        IShunHost callback = host;
        if (callback == null) return;
        try {
            callback.onSessionEvent(
                    session.handle, session.generation, session.nextSequence(), state);
        } catch (RemoteException e) {
            Log.w(TAG, "回报 " + state + " 失败：宿主已不在");
        }
    }

    private String readDescriptor() {
        long identity = Binder.clearCallingIdentity();
        try (InputStream in = getResources().openRawResource(R.raw.shun_plugin)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] chunk = new byte[4096];
            int n;
            while ((n = in.read(chunk)) >= 0) {
                out.write(chunk, 0, n);
            }
            return new String(out.toByteArray(), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new IllegalStateException("读不出描述符");
        } finally {
            Binder.restoreCallingIdentity(identity);
        }
    }

    private static void closeQuietly(ParcelFileDescriptor fd) {
        if (fd == null) return;
        try {
            fd.close();
        } catch (IOException ignored) {
            // 已关
        }
    }
}
