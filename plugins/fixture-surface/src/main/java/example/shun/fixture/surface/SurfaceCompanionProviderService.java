// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package example.shun.fixture.surface;

import android.app.Service;
import android.content.Intent;
import android.graphics.Canvas;
import android.graphics.Color;
import android.os.Binder;
import android.os.Bundle;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import android.os.RemoteException;
import android.view.Surface;

import java.io.ByteArrayOutputStream;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

import top.xdwa.shun.plugin.v1.CallerVerifier;
import top.xdwa.shun.plugin.v1.IShunHost;
import top.xdwa.shun.plugin.v1.IShunProvider;
import top.xdwa.shun.plugin.v1.PluginContract;
import top.xdwa.shun.plugin.v1.ProviderSessions;

/**
 * {@link IShunProvider} v1.1 内嵌远程桌面伴生插件参考骨架（ADR-16 §2.1 & §4.3）。
 *
 * <p>关键安全与隔离不变量：
 * <ul>
 *   <li>APK 清单不申请 {@code INTERNET} 权限，彻底阻断伴生进程私自外联，仅消费宿主移交的 {@code tunnelStream}；</li>
 *   <li>每个 AIDL 事务首行调用 {@link CallerVerifier#requireTrustedCaller()} 校验宿主包名与签名证书；</li>
 *   <li>{@code ephemeralSecret} 复制进当次握手缓冲后立即在 {@code finally} 中 {@code Arrays.fill(..., 0)} 清零；</li>
 *   <li>宿主进程退出（{@code linkToDeath}）或调用 {@code closeSurfaceSession} 时立即停帧并释放 {@link Surface}。</li>
 * </ul>
 */
public final class SurfaceCompanionProviderService extends Service {
    private CallerVerifier verifier;
    private final ProviderSessions<ActiveSurfaceSession> sessions = new ProviderSessions<>(8);
    private volatile IShunHost host;

    @Override
    public void onCreate() {
        super.onCreate();
        verifier = new CallerVerifier(
                this,
                getString(R.string.shun_trusted_host_package),
                Collections.singleton(getString(R.string.shun_trusted_host_sha256)));
    }

    @Override
    public IBinder onBind(Intent intent) {
        return stub;
    }

    private final IShunProvider.Stub stub = new IShunProvider.Stub() {
        @Override
        public String handshake(int hostApiMajor, int hostApiMinor, IShunHost callback) {
            int uid = verifier.requireTrustedCaller();
            if (hostApiMajor != PluginContract.HOST_API_MAJOR || hostApiMinor < 1) {
                throw new IllegalStateException("伴生画面插件要求宿主 API >= 1.1");
            }
            if (callback != null) {
                host = callback;
                watchHostDeath(callback, uid);
            }
            return readDescriptor();
        }

        @Override
        public long ping(long nonce) {
            verifier.requireTrustedCaller();
            return nonce;
        }

        @Override
        public void openSession(String handle, long generation, int cols, int rows, ParcelFileDescriptor stream) {
            verifier.requireTrustedCaller();
            closeQuietly(stream);
            throw new UnsupportedOperationException("画面伴生插件不提供终端会话");
        }

        @Override
        public void resizeSession(String handle, long generation, int cols, int rows) {
            verifier.requireTrustedCaller();
            throw new UnsupportedOperationException("画面伴生插件不提供终端会话");
        }

        @Override
        public void closeSession(String handle, long generation) {
            verifier.requireTrustedCaller();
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
                verifier.requireTrustedCaller();
            } finally {
                if (printableKey != null) Arrays.fill(printableKey, (byte) 0);
                closeQuietly(stream);
            }
            throw new UnsupportedOperationException("画面伴生插件不提供 Mosh 会话");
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
            int uid;
            byte[] copiedSecret = null;
            try {
                uid = verifier.requireTrustedCaller();
                if (outputSurface == null || tunnelStream == null || controlStream == null || options == null) {
                    throw new IllegalArgumentException("画面会话参数缺失");
                }
                int widthPx = options.getInt(PluginContract.SURFACE_OPT_WIDTH_PX, 0);
                int heightPx = options.getInt(PluginContract.SURFACE_OPT_HEIGHT_PX, 0);
                int densityDpi = options.getInt(PluginContract.SURFACE_OPT_DENSITY_DPI, 160);
                if (widthPx <= 0 || heightPx <= 0 || densityDpi < 60) {
                    throw new IllegalArgumentException("画面几何参数越界");
                }
                if (ephemeralSecret != null && ephemeralSecret.length > 0) {
                    copiedSecret = Arrays.copyOf(ephemeralSecret, ephemeralSecret.length);
                }
                ActiveSurfaceSession session = new ActiveSurfaceSession(
                        handle,
                        generation,
                        outputSurface,
                        tunnelStream,
                        controlStream,
                        widthPx,
                        heightPx);
                try {
                    sessions.open(handle, uid, generation, session);
                } catch (RuntimeException e) {
                    session.close();
                    throw e;
                }
                // 模拟握手消费口令后立即销毁会话内存拷贝
                if (copiedSecret != null) {
                    Arrays.fill(copiedSecret, (byte) 0);
                    copiedSecret = null;
                }
                session.start();
            } finally {
                if (ephemeralSecret != null) Arrays.fill(ephemeralSecret, (byte) 0);
                if (copiedSecret != null) Arrays.fill(copiedSecret, (byte) 0);
            }
        }

