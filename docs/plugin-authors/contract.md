# 接口约定（插件 API 1.1）

> 对应插件 API **1.1**（2026-12-24）。宿主的插件 API 版本在「设置 → 插件（实验）」最底下；不是 1.1 时，先看这页有没有跟着改。

宿主和插件之间只有四样东西：清单里的**服务声明**、一份**描述符** JSON、一个 **AIDL 接口**（控制：握手、开关终端或远控画面会话、改尺寸），
加上每个会话专用的 **匿名 `socketpair` 文件描述符**（终端字节流，或远控的 `tunnelStream` + `controlStream`）与可选的 **`android.view.Surface`**。
没有别的通道：插件拿不到宿主的保险库、SSH 私钥、别的主机或别的插件的会话，宿主也不给插件执行命令、读文件、转发 Intent 的接口。

契约代码只有一份：`plugins/provider-sdk`（AIDL 在 `src/main/aidl/top/xdwa/shun/plugin/v1/`）。下面的数字都取自那里和宿主的实现，改了以那里为准。

## 1. 清单里要有什么

照 `plugins/example/app/src/main/AndroidManifest.xml`（终端插件）或 `plugins/fixture-surface/src/main/AndroidManifest.xml`（零 `INTERNET` 权限的内嵌远控伴生插件）：

| 要求 | 不满足时宿主怎么说 |
|---|---|
| 一个服务，带 `<action android:name="top.xdwa.shun.plugin.action.PROVIDER_V1" />` | 列表里根本没有你（宿主只查这个 action，不申请「查看全部应用」）|
| 这个服务 `android:exported="true"` | 「不兼容：插件服务没有导出，宿主无法绑定」 |
| 一个 App 里**只有一个**这样的服务 | 「不兼容：一个安装包声明了 2 个插件服务，只允许一个」 |
| 服务上 `<meta-data android:name="top.xdwa.shun.plugin.DESCRIPTOR" android:resource="@raw/…" />` 指向描述符 | 「不兼容：插件服务没有声明 top.xdwa.shun.plugin.DESCRIPTOR」 |
| 服务**不设** `android:permission` | 宿主绑不上。独立签名的插件没法用 signature 权限认宿主，认人放在每个调用里（第 4 节） |
| `<queries><package android:name="宿主包名" /></queries>` | API 35 模拟器上去掉也能握手（宿主绑定插件时系统自动让插件看见宿主），样例照写，原因见清单注释。样例里是 `${hostPackage}`，构建时从 `shunHostPackage` 填（正式版 `top.xdwa.shun`，调试版 `top.xdwa.shun.debug`） |
| 可选：一个导出的 Activity，带 `top.xdwa.shun.plugin.action.SETTINGS_V1` 和 `DEFAULT` category | 声明了多个时宿主不给入口，不替你挑 |

设置页：宿主详情页的「打开插件的设置页」用显式组件打开它，**不带任何 extras**。只有「可用」的插件才有这个入口。
设置存在插件自己的存储里，宿主看不到。它是导出的 Activity，任何 App 都能打开，别在里面放只该给宿主看的东西。

## 2. 描述符

放在 `res/raw/` 下的一个 JSON 文件。宿主批准之前**只读它**，不启动你的代码。结构定义：`plan/v3/contracts/plugin-manifest.schema.json`。

