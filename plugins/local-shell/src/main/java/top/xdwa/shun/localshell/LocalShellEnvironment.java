// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.localshell;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.List;
import java.util.Objects;

/**
 * 纯 Java 沙箱路径与环境变量策略（R47）：不依赖 Android 框架类，可在开发机 JVM 上直接单测。
 *
 * <p>约束：
 * <ul>
 *   <li>插件产生的所有工作目录（{@code HOME}、{@code TMPDIR}、可选启动子目录）必须位于本插件自己的
 *       {@code filesDir} / {@code cacheDir} 规范化路径前缀内；任何 {@code ..} 穿越、绝对路径或符号链接逃逸一律拒绝。
 *   <li>环境变量从干净白名单构造，不继承 Zygote/插件进程可能带有的内部路径，固定只声明系统只读二进制目录。
 * </ul>
 */
final class LocalShellEnvironment {
    static final String SHELL_PATH = "/system/bin/sh";
    static final String DEFAULT_LOCALE = "C.UTF-8";
    static final List<String> ALLOWED_LOCALES =
            Arrays.asList("C.UTF-8", "en_US.UTF-8");
    private static final String SYSTEM_PATH =
            "/system/bin:/product/bin:/apex/com.android.runtime/bin";

    final File homeDir;
    final File tmpDir;
    final File workingDir;
    final String locale;
    final boolean showBanner;

    private LocalShellEnvironment(
            File homeDir,
            File tmpDir,
            File workingDir,
            String locale,
            boolean showBanner) {
        this.homeDir = homeDir;
        this.tmpDir = tmpDir;
        this.workingDir = workingDir;
        this.locale = locale;
        this.showBanner = showBanner;
    }

    /**
     * 在插件私有沙箱（{@code appFilesDir} 与 {@code appCacheDir}）内准备 {@code home}、{@code tmp} 与启动工作目录。
     *
     * @param subdir 相对 {@code home} 的可选启动子目录；为空或空白表示直接在 {@code home} 启动；越界或非法一律抛 {@link IllegalArgumentException}
     */
    static LocalShellEnvironment prepare(
            File appFilesDir,
            File appCacheDir,
            String subdir,
            String requestedLocale,
            boolean showBanner) throws IOException {
        Objects.requireNonNull(appFilesDir, "appFilesDir");
        Objects.requireNonNull(appCacheDir, "appCacheDir");

        File sandboxRoot = appFilesDir.getCanonicalFile();
        File cacheRoot = appCacheDir.getCanonicalFile();
        if (sandboxRoot.getPath().equals("/")) {
            throw new IllegalArgumentException("沙箱根目录不能是 /");
        }

        File rawHome = new File(sandboxRoot, "home");
        ensureRealDirectoryInside(sandboxRoot, rawHome, "沙箱 home 目录");
        File canonicalHome = rawHome.getCanonicalFile();

        File rawTmp = new File(cacheRoot, "tmp");
        ensureRealDirectoryInside(cacheRoot, rawTmp, "沙箱 tmp 目录");
        File canonicalTmp = rawTmp.getCanonicalFile();

        File canonicalWork = resolveWorkingDirectory(canonicalHome, subdir);
        String locale = sanitizeLocale(requestedLocale);
        return new LocalShellEnvironment(
                canonicalHome,
                canonicalTmp,
                canonicalWork,
                locale,
                showBanner);
    }

    static String sanitizeLocale(String requested) {
        if (requested == null) return DEFAULT_LOCALE;
        String trimmed = requested.trim();
        return ALLOWED_LOCALES.contains(trimmed) ? trimmed : DEFAULT_LOCALE;
    }

    /**
     * 解析并创建位于 {@code canonicalHome} 内部的启动子目录；任何绝对路径、{@code ..} 越界或指向沙箱外的符号链接均抛异常。
     */
    static File resolveWorkingDirectory(File canonicalHome, String subdir) throws IOException {
        if (subdir == null || subdir.trim().isEmpty()) {
            return canonicalHome;
        }
        String trimmed = subdir.trim();
        if (trimmed.startsWith("/") || trimmed.startsWith("\\") || trimmed.indexOf('\0') >= 0) {
            throw new IllegalArgumentException("启动子目录只能填相对 home 的子路径");
        }
        for (String segment : trimmed.split("[/\\\\]+")) {
            if ("..".equals(segment)) {
                throw new IllegalArgumentException("启动子目录不允许包含 .. 越界段");
            }
        }
        File candidate = new File(canonicalHome, trimmed);
        ensureRealDirectoryInside(canonicalHome, candidate, "启动子目录");
        return candidate.getCanonicalFile();
    }

