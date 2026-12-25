# 主机服务书签与受控内网网页架构决策（R52）

- **状态**：已冻结并落地（2026-12-25）
- **对应任务**：`R52`（主机服务书签与受控内网网页，来源 `plan/v3/docs/20-reference-apps.md`、`S76`–`S78`）
- **关联约束**：`RTE04`（代理/跳板失败绝不降级直连）、`SEC05`（保险库导出与诊断日志不泄露敏感面）、`R24`（借用当前代次 SSH 会话租约，会话关闭即失效）

## 1. 背景与问题定义

运维过程中，目标 SSH 主机或其所在内网常常运行仅监听回环或内网地址的管理面与状态接口（如 `127.0.0.1:3000` Grafana、`127.0.0.1:8006` Proxmox VE、`127.0.0.1:9000` Portainer、Prometheus/Health JSON 端点、容器控制台 WebSocket 等）。

参考同型产品（如 NovaScale 的内网网页入口）时，移动端若盲目内嵌系统 `WebView` 或直接调用外部浏览器，会触发四类高危安全与路由泄漏：

1. **Web 运行时绕过用户指定路线（Direct 泄漏）**：部分请求走 SSH 隧道，而 DNS、WebSocket、WebRTC、重定向或子资源偷偷直连手机系统网络。
2. **外部浏览器假承诺**：外部浏览器使用手机系统网络，无法继承 `shun` 内部的 SSH 隧道、SOCKS5/HTTP 代理或跳板机链；对 `127.0.0.1` 更会误连手机自身。
3. **TLS 全局忽略证书错误**：内网常见自签证书，若全局放行 `onReceivedSslError` / `badCertificateCallback = true`，将彻底丧失中间人防护且无法感知证书更换。
4. **特权桥与导出污染**：网页脚本获得终端/保险库桥接，或通过 `intent:` / `file:` / `javascript:` 触发本机动作；内网带路径/查询参数的服务 URL 与会话 Cookie 混入加密备份、云同步或诊断日志。

## 2. 停止条件核查：为何拒绝内嵌系统 `android.webkit.WebView`

`R52` 明确规定停止条件：

> **所选 Web 运行时不能覆盖全部请求路线就不提供内嵌访问；不自动打开端口、绑定所有网卡或绕过系统 VPN。**

我们对移动端候选 Web 运行时进行了逐项核查：

| 候选方案 | 地址与子资源 | DNS 解析位置 | WebSocket (`ws`/`wss`) | WebRTC / ServiceWorker | 按会话隔离（无全局代理/本地端口） | 判定 |
| --- | --- | --- | --- | --- | --- | --- |
| `android.webkit.WebView` + `shouldInterceptRequest` | 仅能拦截部分 GET，且丢弃 `POST`/`PUT` 请求体 | Chromium 遇到未拦截路径直接在手机侧做系统 DNS | **不经过** `shouldInterceptRequest`，直接走手机系统网络（Direct 泄漏） | WebRTC STUN/UDP 与 ServiceWorker 绕过回调 | 否 | **否决**（违反停止条件） |
| `androidx.webkit.ProxyController` + 本地托管 SOCKS | 走进程级全局代理 | 需额外建设托管 SOCKS5 并拦截 DNS | 走进程级代理，但无法按不同 SSH 主机/标签代次隔离 | WebRTC UDP 仍可绕过代理泄漏本机地址 | 否（全局污染 + 需后台常驻本地端口，`R52` 明确不默认建设托管 SOCKS） | **否决**（违反停止条件） |
| **受控隧道 HTTP(S)/WS 检视器 + 显式确认的 `127.0.0.1` 本地转发** | **100% 经当前 `SshLease` `direct-tcpip` 隧道** | **100% 由远端 SSH 主机侧解析（本机零 DNS）** | **100% 经同一隧道完成 `Upgrade: websocket` 握手与帧收发** | **零 JS / 零 WebRTC / 零 ServiceWorker** | **是（纯内存 `RawSocket` + BoringSSL `RawSecureSocket` 桥接，零 `bind` / 零本地端口）** | **采纳** |

结论：在不能 100% 封死 Chromium `WebView` 的 WebSocket / WebRTC / ServiceWorker 直连泄漏前，**拒绝**用系统 `WebView` 伪装“通用内网浏览器”；改为交付**零直连泄漏的「受控内网检视器（Read-Only Intranet Inspector）」**与**诚实说明边界后显式开启的 `127.0.0.1` 本地回环转发**。