| 字段 | 必填 | 规则 | 样例里的值 |
|---|---|---|---|
| `schemaVersion` | 是 | 只能是 `1` | `1` |
| `pluginId` | 是 | `^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$`，≤128 字符。`builtin.` 开头的归宿主；`shun.mosh` 只认 Mosh 插件的证书。和设备上别的已可用插件重复会被拒 | `example.hello_terminal` / `shun.rustdesk.surface` |
| `displayName` | 是 | 1–80 字符，不含控制字符、方向控制符和零宽字符（`license`、`sourceUrl` 同） | `Hello 终端（样例）` |
| `version` | 是 | `x.y.z`，≤32 字符。建议和 `versionName` 一致 | `0.1.0` |
| `apiMajor` | 是 | 只能是 `1` | `1` |
| `apiMinor` | 是 | 0–999；仅用终端接口可写 `0`，使用 1.1 远控画面接口须写 `1` 及以上，见 [compatibility.md](compatibility.md) | `0` 或 `1` |
| `deployment` | 是 | 单独安装的插件写 `android-service`。`bundled` 是宿主自带的，单独安装的包写它会被拒；`external-app` 指 UU、RustDesk 那种外部 App | `android-service` |
| `capabilities` | 是 | 至少一个，不重复。宿主当前调用第三方插件的 `terminal-session` 与 `remote-desktop-surface`（1.1）。`route` 只许宿主自带的写 | `["terminal-session"]` 或 `["remote-desktop-surface"]` |
| `supportedRoutes` | 是 | 至少一个：`system-default`、`socks5-connect`、`proxy-jump`、`socks5-proxy-jump`、`provider-managed`、`host-tunnel`（1.1 新增：由宿主建好隧道并以 `socketpair` FD 移交字节流，插件自身无需联网权限） | 终端写 `["system-default"]`；受控隧道远控伴生插件写 `["host-tunnel"]` |
| `platforms` | 是 | `android-service` 只能是 `["android"]` | `["android"]` |
| `permissions` | 是（可为空） | 0–8 个，只能从下表选 | `["own-session-input-output"]` |
| `packageName` | `android-service` 必填 | 等于你的 applicationId，≤180 字符 | `example.shun.hello` |
| `serviceClass` | `android-service` 必填 | 声明插件 action 的那个服务的全名，≤220 字符 | `example.shun.hello.HelloProviderService` |
| `license` | 否 | ≤100 字符，建议用 SPDX 写法 | `Apache-2.0` / `GPL-3.0-or-later` |
| `sourceUrl` | 否 | 只许 `https://`，≤1024 字符 | 样例没写 |

- **多一个字段就整份拒绝**（「不允许的字段：…」）：任意命令、Intent、回调地址只能从多出来的字段混进来，所以字段集合是封闭的。
- 整个文件 ≤16 KiB（「描述符超过 16 KiB」）。
- **描述符里没有证书字段。** 宿主只认系统从安装包里读出的签名证书；插件自己说什么都不算。

权限（集合是封闭的，没有保险库、SSH 私钥、长期保存口令、执行命令、文件、后台读剪贴板这类东西）：

| 权限 | 宿主界面上的名字 | 用不用 |
|---|---|---|
| `own-session-input-output` | 本会话的输入输出 | 终端插件与 `remote-desktop-surface` 伴生插件都写它 |
| `own-session-ephemeral-secret` | 本会话的临时凭据 | Mosh 插件（`shun.mosh`）和需要一次性远控握手口令的 `remote-desktop-surface` 伴生插件使用；普通 `terminal-session` 插件别写 |
| `user-initiated-external-launch`、`own-provider-state`、`device-catalog-read` | 由你点击后打开外部 App / 插件自己的状态 / 读设备目录 | 第三方插件现在用不上 |

## 3. AIDL 接口（v1.0 基础 + v1.1 末尾追加）

插件实现 `IShunProvider`，宿主握手时交给插件一个回调 `IShunHost`。遵循 minor 只在末尾追加方法的二进制兼容铁律：

