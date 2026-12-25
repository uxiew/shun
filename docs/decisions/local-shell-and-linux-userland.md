# 本地 Shell 独立插件与 Linux 用户态根文件系统评估（R47）

决定日期：2026-12-25。对应 `plan/v3/docs/08-implementation-tasks.md` 的 `R47` 验收项与停止条件。

## 结论

1. **只落地独立本地 Shell 插件 APK（`plugins/local-shell`，包名 `top.xdwa.shun.localshell`，`pluginId = "shun.local_shell"`）**：
   - 主 App（`top.xdwa.shun`）**不增加任何本地 `exec`、`Process.start` 或 `/dev/ptmx` 能力**，完全复用 `X12` 既有第三方终端插件接口（`PROVIDER_V1` AIDL + `socketpair` 字节流）。
   - 插件运行在独立 Android UID 与 `untrusted_app` SELinux 沙箱中，**不申请 `INTERNET`、不申请任何外部存储或全包查询权限**，仅通过 16 KiB 对齐的小型 JNI 库（`liblocalshellpty.so`）打开 `/dev/ptmx` 并 `fork + execve` 系统自带只读分区上的 `/system/bin/sh`（交互模式 `sh -i`）。
   - 插件会话的 `HOME`（`<filesDir>/home`）、`TMPDIR`（`<cacheDir>/tmp`）和可选启动子目录均经规范化路径前缀校验，严格限制在插件自身私有沙箱目录内，绝不读写宿主私有目录或公共存储。
2. **Linux 用户态（`proot` + Alpine / Debian / Ubuntu 根文件系统，`plugins/linux-userland`）停在评估与本 ADR，不进入本阶段代码实现**：
   - 在 Android 10+（`targetSdk >= 29`）的 W^X（禁止从应用可写数据目录直接 `execve` 原生二进制）约束下，运行下载的 Linux 根文件系统属于「从网络下载后在本地执行原生代码」，触发 `AGENTS.md` 与 `R47` 停止条件（「根文件系统下载后执行要单独 ADR 和所有者授权，没有就只做本地 Shell」）。未获单独授权前，不编写下载器、解压执行器或 `proot` 加载器。

## 方案一：独立本地 Shell 插件（`plugins/local-shell`，已实施）

| 维度 | 设计与约束 |
|---|---|
| 部署形态与身份 | 独立 APK `top.xdwa.shun.localshell`（无 `sharedUserId`），描述符 `pluginId = "shun.local_shell"`，许可 `Apache-2.0` |
| 宿主隔离 | 宿主只传窗口行列数与 `socketpair` 一端 FD（`openSession`），不传任何主机地址、密码、私钥或保险库数据；宿主代码零 `exec` 改动 |
| Android 权限 | **0 项 `<uses-permission>`**（无 `INTERNET`、无 `READ/WRITE_EXTERNAL_STORAGE`、无 `MANAGE_EXTERNAL_STORAGE`）；`<queries>` 仅声明宿主包名以供 `CallerVerifier` 逐调用核对宿主 UID 与签名证书 |
| 终端与进程边界 | JNI 打开 `/dev/ptmx`（置 `IUTF8` 与标准交互行规程）、`setsid()` 建立独立会话与进程组，关闭 `fd >= 3` 的全部句柄（防止泄露 Binder 或套接字 FD），`chdir` 到沙箱目录后只允许 `execve("/system/bin/sh", {"sh", "-i", NULL}, envp)`（C 层二次硬编码校验路径） |
| 沙箱文件边界 | `HOME=<filesDir>/home`、`TMPDIR=<cacheDir>/tmp`；不传 `-l` 登录标志，避免部分系统 `/system/etc/mkshrc` 把 `HOME` 改写为 `/` 或把 `TMPDIR` 改写为应用无权写入的 `/data/local/tmp`。启动子目录与清空操作均经 `getCanonicalPath()` 前缀核验，越界路径、符号链接逃逸一律拒绝 |
| 会话回收 | 宿主关闭标签或宿主进程死亡（`linkToDeath`）时，插件对整个负进程组 `-pid` 发 `SIGHUP`，超时未退再发 `SIGKILL`，防止后台遗留子进程 |

**已知能力边界**：Android 系统自带的 `/system/bin/sh`（AOSP `mksh` + `toybox`）仅包含基础 POSIX 文件/文本工具，在非 root 设备的 `untrusted_app` SELinux 域内看不到其他 App 数据、不能绑特权端口、也不能访问未挂载的系统分区，适合本机轻量脚本测试、编码转换与管道处理，不等同于完整桌面 Linux 发行版。

## 方案二：Linux 用户态（`proot` + 根文件系统）评估记录

### 1. 候选下载来源与完整性校验设计

若未来所有者单独授权启用 `plugins/linux-userland`，不得使用无签名第三方重打包镜像，必须锁定上游官方发布源并在解包前完成离线哈希与签名双重校验：

