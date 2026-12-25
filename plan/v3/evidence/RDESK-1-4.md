# RDESK-1..4 内嵌远程桌面、自动隧道托管与真机验收

2026-12-25，基线 `5119c4f`（`shun/v3`），按 [ADR-16](../../../../adr/16-remote-desktop-and-tunnel-architecture.md) 完成阶段 1（`RDESK-1..4`）在移动端 `shun` 与桌面端 `xshun` 的双端落地、双仓文档同步、Pixel 9 Pro 真机端到端集成验收及正式签名最新版安装。全程不改动 `pubspec.yaml` 与 `pubspec.lock`，零 AGPL/GPL 新依赖链入。

## 1. 阶段 1 落地范围（RDESK-1..4）

- **RDESK-1（契约与多端点模型）**：
  - `packages/plugin_api` 升级至 `1.1`（`DesktopSurfaceRuntime`、`DesktopSurfaceOpenSpec`、6 类二进制 `controlStream` 控制帧编解码与粘包/半包有界解析，临时口令握手后 `wipeSecret()` 原地清零）；
  - `plugins/provider-sdk` `IShunProvider.aidl` 扩充 `openSurfaceSession` / `resizeSurfaceSession` / `closeSurfaceSession` 表面三元组，新增 `remote-desktop-surface` 能力与 `host-tunnel` 路由声明；
  - `shun` `HostProfile.endpoints` 与 `xshun` `WorkspaceDocument` `format_version = 4`（`Host.endpoints`）跨端无损读写与旧版远控字段幂等迁移。
- **RDESK-2（自动隧道托管器与零监听流）**：
  - `TunnelSupervisor` 严格复用 `resolveRoutePlan` 冻结路由（代理 + 最多 3 跳 SSH 跳板链，`inheritRoute` / `viaSelfSsh` / `direct`），经 POSIX 匿名 `socketpair`（`PosixSocketPair` / `UnixStream`）直连引擎，**不在 `127.0.0.1` 暴露长驻 TCP 监听端口**；
  - 任一跳断流 `< 1s` 向引擎传播 EOF 并阻断静默直连回退（`RTE02`/`RTE04`）；外部独立 RustDesk 客户端走 `127.0.0.1:0` 单连接一次性回环桥（首连即关 `ServerSocket`）。
- **RDESK-3（纯 Rust `shun-desktop-core` 与双端桥接）**：
  - `xshun/crates/shun-desktop-core`（Apache-2.0）：内置 RFB 3.8（VncAuth DES 位反转 + Raw/CopyRect/ZRLE + `ExtendedDesktopSize` + `Cursor`）、Proxmox VE WebSocket/Ticket 引导、RDP（X.224 `PROTOCOL_HYBRID` NLA 强校验与降级硬拒 + CredSSP v6 / NTLMv2 + MCS + `DISP` 动态分辨率重协商 + Fast-Path XT Set 1 / Unicode UTF-16LE + 16/24/32bpp Planar & Interleaved RLE 解码）；
  - Android 端经 `TextureRegistry.SurfaceProducer` → `DesktopSurfaceChannel.kt` → JNI `ANativeWindow` 零拷贝渲染（`libandroid.so` `dlopen` 按需解析，无 `PlatformView` 嵌套）；桌面端 `xshun-connd` `ConndDesktopHost` 经 `0600` 匿名槽与 `xshun-desktop://` 自定义协议脏矩形拉帧（无新帧回 `204`）。
- **RDESK-4（同屏工作台、伴生插件隔离与双仓文档同步）**：
  - `shun` 移动端：`RemoteDesktopWorkspaceScreen`（GPU `Texture(textureId)` + `RawImage` 回退、`DesktopGestureLayer` 直点/虚拟触控板双模式、`DesktopModifierBar` `>= 48dp` 三态修饰键锁存与 `Ctrl+Alt+Del` 原子序列、硬件键 USB HID 扫描码与软键盘中文 IME 双通道、`DesktopTerminalDrawer` 经 `terminalViewFor` 同屏复用 Ghostty 会话、`< 1s` 不透明断流横幅）、`HostEndpointsSheet` / `HostEndpointEditorSheet`、`AndroidAidlDesktopEngine` v1.1 与零 `INTERNET` 权限参考夹具 `plugins/fixture-surface`（`surface-author.apk` / `surface-impostor.apk`）、`android/build-desktop-core.sh`（`-Wl,-z,max-page-size=16384`）；
  - `xshun` 桌面端：`ConndServer` 逐跳与端点策略/审计门禁及单跳活跃 SSH 连接复用、`DesktopHub` 薄命令层（`xshun-tauri` 零 `xshun-secrets` 依赖）、`EndpointPanel.tsx` / `DesktopPane.tsx` 双轨输入与 `TerminalPane` 同屏分屏。