| 方法 | 引入版本 | 谁调、什么时候 | 插件要做什么 |
|---|---|---|---|
| `String handshake(int hostApiMajor, int hostApiMinor, IShunHost host)` | 1.0 | 宿主每次新建连接时先调它。「连接测试」「会话测试」在已经连着时沿用旧连接，不再调 | 认人；核对版本（需要 1.1 的画面插件在 `hostApiMinor < 1` 时抛 `IllegalStateException`）；记下 `host` 并 `linkToDeath`；**返回清单里那份描述符**（宿主核对其中的 `pluginId` 和批准的一致） |
| `long ping(long nonce)` | 1.0 | 连接测试 | 认人；原样返回 `nonce` |
| `void openSession(String handle, long generation, int cols, int rows, ParcelFileDescriptor stream)` | 1.0 | 开终端会话 | 认人；用 `ProviderSessions.open(handle, uid, generation, …)` 记下；在**自己的线程**里开始读写 `stream`，先回报 `active`；立即返回（不做终端的纯画面插件关闭 `stream` 并抛 `UnsupportedOperationException`） |
| `void resizeSession(String handle, long generation, int cols, int rows)` | 1.0 | 终端尺寸变了 | 认人；`ProviderSessions.require` 核对；记下新尺寸；回报 `resized:COLSxROWS`。别在这里写 `stream`（可能阻塞 Binder 线程） |
| `void closeSession(String handle, long generation)` | 1.0 | 宿主关终端会话 | 认人；`ProviderSessions.remove`；关掉流，会话线程回报 `closed`。重复调用、不存在的会话直接返回 |
| `void openMoshSession(…, String udpHost, int udpPort, byte[] printableKey)` | 1.0 | 只有 Mosh 插件会被调 | **不做 Mosh 也要实现**：`Arrays.fill(printableKey, (byte) 0)` 清零、关掉 `stream`、抛 `UnsupportedOperationException` |
| `void openSurfaceSession(String handle, long generation, Surface surface, int widthPx, int heightPx, int densityDpi, ParcelFileDescriptor tunnelStream, ParcelFileDescriptor controlStream, byte[] ephemeralSecret, String optionsJson)` | **1.1** | 宿主为声明了 `remote-desktop-surface` 且 `apiMinor >= 1` 的插件开启内嵌远控画面会话 | 认人；`finally` 块里**立即将 `ephemeralSecret` 原地清零**（不做画面的 1.0 终端插件在此清零 `ephemeralSecret`、关闭 `tunnelStream` 与 `controlStream`、释放 `surface` 并抛 `UnsupportedOperationException`）；在独立工作线程接管 `tunnelStream` 与 `controlStream`、将解码帧渲染到 `surface`，首先回报 `active` |
| `void resizeSurfaceSession(String handle, long generation, int widthPx, int heightPx, int densityDpi)` | **1.1** | 宿主远控视口像素尺寸或 DPI 改变 | 认人；核对会话归属；更新渲染缓冲尺寸并通知远端（如动态分辨率通道），回报 `resized:<widthPx>x<heightPx>` |
| `void closeSurfaceSession(String handle, long generation)` | **1.1** | 宿主关闭远控画面会话 | 认人；移除会话、关闭 `tunnelStream` 与 `controlStream`、释放 `Surface`，工作线程回报 `closed`（幂等） |

宿主回调（都是 `oneway`，调用不会阻塞你的线程）：

| 方法 | 用途 |
|---|---|
| `onProviderEvent(long generation, long sequence, String event)` | 插件级事件，比如握手后报一个 `ready`。宿主插件页「事件」里显示「插件回报 · 包名 · ready（序号 1）」。`sequence` 每次连接从 1 递增，不递增的丢掉 |
| `onSessionEvent(String handle, long generation, long sequence, String state)` | 终端或远控画面会话状态，见第 5 节 |

两个回调的字符串都 ≤64 字符，超了直接丢。

## 4. 认人：每个方法第一行

```java
int uid = verifier.requireTrustedCaller();   // CallerVerifier(context, 宿主包名, {宿主证书 SHA-256})，包名样例从 shunHostPackage 来
```

- 它用 `Binder.getCallingUid()` 查出调用方的包名，再从系统读这个包**当前**的签名证书，必须是你在 `shunHostSha256` 里写的那张。
  不是就抛 `SecurityException`，宿主那边显示「插件拒绝了宿主：…」。