| 组件 | 官方上游来源 | 校验机制 | 预估体积（`arm64-v8a`） |
|---|---|---|---|
| `proot` + `libtalloc` | Termux `proot` 固定源码快照（含 Android `seccomp`/64 位指针补丁）交叉编译打入插件 APK `jniLibs` | 构建期核对上游源码 tarball SHA-256，随 APK 签名装入只读 `nativeLibraryDir` | APK 增加约 `0.9 MB` |
| Alpine Minirootfs（轻量候选） | `https://dl-cdn.alpinelinux.org/alpine/v3.20/releases/aarch64/` 官方 `alpine-minirootfs-*-aarch64.tar.gz` | 固定版本 SHA-256 清单 + Alpine Release Signing PGP 公钥验签（`.asc`） | 压缩包约 `3.4 MB`，解包约 `9 MB` |
| Ubuntu Base（完整候选） | `https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/` 官方 `ubuntu-base-24.04.*-base-arm64.tar.gz` | `SHA256SUMS` + Canonical `SHA256SUMS.gpg`（Ubuntu Archive Automatic Signing Key）验签 | 压缩包约 `30 MB`，解包约 `110 MB`；装常用 CLI 工具链后占 `450 MB–1.2 GB` |

### 2. Android 系统限制与安全风险

1. **Android 10+ W^X（可写目录禁止 `execve`）**：
   - `targetSdk = 36` 下，SELinux 禁止 `untrusted_app` 直接 `execve()` 位于应用私有数据目录（`app_data_file`）下的任何 ELF 可执行文件或动态链接器（`EACCES`）。
   - `proot` 之所以能绕过，是因为 `proot` 自身作为 `libproot.so` 放在只读 `nativeLibraryDir` 中被系统合法 `execve`，随后利用 `ptrace` + `seccomp` 拦截客体 `execve` 系统调用，改由用户态加载器（`libproot-loader.so`）用 `mmap(PROT_EXEC)` 映射根文件系统里的 ELF 段。
   - 这种做法在本质上就是**下载外部原生二进制并在本机映射执行**，且每次用户在容器内运行 `apt install` / `apk add` 都会继续拉取并执行新的原生机器码；一旦插件申请 `INTERNET` 权限，宿主无法从外部约束容器内程序的联网去向。
2. **Android 12+ 幻影进程上限（Phantom Process Killer）与后台冻结**：
   - Android 12 起系统默认全机最多允许 32 个应用子进程（`max_phantom_processes = 32`），且当插件进程无前台界面时可能冻结或强杀高内存子进程树；在 `proot` 内运行编译任务、Node/Python 守护进程极易在切后台时被系统回收。
3. **系统调用开销与兼容性**：
   - `ptrace` 拦截所有路径与权限相关系统调用在 Android `arm64` 上带来显著 I/O 开销（解包和包管理器比原生慢 3–8 倍），且部分新内核（Android 16/17）的 `seccomp` 过滤规则与 `io_uring` / 新 `clone3` 标志需持续跟进补丁。

### 3. 许可证与源码合规义务

- **`local-shell` 插件**：仅含本仓库自写 JNI/Java 代码并调用系统预装 `/system/bin/sh`，不携带任何 GPL/LGPL 第三方二进制，可按 **`Apache-2.0`** 清晰分发（与 `provider-sdk`、`plugins/example` 一致）。
- **`linux-userland` 插件（若启用）**：
  - `proot` 为 **`GPL-2.0-or-later`**，`libtalloc` 为 **`LGPL-3.0-or-later`**，因此携带它们的插件 APK 整体必须按 GPL 兼容条款分发并附带完整交叉编译脚本与补丁。
  - 若由项目方镜像或随包分发 Ubuntu Base / Alpine rootfs 压缩包，压缩包内包含 `bash`、`coreutils`、`busybox`、`glibc`/`musl`、`apt` 等数十个 `GPL-2.0-only` / `GPL-3.0-or-later` / `LGPL` 软件包；根据 GPL 第 6 条，分发二进制镜像的一方必须同步归档并提供**同一精确版本**的全部上游源码包（Corresponding Source），不能仅指向随时滚动清理旧版本的上游镜像站。

## 触发重新评估的条件

仅当所有者明确需要手机离线运行完整 Linux 包管理器工具链，并书面批准：
1. 允许独立 `linux-userland` 插件 APK 申请 `INTERNET` 权限并在其沙箱内通过 `proot` 执行已校验哈希/PGP 签名的官方 rootfs；
2. 确定采用「插件直连上游官方 HTTPS 地址拉取（项目方不托管二进制镜像）」还是「自建带完整源码归档的固定版本镜像」；

再单独建任务实施 `plugins/linux-userland`。在此之前，保持仅交付零网络权限、零外部下载的 `plugins/local-shell`。