## 2. Pixel 9 Pro 真机实测结果（2026-12-25）

测试设备：所有者连接的 Google Pixel 9 Pro（`caiman`，Android 17 / API 37，`arm64-v8a`，内核当前页大小 `4096`）。集成测试入口 `integration_test/rdesk_real_device_test.dart` 运行于隔离调试包 `top.xdwa.shun.debug`，不触碰正式包数据、系统网络与输入法设置。

### 2.1 `RDESK_SCENARIO=full`（全部断言一次通过，`All tests passed!`）

1. **内置 16 KiB `libshun_desktop_core.so` + `SurfaceProducer` GPU 零拷贝纹理 + RFB 3.8 / ZRLE**：
   - `rfb.textureId=0`：真机成功加载 `libshun_desktop_core.so`，经 `DesktopSurfaceChannel` `SurfaceProducer` 与 JNI `ANativeWindow` 挂载 `Texture(textureId: 0)` 并完成 ZRLE 帧推流；当次口令 `Uint8List` 在握手返回时全部字节清零。
   - `rfb.loopbackListenBeforeDuring=0 -> 0`：读取 `/proc/self/net/tcp` 与 `/proc/self/net/tcp6` 核实内嵌远控建立前后 `127.0.0.1` 处于 `TCP_LISTEN` 的端口数均为 `0`。
2. **双通道键鼠与中文输入法提交 + `>= 48dp` 修饰键热区**：
   - `desktop-mod-ctrl` 实测尺寸满足 `>= 48dp`；单次点按 `Ctrl` 锁存后依次输入 `'c'` 与中文「你好真机」，服务端经匿名 `PosixSocketPair` 完整收到 `XK_Control_L` 按下、`0x0063` 按下抬起、`XK_Control_L` 自动释放以及 `0x01004f60` / `0x0100597d` / `0x0100771f` / `0x0100673a` 共 12 个按键事件（`rfb.dualChannelKeysyms=12`）。
3. **远控 GPU 纹理 + 真实 `libghostty.so` 终端抽屉同屏共存**：
   - 横向滚动 `DesktopModifierBar` 点开终端开关，`rfb.coScreenGhosttyDrawer=mounted`，真实 `GhosttyTerminalAdapter` 与 GPU `Texture(textureId: 0)` 同屏渲染与收起无焦点死锁或崩溃。
4. **多跳隧道断流 `< 1s` 不透明告警横幅**：
   - 主动掐断首跳跳板通道后 **88 ms**（首次预跑实测 **73 ms**，均远低于 `1000 ms` 门限）弹出 `desktop-interrupted-banner`，`Material` 背景 `alpha == 1.0`（不透明，不与底层桌面像素叠字），且未发生静默直连重拨。
5. **10 轮真实 `socketpair` + `SurfaceProducer` + `ANativeWindow` 开关 FD 斜率核验**：
   - 热身 1 轮完成 Android `ImageReaderSurfaceProducer` / `GraphicBuffer` 共享缓冲池初始化后，连续开关 10 轮（累计新建并销毁逾 40 个套接字与图形缓冲描述符）并刷新光栅帧，`/proc/self/fd` 为 `264 -> 268`（10 轮净波动 `+4`，均值 `0.4`/轮，无逐轮线性 FD 泄漏）。
6. **内置 `libshun_desktop_core.so` RDP `CredSSP/NTLMv2` + `DISP` 动态重协商 + `X.224` NLA 降级硬拒**：
   - `rdp.textureAndDisp=tex=12 disp=640x360`：真机跑通 X.224 `PROTOCOL_HYBRID` → CredSSP v6 / NTLMv2 → MCS → `DisplayControl` DVC 动态调整至 `640×360`、16bpp Interleaved RLE 位图解码及 `Alt+Tab` 扫描码 + 中文「排障」UTF-16LE Fast-Path 报文校验；
   - `rdp.nlaDowngradeFailClosedMs=13`：当对端在 X.224 协商中尝试降级为 `PROTOCOL_RDP (0x00)` 时，引擎在 **13 ms** 内硬拒绝并销毁会话。
