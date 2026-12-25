// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.localshell;

import java.io.IOException;

/**
 * 本地 Shell 插件的 JNI PTY 桥（R47）。
 *
 * <p>原生层固定只允许 {@code execve("/system/bin/sh", {"sh", "-i", NULL}, envp)}，
 * 且子进程必须在进入插件沙箱目录后才启动。
 */
final class LocalShellPty {
    static {
        System.loadLibrary("localshellpty");
    }

    private LocalShellPty() {}

    /**
     * 打开 {@code /dev/ptmx} 并在独立进程组中启动 {@code /system/bin/sh -i}。
     *
     * @return {@code int[]{pid, masterFd}}
     */
    static native int[] spawn(String cwd, String[] env, int rows, int cols) throws IOException;

    /** 更新 PTY 终端行列数，内核会向前台进程组发送 {@code SIGWINCH}。 */
    static native void setWindowSize(int masterFd, int rows, int cols);

    /** 向 {@code setsid()} 建立的整个会话进程组 {@code -pid} 发送信号，避免后台留下孤儿子进程。 */
    static native void signalProcessGroup(int pid, int sig);

    /** 等待子进程退出；若被信号终止则返回 {@code 128 + sig}。 */
    static native int waitFor(int pid) throws IOException;
}