## 3. 能力冻结与架构设计

### 3.1 仅本机加密保存的主机服务书签（`ServiceBookmarkStore`）

1. **存储边界**：
   - 按 `hostId` 分桶保存在本机 `FlutterSecureStorage`（Android `EncryptedSharedPreferences` 独立表 `shun_service_bookmarks`，iOS `KeychainAccessibility.first_unlock_this_device`）。
   - **绝不写入** `HostProfile.data` 或 `VaultPayload`：备份导出（`VaultExportService`）、云同步（S3 / WebDAV / GitHub Gist）、局域网扫码互传及连接/崩溃诊断日志均**零包含**服务书签 URL、TLS 固定指纹与 Cookie。
2. **严格 URL 校验（`IntranetServiceUrl`）**：
   - 仅允许 `http` 与 `https` 协议；硬性拒绝 `file:`、`intent:`、`javascript:`、`data:`、`blob:`、`vbscript:`、`content:` 等外部或脚本协议。
   - 拒绝在 URL 内嵌 `user:pass@` 凭据（防止明文口令落盘或随 Referer/日志外泄），拒绝控制字符与空白。
   - 显式规范化 Origin（`<协议> + <小写主机名> + <有效端口>`），为 TLS 指纹绑定与跨站认证隔离提供唯一依据。

### 3.2 零本地监听端口、零直连的受控传输（`TunneledIntranetClient`）

1. **全链路绑定 `SshLease`（零本机 DNS、零 Direct 降级）**：
   - 所有 HTTP、HTTPS、重定向、子资源获取与 `ws` / `wss` WebSocket 探测均通过 `SshLease.read((client) => client.forwardLocal(targetHost, targetPort))` 发起 SSH `direct-tcpip` 通道。
   - `targetHost`（包括内网域名或 `127.0.0.1`）原样通过 SSH 通道交由远端解析与连接；本机**从不调用** `InternetAddress.lookup` 或直接 `Socket.connect(targetHost, ...)`。
   - 当代理、跳板机或所属 SSH 会话断开/失效时，立即抛出 `ConnectionGone` / 隧道异常，**无任何 Direct 请求降级**。
2. **纯内存 `RawSocket` + BoringSSL `RawSecureSocket` 桥接（零 `bind`、零本地端口）**：
   - 为在纯 Dart 中复用操作系统 BoringSSL TLS 栈（`RawSecureSocket.secure`，支持完整 SNI 与系统根证书链校验）且不打开任何本地监听端口，`TunneledIntranetClient` 将 SSH `direct-tcpip` 字节流直接封装为纯内存 `RawSocket` 送入 BoringSSL 内存 BIO 过滤器。
   - 全程**零 `bind()` 系统调用、零临时套接字文件、零 IPv4/IPv6/UNIX 端口**，不绑定任何网卡，不绕过或干扰系统 VPN。
3. **所属会话关闭即刻全毁**：
   - 客户端订阅 `SshLease.lost`：一旦用户关闭终端标签、切换传输方式或底层 SSH 会话断开，所有在途 HTTP 流、TLS 套接字、WebSocket 连接与内存 Cookie 立即销毁。
4. **手动有界重定向与跨站认证隔离**：
   - 禁用自动重定向，手动处理 `301`/`302`/`303`/`307`/`308`（上限 5 跳）。
   - 每一跳均重新校验协议白名单（若重定向到 `file:`、`intent:`、`javascript:` 等非 HTTP(S) 协议立即阻断）并重新经同一 SSH 隧道拨号。
   - **跨站不透传认证**：一旦重定向前后 Origin（协议 + 主机 + 端口）发生变化，无条件剥离 `Authorization`、`Proxy-Authorization` 请求头，且内存 Cookie 罐按 `(host, path, secure)` 严格隔离，绝不跨站发送。
   - **纯内存瞬时 Cookie**：`IntranetSessionCookieJar` 仅驻留内存，随检视页关闭或 SSH 会话断开立即清空，永不落盘、永不入导出。

### 3.3 TLS 证书校验与按站点/指纹单独信任

