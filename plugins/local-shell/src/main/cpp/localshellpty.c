// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

// 本地 Shell 独立插件的 PTY / 子进程管理（JNI，R47）。
//
// 安全与隔离约束：
// 1. 可执行文件路径在 C 层硬编码为 "/system/bin/sh"（交互非登录模式 "sh -i"，不读可能篡改 HOME/TMPDIR 的外部登录脚本），
//    不接受任何调用方传入的可执行路径，更不执行可写目录中的二进制（Android W^X 与 AGENTS 约束）。
// 2. 子进程启动前必须成功 chdir 到 Java 层已按 canonicalPath 校验过的插件自身沙箱目录，失败直接 _exit(126)。
// 3. 子进程调用 setsid() 建立独立会话和进程组，并关闭 >= 3 的全部文件描述符，绝不把插件的 Binder 或 socketpair 漏给子进程。
#define _GNU_SOURCE
#include <jni.h>
#include <android/log.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#define TAG "ShunLocalShellPty"
#define MAX_ENV 24
#define SYSTEM_SHELL_PATH "/system/bin/sh"

static void throw_io(JNIEnv *env, const char *what, int err) {
    char msg[160];
    snprintf(msg, sizeof msg, "%s: %s", what, strerror(err));
    jclass cls = (*env)->FindClass(env, "java/io/IOException");
    if (cls) (*env)->ThrowNew(env, cls, msg);
}

static void throw_arg(JNIEnv *env, const char *msg) {
    jclass cls = (*env)->FindClass(env, "java/lang/IllegalArgumentException");
    if (cls) (*env)->ThrowNew(env, cls, msg);
}

