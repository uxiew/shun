// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

package top.xdwa.shun.localshell;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;
import static org.junit.Assert.fail;

import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.List;

public final class LocalShellEnvironmentTest {
    @Rule
    public final TemporaryFolder temp = new TemporaryFolder();

    @Test
    public void preparesHomeAndTmpStrictlyInsidePluginSandbox() throws IOException {
        File filesDir = temp.newFolder("plugin-files");
        File cacheDir = temp.newFolder("plugin-cache");

        LocalShellEnvironment env = LocalShellEnvironment.prepare(
                filesDir,
                cacheDir,
                "workspace/tools",
                "en_US.UTF-8",
                true);

        String canonicalFiles = filesDir.getCanonicalPath();
        String canonicalCache = cacheDir.getCanonicalPath();
        assertEquals(canonicalFiles + "/home", env.homeDir.getPath());
        assertEquals(canonicalCache + "/tmp", env.tmpDir.getPath());
        assertEquals(canonicalFiles + "/home/workspace/tools", env.workingDir.getPath());
        assertTrue(env.homeDir.isDirectory());
        assertTrue(env.tmpDir.isDirectory());
        assertTrue(env.workingDir.isDirectory());

        List<String> envVars = Arrays.asList(env.toEnvArray());
        assertTrue(envVars.contains("HOME=" + canonicalFiles + "/home"));
        assertTrue(envVars.contains("TMPDIR=" + canonicalCache + "/tmp"));
        assertTrue(envVars.contains("PWD=" + canonicalFiles + "/home/workspace/tools"));
        assertTrue(envVars.contains("SHELL=/system/bin/sh"));
        assertTrue(envVars.contains("TERM=xterm-256color"));
        assertTrue(envVars.contains("LANG=en_US.UTF-8"));

        String banner = env.welcomeBanner(90, 28);
        assertTrue(banner.contains("/system/bin/sh"));
        assertTrue(banner.contains("90×28"));
        assertTrue(banner.contains(env.workingDir.getPath()));
    }

    @Test
    public void rejectsPathTraversalAndAbsoluteExternalPaths() throws IOException {
        File filesDir = temp.newFolder("plugin-files");
        File cacheDir = temp.newFolder("plugin-cache");
        String[] escapedPaths = {
            "..",
            "../outside",
            "a/../../outside",
            "/sdcard/Download",
            "/data/data/top.xdwa.shun/files",
            "bad\0name",
        };
        for (String bad : escapedPaths) {
            try {
                LocalShellEnvironment.prepare(filesDir, cacheDir, bad, "C.UTF-8", false);
                fail("应当拒绝越界目录：" + bad);
            } catch (IllegalArgumentException expected) {
                // 预期拒绝
            }
        }
    }

    @Test
    public void rejectsSymlinkEscapingPluginSandbox() throws IOException {
        File filesDir = temp.newFolder("plugin-files");
        File cacheDir = temp.newFolder("plugin-cache");
        File externalSecretDir = temp.newFolder("host-vault-outside");
        File externalFile = new File(externalSecretDir, "vault.json");
        Files.write(externalFile.toPath(), "secret".getBytes(StandardCharsets.UTF_8));

        LocalShellEnvironment initial =
                LocalShellEnvironment.prepare(filesDir, cacheDir, "", "C.UTF-8", false);
        File escapeLink = new File(initial.homeDir, "escape");
        Files.createSymbolicLink(escapeLink.toPath(), externalSecretDir.toPath());

        try {
            LocalShellEnvironment.prepare(filesDir, cacheDir, "escape", "C.UTF-8", false);
            fail("指向沙箱外部的符号链接绝不能作为工作目录");
        } catch (IllegalArgumentException expected) {
            // 预期拒绝
        }

        // 清空沙箱 home 时只删除符号链接本身，绝不跟随链接删除沙箱外部文件！
        File insideScript = new File(initial.homeDir, "note.sh");
        Files.write(insideScript.toPath(), "echo ok\n".getBytes(StandardCharsets.UTF_8));
        int removed = LocalShellEnvironment.clearHomeContents(filesDir);
        assertTrue(removed >= 2);
        assertTrue("home 根目录本身应保留", initial.homeDir.isDirectory());
        assertFalse("沙箱内文件应已清除", insideScript.exists());
        assertFalse("符号链接本身应已移除", Files.exists(escapeLink.toPath()));
        assertTrue("沙箱外部目标文件绝不能被误删", externalFile.isFile());
    }

    @Test
    public void sanitizesUnknownLocaleAndSuppressesBannerWhenDisabled() throws IOException {
        File filesDir = temp.newFolder("plugin-files");
        File cacheDir = temp.newFolder("plugin-cache");

        LocalShellEnvironment env = LocalShellEnvironment.prepare(
                filesDir,
                cacheDir,
                null,
                "zh_CN.GBK; rm -rf /",
                false);
        assertEquals("C.UTF-8", env.locale);
        assertEquals("", env.welcomeBanner(80, 24));
    }
}