- **为什么不能只在 `onBind` 查**：宿主绑定你之后，别的 App 用同样的 Intent 去绑，系统直接把同一个 Binder 给它，`onBind` 根本不会再被调用（模拟器上实测）。
- **别信 Intent 里的任何东西**：extras 里的「调用方包名」之类是对方随便写的。
- 要在任何 `Binder.clearCallingIdentity()` 之前调。每次都重新读证书，不缓存：包可能被卸载后换一张证书装回来。
- **注意方法失败时的资源清理**：如果 `openSurfaceSession` 或 `openMoshSession` 在 `requireTrustedCaller()` 之前或之后抛异常，务必要在 `finally` 里把传入的 `byte[] ephemeralSecret` / `printableKey` 清零，并关闭传入的 `ParcelFileDescriptor`、释放 `Surface`，防止 FD 或敏感字节滞留（参考 `plugins/fixture-surface` 与 `plugins/example`）。

## 5. 会话：终端字节流、远控双通道与状态

### 5.1 终端会话（`openSession`）

宿主建一对 `socketpair`，自己留一端，另一端作为 `openSession` 的 `stream` 交给你。终端数据只走这里，不经 Binder。

| 方向 | 是什么 | 注意 |
|---|---|---|
| 你读到的 | 用户的输入，终端原样字节 | 回车是 `\r`（0x0d），退格是 0x7f，方向键是 `ESC [ A` 这类序列；中文是 UTF-8，一个字可能被拆在两次 `read` 里 |
| 你写的 | 终端要显示的东西 | 换行写 `\r\n`。只写 `\n` 在真终端上下一行不回行首（会话测试里标成 `^J`）。颜色、光标用 ANSI 转义序列 |
| 读到 EOF | 宿主关了它那端 | 清理，回报 `closed` |

### 5.2 内嵌远控画面会话（`openSurfaceSession`，1.1 新增）

宿主同时交给插件三样低开销数据面句柄：

1. **`Surface surface`**：来自宿主 Flutter `TextureRegistry.createSurfaceProducer()` 的 GPU 纹理消费端，插件在自己的进程内通过 `ANativeWindow` / `Canvas` / `MediaCodec` 直接把远端画面画上去，主界面 `Texture(textureId)` 零拷贝合成；
2. **`ParcelFileDescriptor tunnelStream`**：宿主 `TunnelSupervisor` 已按主机代理与多跳 SSH 跳板链打通的受控双向字节流（匿名 `socketpair` 一端，`0` 本地 TCP 监听端口）。底层跳板一旦断网，宿主在 `< 1s` 内关闭宿主端使插件即刻读到 EOF，绝不回退直连；
3. **`ParcelFileDescriptor controlStream`**：定长 4 字节小端帧头 `[u8 frame_type, u8 flags, u16 payload_len_le]` 的双向控制流（定义与 `packages/plugin_api/lib/src/desktop_surface.dart` 逐字节同构）：
   - 宿主 → 插件：`0x01` `PointerEvent`（16B：直点/虚拟触控板模式、动作、按键掩码、逻辑坐标 `f32 x/y`、滚轮 `f32`）、`0x02` `KeyScancode`（4B：AT Set 1 XT 硬件扫描码 + `down`/`extended_e0` 标志位）、`0x03` `ImeUnicodeCommit`（`<= 1024B` UTF-8 文本，承接中文输入法整词上屏）、`0x04` `ClipboardText`（用户显式触发的受控文本剪贴板）；
   - 插件 → 宿主：`0x81` `RemoteGeometryChanged`（8B：远端逻辑宽高与光标形态）、`0x82` `MetricsSample`（8B：`fps_x10`、`rtt_ms`、`kbps`）、`0x04` `ClipboardText`。

### 5.3 状态（`onSessionEvent` 的 `state`）

| state | 什么时候发 | 宿主怎么处理 |
|---|---|---|
| `active` | 开始收发/渲染之后，先发它 | 会话进入运行态。不发的话一直停在连接握手中 |
| `resized:COLSxROWS` / `resized:WIDTHxHEIGHT` | 收到 `resizeSession` 或 `resizeSurfaceSession` 后 | 确认新终端行列或远控画面尺寸 |
| `closed` | 会话结束、流已关 | 宿主记录正常停止并释放纹理/标签 |
| `failed:<原因>` | 你这边的运行时出错退出了 | 记下原因，会话按「中断」收尾（远控工作台立即弹出不透明中断横幅，不静默重拨） |

