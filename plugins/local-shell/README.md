# shun 本地 Shell 插件（`plugins/local-shell`，R47）

独立 Android 终端插件 APK（包名 `top.xdwa.shun.localshell`，`pluginId = "shun.local_shell"`，许可证 `Apache-2.0`），通过 `X12` 标准插件接口（`PROVIDER_V1` AIDL + `socketpair`）向宿主提供本机终端会话。

## 设计边界

- **主 App 零 `exec` 能力**：宿主代码不增加任何 `Process.start`、`Runtime.exec` 或 `/dev/ptmx` 调用，也不把任何主机地址、密码、私钥或保险库数据传给插件。
- **插件零敏感系统权限**：`AndroidManifest.xml` 不申请 `INTERNET`、不申请任何外部存储或全包查询权限，只声明宿主包 `<queries>` 用于 `CallerVerifier` 逐事务核对宿主 UID 与签名证书。
- **沙箱与进程组隔离**：
  - 原生层 `liblocalshellpty.so`（`arm64-v8a`，16 KiB `LOAD` 段对齐）在 C 层硬编码只允许 `execve("/system/bin/sh", {"sh", "-i", NULL}, envp)`，并在 `setsid()` 后关闭 `>= 3` 的全部句柄；
  - `HOME`（`<filesDir>/home`）、`TMPDIR`（`<cacheDir>/tmp`）与可选启动子目录均经 `getCanonicalPath()` 前缀核验，拒绝 `..` 穿越与符号链接越界；清空沙箱时只删链接本身、不跨出沙箱目录；
  - 关闭标签或宿主退出（`linkToDeath`）时，对负进程组 `-pid` 发 `SIGHUP` + 超时 `SIGKILL` 回收整个会话进程树。
- **Linux 用户态（`proot` / Ubuntu rootfs）评估**：按 `R47` 停止条件，外部根文件系统下载后执行停在 [`docs/decisions/local-shell-and-linux-userland.md`](../../docs/decisions/local-shell-and-linux-userland.md) 评估阶段，未获单独授权前不实施。

## 本地验证与构建

```bash
# 1. 描述符契约自查（复用宿主同一套 plugin_api 准入判定）
plugins/example/tools/check-descriptor.sh \
  plugins/local-shell/src/main/res/raw/shun_plugin.json \
  --package top.xdwa.shun.localshell \
  --service top.xdwa.shun.localshell.LocalShellProviderService

# 2. 沙箱隔离与防符号链接越界 JVM 单测（无需连接 Android 设备）
./android/gradlew -p plugins :local-shell:testDebugUnitTest \
  -PhostSha256=67111bde75fa3a641411aa5659fde8ff3485bfaf9d60bb38be219f02bdf12589

# 3. 构建 arm64-v8a 独立 APK（输出到 plugins/out/local-shell.apk）
plugins/build-fixtures.sh
```