    /** 生成传给 {@code execve("/system/bin/sh", ...)} 的干净环境变量表。 */
    String[] toEnvArray() {
        return new String[] {
            "TERM=xterm-256color",
            "COLORTERM=truecolor",
            "HOME=" + homeDir.getPath(),
            "TMPDIR=" + tmpDir.getPath(),
            "PWD=" + workingDir.getPath(),
            "SHELL=" + SHELL_PATH,
            "PATH=" + SYSTEM_PATH,
            "LANG=" + locale,
            "PS1=$ ",
        };
    }

    /** 会话启动时写给终端的简短沙箱说明（CRLF 换行，适配 PTY 原始流）。 */
    String welcomeBanner(int cols, int rows) {
        if (!showBanner) return "";
        return "\u001b[1;36m本地 Shell\u001b[0m（" + SHELL_PATH + " · 独立插件沙箱，无网络权限）\r\n"
                + "窗口 " + cols + "×" + rows + " · 工作目录 " + workingDir.getPath() + "\r\n";
    }

    /**
     * 清空插件自身沙箱 {@code home} 目录下的全部内容，保留 {@code home} 目录本身。
     *
     * <p>遇到符号链接只删除链接本身、绝不跟随链接进入目标目录删除；若传入目录不在 {@code appFilesDir} 之下直接拒绝。
     */
    static int clearHomeContents(File appFilesDir) throws IOException {
        Objects.requireNonNull(appFilesDir, "appFilesDir");
        File sandboxRoot = appFilesDir.getCanonicalFile();
        File rawHome = new File(sandboxRoot, "home");
        if (!rawHome.exists()) return 0;
        if (Files.isSymbolicLink(rawHome.toPath())) {
            throw new IllegalArgumentException("沙箱 home 不能是符号链接");
        }
        File canonicalHome = rawHome.getCanonicalFile();
        requireStrictlyInside(sandboxRoot, canonicalHome, "沙箱 home 目录");
        File[] children = canonicalHome.listFiles();
        if (children == null) return 0;
        int deleted = 0;
        for (File child : children) {
            deleted += deleteEntryConstrained(canonicalHome, child);
        }
        return deleted;
    }

    private static int deleteEntryConstrained(File canonicalRoot, File entry) throws IOException {
        // 先检查符号链接：链接本身位于 canonicalRoot 下即可直接删链接，不跟进去删目标。
        if (Files.isSymbolicLink(entry.toPath())) {
            File parentCanonical = entry.getParentFile().getCanonicalFile();
            requireInsideOrSame(canonicalRoot, parentCanonical, "待删链接父目录");
            Files.deleteIfExists(entry.toPath());
            return 1;
        }
        File canonicalEntry = entry.getCanonicalFile();
        requireStrictlyInside(canonicalRoot, canonicalEntry, "待删沙箱文件");
        int count = 0;
        if (canonicalEntry.isDirectory()) {
            File[] children = canonicalEntry.listFiles();
            if (children != null) {
                for (File child : children) {
                    count += deleteEntryConstrained(canonicalRoot, child);
                }
            }
        }
        if (Files.deleteIfExists(canonicalEntry.toPath())) {
            count++;
        }
        return count;
    }

    private static void ensureRealDirectoryInside(File canonicalRoot, File target, String label)
            throws IOException {
        // 逐级检查已有祖先是否存在指向沙箱外的符号链接。
        File current = target;
        while (current != null && !current.exists()) {
            current = current.getParentFile();
        }
        if (current != null) {
            if (Files.isSymbolicLink(current.toPath())) {
                throw new IllegalArgumentException(label + " 路径上存在符号链接");
            }
            requireInsideOrSame(canonicalRoot, current.getCanonicalFile(), label);
        }
        if (!target.exists() && !target.mkdirs() && !target.isDirectory()) {
            throw new IOException("无法创建 " + label);
        }
        if (Files.isSymbolicLink(target.toPath()) || !target.isDirectory()) {
            throw new IllegalArgumentException(label + " 不是普通目录");
        }
        requireInsideOrSame(canonicalRoot, target.getCanonicalFile(), label);
    }

    private static void requireInsideOrSame(File canonicalRoot, File candidate, String label) {
        String rootPath = canonicalRoot.getPath();
        String candidatePath = candidate.getPath();
        if (!candidatePath.equals(rootPath)
                && !candidatePath.startsWith(rootPath + File.separator)) {
            throw new IllegalArgumentException(label + " 越出插件沙箱边界");
        }
    }

    private static void requireStrictlyInside(File canonicalRoot, File candidate, String label) {
        String rootPath = canonicalRoot.getPath();
        String candidatePath = candidate.getPath();
        if (!candidatePath.startsWith(rootPath + File.separator)) {
            throw new IllegalArgumentException(label + " 越出插件沙箱边界");
        }
    }
}