1. 默认使用系统可信根证书库（`SecurityContext(withTrustedRoots: true)`）与目标主机名校验。
2. **无全局忽略开关**：不提供任何“忽略全部 SSL 错误”选项。
3. **按 Origin 绑定 SHA-256 指纹**：
   - 遇到自签或系统未信任的 X.509 证书时，计算证书 DER 的 `SHA-256` 指纹，按站点 Origin（协议 + 主机 + 端口）查询本机 `ServiceBookmarkStore`。
   - **未信任过**：中止自动放行，向用户展示站点 Origin、证书主题/颁发者、有效期与完整 `SHA-256` 指纹，仅在用户单独确认后为该 Origin 记录该指纹。
   - **已信任但指纹变化**：立即阻断连接并报证书指纹变更警告（防中间人替换），需用户核实并显式移除旧指纹后方可重新确认。

### 3.4 受控只读检视器与外部浏览器 / 本地回环转发边界

1. **受控内网检视页（`IntranetInspectorScreen`）**：
   - 零 JavaScript 执行、零终端/保险库特权桥。
   - 展示状态码、最终 Origin、重定向轨迹、TLS 校验状态（系统根信任 / 已固定自签 SHA-256 / 明文 HTTP）、响应头摘要、格式化 JSON / 纯文本 / HTML 标题与正文摘要，以及提取出的页面链接与子资源（点击仅在检视器内继续经同一隧道加载，危险协议直接标红拦截；`ws`/`wss` 链接支持经同一隧道发起 RFC 6455 WebSocket 连通性握手核验）。
2. **外部浏览器诚实说明与显式本地转发（`HostServicesSheet`）**：
   - 当主机配置了代理/跳板机，或目标地址为远端回环（`127.0.0.1` / `localhost` / `::1`）及内网地址时，点击「外部浏览器」**不会假装直跳**，而是明确说明：**外部浏览器使用手机系统网络，无法继承 App 内的 SSH、代理或跳板路线**。
   - 提供**仅显式触发**的「开启本机 `127.0.0.1` 转发」动作（复用 `PortForwardController.startLocal`，严格绑定 `InternetAddress.loopbackIPv4`，绝不绑定 `0.0.0.0`），并在确认框中明确说明同机边界：**开启期间本机（同一台手机上）正在运行的其他应用也可访问该 `127.0.0.1:<端口>`；关闭所属 SSH 标签或点「停止」后端口立即关闭**。

## 4. `R52` 专项验证矩阵

| 验收项 | 验证场景 | 预期结果 | 对应自动化测试 |
| --- | --- | --- | --- |
| 路线全覆盖与零 Direct | 内网域名/IP 的 HTTP、HTTPS、重定向、子资源与 `ws`/`wss` WebSocket 请求 | 100% 走注入的隧道连接器（`targetHost` 原样送入隧道，本机 0 次 DNS / 0 次直连 TCP）；代理或隧道失败时立即失败，0 次 Direct 请求 | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
| 会话生命周期绑定 | 所属 `SshLease` / 会话关闭时存在活跃 HTTP 流或已升级 WebSocket | 活跃连接与内存 Cookie 立即销毁，后续请求全部报会话已断开 | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
| 零自动开端口 | 创建书签、打开书签面板、在检视器内请求 HTTP/HTTPS/WS | 全程 `PortForwardController` 转发数为 `0`，不绑定任何 TCP 端口或网卡 | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
| 外部浏览器与本地转发边界 | 走代理/跳板或 `127.0.0.1` 书签请求外部浏览器访问 | 先拒绝直接外跳并展示路由与同机边界说明；仅在用户显式点击确认后才在 `127.0.0.1` 开启本地转发 | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
| TLS 校验与自签按站点指纹确认 | 自签 HTTPS 站点首次连接、确认固定后重连、其它端口自签站点、服务端换证 | 首次拦截并呈现 SHA-256 指纹；确认后仅该站点+端口放行，同主机其它端口仍拦截；服务端证书更换立即阻断 | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
| 禁外部危险协议与跨站隔离 | 书签输入、HTML 链接或 `302 Location` 指向 `file:`/`intent:`/`javascript:`；跨 Origin `302` 携带 `Authorization` 与 `Cookie` | 危险协议全部拦截；跨 Origin 重定向自动剥离 `Authorization` 且不透传原站点 `Cookie` | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
| 导出与日志零泄露 | 保存含敏感内网路径/查询参数的书签、固定指纹并写入会话 Cookie 后执行 `VaultExportService` 导出 | 导出的保险库密文解密载荷与主机 JSON 中 0 处包含书签 URL、查询令牌或 Cookie | `test/web/r52_intranet_bookmarks_and_web_test.dart` |