        @Override
        public void resizeSurfaceSession(
                String handle,
                long generation,
                int widthPx,
                int heightPx,
                int densityDpi) {
            int uid = verifier.requireTrustedCaller();
            ActiveSurfaceSession session = sessions.require(handle, uid, generation);
            session.resize(widthPx, heightPx);
        }

        @Override
        public void closeSurfaceSession(String handle, long generation) {
            int uid = verifier.requireTrustedCaller();
            ActiveSurfaceSession session = sessions.remove(handle, uid, generation);
            if (session != null) {
                session.close();
            }
        }
    };

    private void emitSessionEvent(ActiveSurfaceSession session, String state) {
        IShunHost callback = host;
        if (callback == null) return;
        try {
            callback.onSessionEvent(session.handle, session.generation, session.nextSequence(), state);
        } catch (RemoteException ignored) {
            // 宿主已退出
        }
    }

    private void watchHostDeath(IShunHost callback, int hostUid) {
        try {
            callback.asBinder().linkToDeath(() -> {
                List<ActiveSurfaceSession> dead = sessions.dropOwner(hostUid);
                for (ActiveSurfaceSession session : dead) {
                    session.close();
                }
                host = null;
            }, 0);
        } catch (RemoteException ignored) {
            // 宿主在握手途中退出
        }
    }

    private String readDescriptor() {
        long identity = Binder.clearCallingIdentity();
        try (InputStream in = getResources().openRawResource(R.raw.shun_plugin)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] chunk = new byte[4096];
            int n;
            while ((n = in.read(chunk)) >= 0) out.write(chunk, 0, n);
            return new String(out.toByteArray(), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new IllegalStateException("读不出伴生插件描述符");
        } finally {
            Binder.restoreCallingIdentity(identity);
        }
    }

    private static void closeQuietly(ParcelFileDescriptor fd) {
        if (fd == null) return;
        try {
            fd.close();
        } catch (IOException ignored) {
        }
    }

    private final class ActiveSurfaceSession {
        final String handle;
        final long generation;
        private final Surface surface;
        private final ParcelFileDescriptor tunnelFd;
        private final ParcelFileDescriptor controlFd;
        private final AtomicLong seq = new AtomicLong(0);
        private final AtomicBoolean closed = new AtomicBoolean(false);
        private volatile int widthPx;
        private volatile int heightPx;

        ActiveSurfaceSession(
                String handle,
                long generation,
                Surface surface,
                ParcelFileDescriptor tunnelFd,
                ParcelFileDescriptor controlFd,
                int widthPx,
                int heightPx) {
            this.handle = handle;
            this.generation = generation;
            this.surface = surface;
            this.tunnelFd = tunnelFd;
            this.controlFd = controlFd;
            this.widthPx = widthPx;
            this.heightPx = heightPx;
        }

        long nextSequence() {
            return seq.incrementAndGet();
        }

        void start() {
            paintFrame();
            emitSessionEvent(this, "active");
            sendGeometryControlFrame(widthPx, heightPx);
            Thread controlReader = new Thread(this::readControlLoop, "surface-ctrl-" + handle);
            controlReader.setDaemon(true);
            controlReader.start();
        }

        void resize(int nextW, int nextH) {
            if (closed.get() || nextW <= 0 || nextH <= 0) return;
            this.widthPx = nextW;
            this.heightPx = nextH;
            paintFrame();
            sendGeometryControlFrame(nextW, nextH);
            emitSessionEvent(this, "resized:" + nextW + "x" + nextH);
        }

        private void paintFrame() {
            if (closed.get() || !surface.isValid()) return;
            try {
                Canvas canvas = surface.lockCanvas(null);
                canvas.drawColor(Color.rgb(0x16, 0x24, 0x38));
                surface.unlockCanvasAndPost(canvas);
            } catch (RuntimeException ignored) {
                // Surface 已被宿主释放
            }
        }

        private void sendGeometryControlFrame(int w, int h) {
            if (closed.get()) return;
            ByteBuffer frame = ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN);
            frame.put((byte) 0x81); // DesktopControlFrameType.remoteGeometryChanged
            frame.put((byte) 0x00);
            frame.putShort((short) 8);
            frame.putShort((short) (w & 0xffff));
            frame.putShort((short) (h & 0xffff));
            frame.putShort((short) 0);
            frame.putShort((short) 0);
            try {
                new FileOutputStream(controlFd.getFileDescriptor()).write(frame.array());
            } catch (IOException ignored) {
            }
        }

        private void readControlLoop() {
            byte[] header = new byte[4];
            try (FileInputStream in = new FileInputStream(controlFd.getFileDescriptor())) {
                while (!closed.get()) {
                    if (!readFully(in, header, 4)) break;
                    int len = ((header[2] & 0xff) | ((header[3] & 0xff) << 8));
                    if (len > 0) {
                        byte[] payload = new byte[len];
                        if (!readFully(in, payload, len)) break;
                    }
                }
            } catch (IOException ignored) {
            } finally {
                close();
            }
        }

        private boolean readFully(InputStream in, byte[] buf, int count) throws IOException {
            int off = 0;
            while (off < count) {
                int n = in.read(buf, off, count - off);
                if (n < 0) return false;
                off += n;
            }
            return true;
        }

        void close() {
            if (!closed.compareAndSet(false, true)) return;
            closeQuietly(controlFd);
            closeQuietly(tunnelFd);
            try {
                surface.release();
            } catch (RuntimeException ignored) {
            }
            sessions.drop(handle);
            emitSessionEvent(this, "closed");
        }
    }
}
