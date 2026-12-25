// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.localshell;

import android.os.ParcelFileDescriptor;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.util.Log;

import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 一个本地 Shell 会话 = 一个运行在插件自身沙箱目录内的 {@code /system/bin/sh -i} 子进程组 + 它的 PTY（R47）。
 *
 * <p>宿主给的 {@code socketpair} 一端与 PTY 主端双向搬运原始字节；宿主关闭会话或进程退出时，
 * 先对整个负进程组发 {@code SIGHUP}，超时未退再发 {@code SIGKILL}。
 */
final class LocalShellSession {
    private static final String TAG = "ShunLocalShell";
    private static final int SIGHUP = 1;
    private static final int SIGKILL = 9;
    private static final long KILL_AFTER_MS = 1500;

    interface Events {
        void send(LocalShellSession session, String state);
    }

    final String handle;
    final long generation;
    final int ownerUid;
    private final ParcelFileDescriptor hostStream;
    private final AtomicBoolean stopping = new AtomicBoolean();
    private final AtomicBoolean hostRequestedStop = new AtomicBoolean();
    private final AtomicBoolean ended = new AtomicBoolean();
    private final AtomicLong sequence = new AtomicLong();
    private volatile ParcelFileDescriptor master;
    private volatile int pid = -1;
    private volatile boolean exited;

    LocalShellSession(String handle, long generation, int ownerUid, ParcelFileDescriptor hostStream) {
        this.handle = handle;
        this.generation = generation;
        this.ownerUid = ownerUid;
        this.hostStream = hostStream;
    }

    long nextSequence() {
        return sequence.incrementAndGet();
    }

    void start(
            LocalShellEnvironment environment,
            int cols,
            int rows,
            Events events,
            Runnable onEnd) throws IOException {
        int[] spawned = LocalShellPty.spawn(
                environment.workingDir.getPath(),
                environment.toEnvArray(),
                rows,
                cols);
        pid = spawned[0];
        master = ParcelFileDescriptor.adoptFd(spawned[1]);
        Log.i(TAG, "会话 " + handle + " 本地 sh pid=" + pid);
        events.send(this, "active");

        String banner = environment.welcomeBanner(cols, rows);
        Thread output = new Thread(() -> pumpOutput(banner), "localshell-out-" + handle);
        Thread input = new Thread(this::pumpInput, "localshell-in-" + handle);
        output.start();
        input.start();
        new Thread(() -> reap(output, events, onEnd), "localshell-reap-" + handle).start();
    }

    private void pumpOutput(String banner) {
        byte[] buffer = new byte[16 * 1024];
        try (FileInputStream in = new FileInputStream(master.getFileDescriptor());
             FileOutputStream out = new FileOutputStream(hostStream.getFileDescriptor())) {
            if (!banner.isEmpty()) {
                out.write(banner.getBytes(StandardCharsets.UTF_8));
            }
            int n;
            while ((n = in.read(buffer)) >= 0) {
                out.write(buffer, 0, n);
            }
        } catch (IOException ignored) {
            // 子进程退出后 PTY 主端读到 EIO，或宿主关掉了 socketpair
        }
    }

    private void pumpInput() {
        byte[] buffer = new byte[16 * 1024];
        try (FileInputStream in = new FileInputStream(hostStream.getFileDescriptor());
             FileOutputStream out = new FileOutputStream(master.getFileDescriptor())) {
            int n;
            while ((n = in.read(buffer)) >= 0) {
                out.write(buffer, 0, n);
            }
        } catch (IOException ignored) {
            // 宿主断开或 PTY 已关
        }
        stopFromHost();
    }

    private void reap(Thread output, Events events, Runnable onEnd) {
        int code;
        try {
            code = LocalShellPty.waitFor(pid);
        } catch (IOException e) {
            code = -1;
        }
        exited = true;
        try {
            output.join(1500);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }
        closeQuietly(master);
        shutdownAndClose(hostStream);
        Log.i(TAG, "会话 " + handle + " 本地 sh 退出 code=" + code);
        if (ended.compareAndSet(false, true)) {
            // 用户敲 exit(0) 或宿主主动关闭会话触发的 SIGHUP(129)/SIGKILL(137) 均按 closed 回报，
            // 让宿主在 closeSession 时能正常收到已停止确认；非预期崩溃或非 0 退出码如实报 failed:exit-N。
            boolean clean = code == 0
                    || (hostRequestedStop.get() && (code == 128 + SIGHUP || code == 128 + SIGKILL));
            events.send(this, clean ? "closed" : "failed:exit-" + code);
            onEnd.run();
        }
    }

    void resize(int cols, int rows) {
        ParcelFileDescriptor m = master;
        if (m != null) {
            LocalShellPty.setWindowSize(m.getFd(), rows, cols);
        }
    }

    void stopFromHost() {
        hostRequestedStop.set(true);
        if (!stopping.compareAndSet(false, true)) return;
        int p = pid;
        if (p <= 0 || exited) return;
        LocalShellPty.signalProcessGroup(p, SIGHUP);
        Thread killer = new Thread(() -> {
            try {
                Thread.sleep(KILL_AFTER_MS);
            } catch (InterruptedException ignored) {
                return;
            }
            if (!exited) {
                Log.w(TAG, "会话 " + handle + " 的进程组 " + KILL_AFTER_MS + " ms 未退出，发 SIGKILL");
                LocalShellPty.signalProcessGroup(p, SIGKILL);
            }
        }, "localshell-kill-" + handle);
        killer.setDaemon(true);
        killer.start();
    }

    void abandon() {
        shutdownAndClose(hostStream);
    }

    private static void shutdownAndClose(ParcelFileDescriptor fd) {
        if (fd == null) return;
        try {
            Os.shutdown(fd.getFileDescriptor(), OsConstants.SHUT_RDWR);
        } catch (ErrnoException ignored) {
            // 已断
        }
        closeQuietly(fd);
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
