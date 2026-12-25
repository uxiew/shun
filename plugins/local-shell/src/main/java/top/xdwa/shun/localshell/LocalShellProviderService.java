// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.localshell;

import android.app.Service;
import android.content.Intent;
import android.content.SharedPreferences;
import android.os.Binder;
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
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.concurrent.atomic.AtomicLong;

import top.xdwa.shun.plugin.v1.CallerVerifier;
import top.xdwa.shun.plugin.v1.IShunHost;
import top.xdwa.shun.plugin.v1.IShunProvider;
import top.xdwa.shun.plugin.v1.PluginContract;
import top.xdwa.shun.plugin.v1.ProviderSessions;

/**
 * 本地 Shell 终端插件服务（R47）：
 * <ul>
 *   <li>每个 AIDL 方法首行通过 {@link CallerVerifier#requireTrustedCaller()} 核对调用方 UID 与签名证书；
 *   <li>会话仅在插件自身私有目录（{@code getFilesDir()/home}、{@code getCacheDir()/tmp}）内运行 {@code /system/bin/sh -i}，
 *       不接收宿主的任何主机地址、密码、私钥或保险库数据；
 *   <li>宿主进程退出时通过 {@code linkToDeath} 自动回收全部会话子进程组。
 * </ul>
 */
public final class LocalShellProviderService extends Service {
    static final String TAG = "ShunLocalShell";
    static final String PREFS = "shun_local_shell_prefs";
    static final String KEY_SHOW_BANNER = "show_banner";
    static final String KEY_LOCALE = "locale";
    static final String KEY_SUBDIR = "startup_subdir";

    private static final int MAX_SESSIONS = 4;

    private CallerVerifier verifier;
    private final ProviderSessions<LocalShellSession> sessions = new ProviderSessions<>(MAX_SESSIONS);
    private final AtomicLong providerSequence = new AtomicLong();
    private volatile IShunHost host;
    private volatile IBinder.DeathRecipient hostDeath;

    @Override
    public void onCreate() {
        super.onCreate();
        String[] digests = getString(R.string.shun_trusted_host_sha256).split(",");
        verifier = new CallerVerifier(
                this,
                getString(R.string.shun_trusted_host_package),
                new HashSet<>(Arrays.asList(digests)));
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

    private final IShunProvider.Stub stub = new IShunProvider.Stub() {
        @Override
        public String handshake(int hostApiMajor, int hostApiMinor, IShunHost callback) {
            int uid = requireHost("handshake");
            if (hostApiMajor != PluginContract.HOST_API_MAJOR) {
                throw new IllegalStateException("本地 Shell 插件只支持宿主 API "
                        + PluginContract.HOST_API_MAJOR + ".x，宿主是 "
                        + hostApiMajor + "." + hostApiMinor);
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

            LocalShellEnvironment env;
            try {
                env = loadEnvironment();
            } catch (IOException | RuntimeException e) {
                closeQuietly(stream);
                throw new IllegalStateException("准备插件沙箱目录失败：" + e.getMessage());
            }

            LocalShellSession session = new LocalShellSession(handle, generation, uid, stream);
            try {
                sessions.open(handle, uid, generation, session);
            } catch (RuntimeException e) {
                session.abandon();
                throw e;
            }
            try {
                session.start(
                        env,
                        cols,
                        rows,
                        LocalShellProviderService.this::sendSessionEvent,
                        () -> sessions.drop(handle));
            } catch (IOException | RuntimeException e) {
                sessions.drop(handle);
                session.abandon();
                Log.w(TAG, "会话 " + handle + " 启动 /system/bin/sh 失败：" + e.getMessage());
                throw new IllegalStateException("启动本地 Shell 失败：" + e.getMessage());
            }
        }

        @Override
        public void resizeSession(String handle, long generation, int cols, int rows) {
            int uid = requireHost("resizeSession");
            if (cols < 1 || rows < 1 || cols > 1000 || rows > 1000) {
                throw new IllegalArgumentException("窗口尺寸越界");
            }
            LocalShellSession session = sessions.require(handle, uid, generation);
            session.resize(cols, rows);
            sendSessionEvent(session, "resized:" + cols + "x" + rows);
        }

        @Override
        public void closeSession(String handle, long generation) {
            int uid = requireHost("closeSession");
            LocalShellSession session = sessions.remove(handle, uid, generation);
            if (session != null) {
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
            throw new UnsupportedOperationException("本地 Shell 插件不提供 Mosh 会话");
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
            throw new UnsupportedOperationException("本地 Shell 插件不提供内嵌远程桌面会话");
        }

        @Override
        public void resizeSurfaceSession(
                String handle,
                long generation,
                int widthPx,
                int heightPx,
                int densityDpi) {
            requireHost("resizeSurfaceSession");
            throw new UnsupportedOperationException("本地 Shell 插件不提供内嵌远程桌面会话");
        }

        @Override
        public void closeSurfaceSession(String handle, long generation) {
            requireHost("closeSurfaceSession");
        }
    };

    private LocalShellEnvironment loadEnvironment() throws IOException {
        long identity = Binder.clearCallingIdentity();
        try {
            SharedPreferences prefs = getSharedPreferences(PREFS, MODE_PRIVATE);
            boolean showBanner = prefs.getBoolean(KEY_SHOW_BANNER, true);
            String locale = prefs.getString(KEY_LOCALE, LocalShellEnvironment.DEFAULT_LOCALE);
            String subdir = prefs.getString(KEY_SUBDIR, "");
            return LocalShellEnvironment.prepare(
                    getFilesDir(),
                    getCacheDir(),
                    subdir,
                    locale,
                    showBanner);
        } finally {
            Binder.restoreCallingIdentity(identity);
        }
    }

    private void watchHost(IShunHost callback, int hostUid) {
        IShunHost previous = host;
        IBinder.DeathRecipient previousDeath = hostDeath;
        if (previous != null && previousDeath != null) {
            previous.asBinder().unlinkToDeath(previousDeath, 0);
        }
        IBinder.DeathRecipient death = () -> {
            List<LocalShellSession> dead = sessions.dropOwner(hostUid);
            for (LocalShellSession session : dead) {
                session.stopFromHost();
            }
            host = null;
            Log.w(TAG, "宿主已退出，回收 " + dead.size() + " 个本地 Shell 会话");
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

    private void sendSessionEvent(LocalShellSession session, String state) {
        IShunHost callback = host;
        if (callback == null) return;
        try {
            callback.onSessionEvent(
                    session.handle,
                    session.generation,
                    session.nextSequence(),
                    state);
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