// 返回 int[]{pid, masterFd}。
JNIEXPORT jintArray JNICALL
Java_top_xdwa_shun_localshell_LocalShellPty_spawn(
        JNIEnv *env,
        jclass cls,
        jstring jcwd,
        jobjectArray jenv,
        jint rows,
        jint cols) {
    (void) cls;
    if (rows <= 0 || cols <= 0 || rows > 1000 || cols > 1000) {
        throw_arg(env, "窗口尺寸越界");
        return NULL;
    }
    if (jcwd == NULL || jenv == NULL) {
        throw_arg(env, "缺少沙箱目录或环境变量");
        return NULL;
    }
    jsize envc = (*env)->GetArrayLength(env, jenv);
    if (envc < 1 || envc >= MAX_ENV) {
        throw_arg(env, "环境变量个数越界");
        return NULL;
    }

    char *cwd = NULL;
    char *envp[MAX_ENV] = {0};
    int master = -1;
    int ok = 0;
    jintArray result = NULL;

    const char *cwd_utf = (*env)->GetStringUTFChars(env, jcwd, NULL);
    if (cwd_utf == NULL) return NULL;
    cwd = strdup(cwd_utf);
    (*env)->ReleaseStringUTFChars(env, jcwd, cwd_utf);
    if (cwd == NULL || cwd[0] != '/') {
        throw_arg(env, "沙箱工作目录必须是绝对路径");
        goto out;
    }

    for (jsize i = 0; i < envc; i++) {
        jstring item = (jstring) (*env)->GetObjectArrayElement(env, jenv, i);
        if (item == NULL) {
            throw_arg(env, "环境变量项不能为空");
            goto out;
        }
        const char *s = (*env)->GetStringUTFChars(env, item, NULL);
        if (s == NULL) {
            (*env)->DeleteLocalRef(env, item);
            goto out;
        }
        envp[i] = strdup(s);
        (*env)->ReleaseStringUTFChars(env, item, s);
        (*env)->DeleteLocalRef(env, item);
        if (envp[i] == NULL) {
            throw_io(env, "strdup", ENOMEM);
            goto out;
        }
    }

    if (access(SYSTEM_SHELL_PATH, X_OK) != 0) {
        throw_io(env, "access /system/bin/sh", errno);
        goto out;
    }

    master = open("/dev/ptmx", O_RDWR | O_CLOEXEC | O_NOCTTY);
    if (master < 0) {
        throw_io(env, "open /dev/ptmx", errno);
        goto out;
    }
    if (grantpt(master) != 0 || unlockpt(master) != 0) {
        throw_io(env, "grantpt/unlockpt", errno);
        goto out;
    }
    char slave_name[64];
    if (ptsname_r(master, slave_name, sizeof slave_name) != 0) {
        throw_io(env, "ptsname_r", errno);
        goto out;
    }

    struct winsize ws = {
        .ws_row = (unsigned short) rows,
        .ws_col = (unsigned short) cols,
    };
    ioctl(master, TIOCSWINSZ, &ws);

    struct termios tio;
    if (tcgetattr(master, &tio) == 0) {
        tio.c_iflag |= (ICRNL | IXON | IUTF8);
        tio.c_oflag |= (OPOST | ONLCR);
        tio.c_lflag |= (ISIG | ICANON | ECHO | ECHOE | ECHOK | IEXTEN);
        tio.c_cc[VINTR] = 3;      // ^C
        tio.c_cc[VEOF] = 4;       // ^D
        tio.c_cc[VERASE] = 0x7f;  // DEL (Ghostty 默认退格)
        tcsetattr(master, TCSANOW, &tio);
    }

    struct rlimit rl;
    int maxfd = (getrlimit(RLIMIT_NOFILE, &rl) == 0 &&
                 rl.rlim_cur != RLIM_INFINITY &&
                 rl.rlim_cur < 65536)
                ? (int) rl.rlim_cur
                : 4096;

    pid_t pid = fork();
    if (pid < 0) {
        throw_io(env, "fork", errno);
        goto out;
    }
    if (pid == 0) {
        sigset_t all;
        sigfillset(&all);
        sigprocmask(SIG_UNBLOCK, &all, NULL);
        for (int sig = 1; sig < NSIG; sig++) {
            signal(sig, SIG_DFL);
        }
        if (setsid() < 0) _exit(126);
        int slave = open(slave_name, O_RDWR);
        if (slave < 0) _exit(127);
        ioctl(slave, TIOCSCTTY, 0);
        if (dup2(slave, STDIN_FILENO) < 0 ||
            dup2(slave, STDOUT_FILENO) < 0 ||
            dup2(slave, STDERR_FILENO) < 0) {
            _exit(127);
        }
        for (int fd = 3; fd < maxfd; fd++) {
            close(fd);
        }
        if (chdir(cwd) != 0) {
            _exit(126);
        }
        char arg0[] = "sh";
        char arg1[] = "-i";
        char *argv[] = {arg0, arg1, NULL};
        execve(SYSTEM_SHELL_PATH, argv, envp);
        _exit(127);
    }

    result = (*env)->NewIntArray(env, 2);
    if (result == NULL) {
        kill(-pid, SIGKILL);
        goto out;
    }
    jint vals[2] = {pid, master};
    (*env)->SetIntArrayRegion(env, result, 0, 2, vals);
    ok = 1;
    __android_log_print(ANDROID_LOG_INFO, TAG, "spawned local sh pid=%d", pid);

out:
    free(cwd);
    for (int i = 0; i < MAX_ENV && envp[i] != NULL; i++) {
        free(envp[i]);
    }
    if (!ok) {
        if (master >= 0) close(master);
        return NULL;
    }
    return result;
}

JNIEXPORT void JNICALL
Java_top_xdwa_shun_localshell_LocalShellPty_setWindowSize(
        JNIEnv *env,
        jclass cls,
        jint fd,
        jint rows,
        jint cols) {
    (void) env;
    (void) cls;
    if (rows <= 0 || cols <= 0 || rows > 1000 || cols > 1000) return;
    struct winsize ws = {
        .ws_row = (unsigned short) rows,
        .ws_col = (unsigned short) cols,
    };
    ioctl(fd, TIOCSWINSZ, &ws);
}

JNIEXPORT void JNICALL
Java_top_xdwa_shun_localshell_LocalShellPty_signalProcessGroup(
        JNIEnv *env,
        jclass cls,
        jint pid,
        jint sig) {
    (void) env;
    (void) cls;
    if (pid <= 1 || sig <= 0) return;
    if (kill(-pid, sig) != 0 && errno == ESRCH) {
        kill(pid, sig);
    }
}

JNIEXPORT jint JNICALL
Java_top_xdwa_shun_localshell_LocalShellPty_waitFor(
        JNIEnv *env,
        jclass cls,
        jint pid) {
    (void) cls;
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            throw_io(env, "waitpid", errno);
            return -1;
        }
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return -1;
}
