# 版本、升级和兼容

> 对应插件 API **1.1**（2026-12-24）。宿主的插件 API 版本在「设置 → 插件（实验）」最底下；不是 1.1 时，先看这页有没有跟着改。

## 三种版本号

宿主详情页三种都显示，别弄混：

| 版本号 | 在哪写 | 管什么 |
|---|---|---|
| 插件 API `apiMajor.apiMinor` | 描述符 | 你按哪一版接口写的。宿主现在是 **1.1** |
| 插件版本 `version` | 描述符，`x.y.z` | 给用户看的版本，详情页「插件自称的版本」 |
| 安装包版本 `versionName`（`versionCode`） | `app/build.gradle.kts` | 系统认的版本，详情页「安装包版本：0.1.0（1）」。两者对不上用户看得出来，建议保持一致 |

## 插件 API 的规则

- **major 不同就不兼容。** 描述符 `apiMajor` 不是 1，插件页显示「不兼容：API major 2 不兼容（宿主 1）」，不能批准、不能用。
- **minor 只追加。** 新 minor 只会加能力、路线枚举或在 AIDL 接口**末尾**加方法，已有方法的含义和事务号顺序不变：
  - **1.0**：`handshake`、`ping`、`openSession`、`resizeSession`、`closeSession`、`openMoshSession`；
  - **1.1**（末尾追加）：`openSurfaceSession`、`resizeSurfaceSession`、`closeSurfaceSession`，同步开放 `remote-desktop-surface` 能力与 `host-tunnel` 受控隧道交付路线。
- **旧 1.0 插件零改动继续兼容 1.1 宿主**：宿主只对声明了 `remote-desktop-surface` 且 `apiMinor >= 1` 的插件调用 `openSurfaceSession` / `resizeSurfaceSession` / `closeSurfaceSession`；`apiMinor == 0` 的终端插件永远不会被宿主调到这三个新方法。
- **用 1.1 SDK 编译的纯终端插件**：因为 Java 编译器要求实现 `IShunProvider.Stub` 的全部方法，不做远控画面的插件在 `openSurfaceSession` 里把 `ephemeralSecret` 清零、关闭两个 `ParcelFileDescriptor`、释放 `Surface` 并抛 `UnsupportedOperationException` 即可（`plugins/example` 与 `plugins/fixture-echo` 已按此示范）。
- 你的 `apiMinor` 比宿主新：宿主不认识的能力名记为「忽略、不可调用」，插件整体照样能用（自查命令会提醒）。
- 你的 `apiMinor` 不比宿主新，却写了宿主不认识的能力：「不兼容：未知能力：…」。
- 不认识的**权限**一律不兼容，不分 minor：宿主给不了的权限，插件就不会按它的预期工作。
- AIDL 接口以后再加的方法，旧插件不认识：**调到时 Binder 不报错**，void 方法看着像成功了，有返回值的拿到 null 或 0。所以新方法只能在双方都声明了够新的 minor 时才调，宿主和插件都别靠「调用失败」来发现对方不支持。

**插件这边怎么协商**：宿主在 `handshake(hostApiMajor, hostApiMinor, …)` 里告诉你它的版本。你需要某个 minor 才有的东西（例如 1.1 的 `openSurfaceSession`）时：

- 宿主够新（`hostApiMajor == 1 && hostApiMinor >= 1`）：正常启用；
- 宿主太旧（例如装在旧的 1.0 宿主上）：要么降级不用那部分，要么在握手里抛 `IllegalStateException`（如 `"本插件需要宿主 Plugin API 1.1+"`），宿主会如实向用户显示「连接失败：插件不接受宿主的 API 版本：…」。

## 发新版本时宿主怎么判

系统报告插件更新后，宿主整体重新核对一遍，不沿用旧判定（插件页开着时自动，没开着时下次打开时）：

| 你改了什么 | 用户那边 |
|---|---|
| 只改实现，描述符的能力和权限不变 | 仍「可用」，不用重新批准；之前的连接断开（系统已经换掉旧进程） |
| 描述符多申请了能力（例如从 `terminal-session` 扩到含 `remote-desktop-surface`） | 回到「待批准」，用户核对后重新批准，不会自动扩大 |
| 描述符多申请了权限 | 同上，回到「待批准」（X11 起）。版本号不变也一样 |
| `apiMajor` 变了 | 「不兼容」 |
| 换了签名密钥 | 系统不让覆盖安装；用户卸载后装新包，宿主判「已拒绝（换签）」，要撤销旧批准再重新核对 |
| `versionCode` 没加大 | 系统拒绝覆盖安装（`INSTALL_FAILED_VERSION_DOWNGRADE`）；版本号相同可以覆盖 |

## 签名密钥

- **一个插件一把密钥，一直用下去。** 宿主只认系统读出的**当前**签名证书，不认 Android 的签名轮换历史：你轮换密钥，宿主一样当成「换签」，用户要重新核对。
- 多张证书共同签名的插件暂时批准不了。
- 用 Android 调试证书签的插件只有开发版宿主认（仍要批准），正式版宿主一律拒收。

## 宿主的证书会变

插件里写死了信任哪张宿主证书（`shunHostSha256`），所以宿主换证书时插件要重新构建：

| 宿主 | 证书 |
|---|---|
| 某台电脑上编的 debug 包 | 那台电脑的 Android 调试证书。项目现在这台 Mac（10-13 搬机后）上是 `67111bde75fa3a641411aa5659fde8ff3485bfaf9d60bb38be219f02bdf12589`；**换一台电脑编就不同** |
| 正式版 | 还没有：正式签名、应用名称、分发方式都等项目所有者定。到时候插件要信任正式证书（可以和 debug 证书逗号隔开一起写） |

## Android 版本和 ABI

| 项 | 情况 |
|---|---|
| 平台 | 只有 Android。iOS 没有这套插件机制 |
| 最低版本 | Android 7.0（API 24），和宿主一样。样例 `minSdk = 24` |
| 编译目标 | `compileSdk`、`targetSdk` 36 |
| ABI | 宿主只出 arm64-v8a。纯 Java/Kotlin 的插件（比如 `example` 和 `fixture-surface`）不带原生库，跟着宿主能装的设备走；带原生库的插件至少要有 arm64-v8a，而且 `.so` 的全部 `LOAD` 段必须按 16 KiB（`0x4000`，`-Wl,-z,max-page-size=16384`）对齐（新手机用 16 KiB 内存页，没对齐会加载失败），参考 `plugins/mosh/native/build-mosh-client.sh` 与宿主 `android/build-desktop-core.sh` |
| 原生代码 | 只能随 APK 打包，由系统安装时解出。不要下载后执行，Android 10 起 App 也不能执行自己可写目录里的文件 |

## 实测过什么

只算真在设备上跑过的。**全部是模拟器，没上过真机。**

| 设备 | 测过的 |
|---|---|
| Android 15（API 35）arm64 模拟器，4 KiB 页 | 插件发现、证书读取、批准、逐次调用认人；会话字节流、背压、关闭、强杀插件和宿主；更新、换签、停用、设置页；Mosh 插件；样例插件的批准、连接测试、会话测试、版本协商、宿主证书写错、设置页、停用、卸载重装，正式版宿主下的会话测试 |
| Android 7.0–9、16（16 KiB 页）模拟器 | 宿主的终端、SSH 测过；插件真机与 1.1 `fixture-surface` 设备端冒烟待连接 Android 设备或 AVD 后补跑（纯 Dart / FFI / Widget / AIDL v1.1 契约单测均已在桌面端全绿核验） |
| 真机 | 没有 |