- `ProviderSessions` 把句柄、调用方 UID、代次绑在一起，三样都对上才放行；「没有这个会话」和「是别人的会话」给同一句错误，免得被拿来探测别人的句柄。
- `sequence` **每个会话从 1 开始递增**；`generation` 原样用宿主给的。代次不对、序号不增的事件宿主直接丢，已关的会话不会被迟到的 `active` 复活。
- **线程**：所有 AIDL 会话方法都要立即返回，读写与解码放在会话自己的线程。关流之前先 `Os.shutdown(fd, SHUT_RDWR)`：只 `close` 叫不醒阻塞在 `read` 上的线程。
- **宿主进程死了**：握手时对 `IShunHost` 做 `linkToDeath`，回调里 `ProviderSessions.dropOwner(uid)` 拿到它开的全部会话、逐个关掉并释放 `Surface`。
- **插件进程死了**：宿主把它的会话记成「中断：插件进程没了」，绝不静默重连。

## 6. 出错时抛什么、宿主显示什么

| 在哪抛 | 抛的 | 宿主显示 |
|---|---|---|
| 任何方法 | `SecurityException`（`CallerVerifier` 抛的） | 「插件拒绝了宿主：…」 |
| `handshake` | `IllegalStateException` | 「连接失败：插件不接受宿主的 API 版本：<你的原话>」 |
| `handshake` | 别的运行时异常（`UnsupportedOperationException` 等） | 「连接失败：插件握手出错：<异常类名> <原话>」。握手里建议统一抛 `IllegalStateException` |
| `handshake` | 返回的描述符 `pluginId` 和批准的不同 | 「插件握手时自称 X，与批准的 Y 不符」 |
| 其他方法 | `IllegalStateException`、`IllegalArgumentException` | 「插件拒绝：<原话>」 |
| 其他方法 | 别的运行时异常 | 「插件出错：<异常类名> <原话>」 |
| 任何方法 | 进程在调用中死了 | 「插件进程已不在」「握手时插件进程退出」 |

只用上面这几种异常。Binder 只把 `SecurityException`、`IllegalArgumentException`、`IllegalStateException`、`NullPointerException`、
`UnsupportedOperationException` 等少数几种原样带回调用方，别的类型带不回来。不支持的事就明确抛，**别返回假成功、空结果**。

## 7. 宿主保证什么、不保证什么

保证：

- 批准之前不启动你的代码；只用显式组件绑定你声明了 action 的那个服务；每次连接前再核一次证书仍是批准时那张。
- 证书变了（换签）、描述符多申请了能力或权限、`apiMajor` 变了，都会停下来让用户重新核对，不自动扩大批准。
- 你的插件出错（抛异常、进程死掉）只影响它自己的会话，宿主和别的会话照常。

不保证、也管不了：

- **你的插件是独立的 App，有它自己的系统权限。** 若插件自己申请了 `INTERNET` 权限，宿主管不住它自己联网；若你的远控伴生插件走 `supportedRoutes: ["host-tunnel"]`，请像 `plugins/fixture-surface` 一样在 `AndroidManifest.xml` 中**不申请 `INTERNET` 权限**，从系统层面杜绝旁路外联。
- 你的插件看得到它自己会话里的全部数据（用户敲的每个键、远控画面上的像素）。
- 宿主不替你保存设置、不替你更新、不下载任何东西。

## 8. Dart 那一半（`packages/plugin_api`）

宿主用它判定插件能不能用：描述符解析（`PluginDescriptor.parse`）、准入（`AdmissionPolicy`）、路线判定、终端与 `DesktopSurfaceRuntime` 控制帧编解码。
你写插件用 Java/Kotlin，**不需要**它；唯一用得上的是构建前自查（README 第 4 步），它跑的就是宿主这套代码，报的话一字不差。