7. **真实 Android Binder IPC 插件 API v1.1（`example.shun.fixture.surface` / `shun.rustdesk.surface`）**：
   - `aapt2 dump permissions` 核实 `surface-author.apk` 未声明 `android.permission.INTERNET`；
   - `aidl.handshakeCheck=握手成功（插件核对了宿主证书），ping 往返正常`；
   - `aidl.surfaceSession=tex=14 geos=[320x240, 640x480] fds=270->273`：跨进程 `openSurfaceSession` 传入宿主 `Surface`、`tunnelStream` 与 `controlStream` `ParcelFileDescriptor`，插件渲染并回传 `0x81` 远端几何帧 `320×240`，随后 `resizeSurfaceSession` 变更为 `640×480` 并正常 `closeSurfaceSession` 与 `unbindService`，进程 FD `270 -> 273`。

### 2.2 `RDESK_SCENARIO=impostor`（换签阻断一次通过，`All tests passed!`）

- 卸载 `surface-author.apk` 并换装 `surface-impostor.apk` 后刷新发现：
  - `aidl.impostorStatus=PluginStatus.rejected (安装包证书与批准时不同（换签），已禁用，需要重新核验)`（`PLG04`）；
  - `aidl.impostorOpenBlocked=secretWiped=true`：调用 `AndroidAidlDesktopEngine.open` 被当场阻断抛错，未向冒充插件建立任何 `socketpair` 或移交口令，且调用方传入的临时口令缓冲原地清零。

### 2.3 正式签名最新版构建、16 KiB ELF 对齐核验与手机装机结果

- 构建 `build/app/outputs/flutter-apk/app-release.apk`（`top.xdwa.shun` `1.4.7+33`，仅 `arm64-v8a`，32.0 MB），使用项目正式发布密钥签名（证书 SHA-256 `9eac1da143c76115e6bfe257a738f2631ab898673fed8db1bb02da89dc367bb0`）。
- 经 NDK `llvm-readelf -lW` 逐一核验包内全部 6 个 `arm64-v8a` 原生库 `LOAD` 段对齐均 `>= 0x4000`（16 KiB）：
  - `lib/arm64-v8a/libapp.so`（SHA-256 前缀 `dc326b0d8105368c…`，`LOAD` 对齐 `0x10000`）
  - `lib/arm64-v8a/libflutter.so`（SHA-256 前缀 `34f4113ae93b2c70…`，`LOAD` 对齐 `0x10000`）
  - `lib/arm64-v8a/libghostty.so`（SHA-256 前缀 `8677d33984d970e3…`，`LOAD` 对齐 `0x4000`）
  - `lib/arm64-v8a/libshun_desktop_core.so`（SHA-256 前缀 `052b059f7aaaf106…`，`LOAD` 对齐 `0x4000`）
  - `lib/arm64-v8a/libdartjni.so`（SHA-256 前缀 `106e3d7ec31a3bfb…`，`LOAD` 对齐 `0x4000`）
  - `lib/arm64-v8a/libdatastore_shared_counter.so`（SHA-256 前缀 `d3e48717c9aa147e…`，`LOAD` 对齐 `0x4000`）
- 安装与收尾核验：
  - `top.xdwa.shun` `1.4.7 (33)` 已安装至 Pixel 9 Pro 并正常冷启动进入 `MainActivity`（进程存活核验通过）；
  - 临时测试夹具 `example.shun.fixture.surface` 与调试包 `top.xdwa.shun.debug` 均已卸载，避免抢占 `shun-uuremote://callback` 回调声明；
  - 手机原有的 `top.xdwa.xwshun`、`com.netease.uuremote` 与系统默认输入法 `com.tencent.wetype/.plugin.hld.WxHldService` 前后完全一致、零改动。

## 3. 门禁与已知未测边界

- 自动化门禁：`shun` `dart analyze lib test packages integration_test/rdesk_real_device_test.dart` 0 问题；`plan/v3/scripts/validate_plan.py` `"passed": true`（17 项 Schema 样例全过）；`git diff -- pubspec.yaml pubspec.lock` 0 差异；`xshun` `./scripts/arch-lint.sh` `20/20` 全绿。
- 明确边界：本轮真机集成测试中的 RFB / RDP 协议对端为受控协议字节流对端、AIDL v1.1 伴生插件为 Apache-2.0 参考骨架 `fixture-surface`；针对真实 Windows Server / xrdp、真实 Proxmox VE 集群票据及独立开源仓库编译的真实 RustDesk 伴生 APK 的生产联调不在本轮自动化夹具覆盖内，后续按实际授权环境另行验证。
