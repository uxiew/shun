# shun 本机手册

Netcatty-mobile 的实验 fork，叫 shun（分支 `shun/v3`，remote `origin` = `uxiew/shun`，所有者说推之前不 push）。这里只讲在这台 Mac 上怎么跑、怎么测、怎么装、怎么清理。
App 怎么用看 [使用手册](../user/README.md)；做什么、做到哪看 `plan/v3/STATUS.md`。命令都在仓库根目录执行。

## 1. mise 固定 Zig，再 source 环境

`mise.toml` 只为本项目固定 Zig 0.16.0。全局 Homebrew 的 Zig 0.17.0 保留，其他项目不受影响；不要修改 Ghostty 版本检查来兼容 0.17。Flutter 使用 3.47.7 / Dart 3.13.5，当前主锁文件只更新了新 Flutter 必需的 5 项依赖。

```bash
# 下载前可按本机配置执行 proxy；首次执行 mise install 只安装本项目缺少的工具。
mise install zig@0.16.0
export SHUN_ZIG_EXECUTABLE="$(mise which zig)"
# 这台 Mac 上的位置；JAVA_HOME 已由 mise 全局设好。别的机器按实际位置设，见仓库外的 ../MIGRATION.txt。
export FLUTTER_SDK=/opt/homebrew/share/flutter
export ANDROID_HOME="$(cd ../.toolchain/android-sdk && pwd)"
source ../.toolchain/env.sh
# source 会把旧包装器放在最前；新 Flutter hooks 不传自定义变量，须用真实二进制路径。
export PATH="$(dirname "$SHUN_ZIG_EXECUTABLE"):$PATH"
# docker 在 OrbStack 自己的目录里，不在默认 PATH 上；只跑单测、不起测试环境可以不加。
export PATH="$HOME/.orbstack/bin:$PATH"
flutter --version               # 3.47.7 / Dart 3.13.5
zig version                     # 0.16.0
```

以上只影响当前终端；不用 `mise use --global`，也不用卸载 Homebrew 的 Zig。仓库外 `../.toolchain/env.sh` 与旧 Zig 包装器未修改。若 native 下载报 HTTP 400，本机已复现为 Zig 与当前代理的组合问题：仅对构建命令移除六个代理变量再试，保留 localhost 的 NO_PROXY，不改 App 的 RoutePlan：

```bash
env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
  flutter test --no-pub -j 1 test/remote_entry_migration_test.dart --reporter expanded
```

不做的后果：`flutter test` 全部在 loading 阶段报 `HttpException: Connection closed before full header was received`
（shell 设了 `http_proxy` 没设 `no_proxy`）；`emulator -list-avds` 看不到本项目的 AVD（它们在 `../.toolchain/avd`）；
没加 OrbStack 那行，测试环境的 `up.sh` 报 `docker: command not found`，看着像没装 Docker，其实 OrbStack 一直开着
（10-21 有一条状态记录就因此写成了「这台 PATH 里没有 docker」、测试环境起不来）。

## 2. 测试

R39 首批：`HostProfile.protocol` 用 `unknown` 表示明确但不支持的协议，只有缺省/null 继续按旧 SSH 处理；原始 JSON 不改。RoutePlan 在拨号前拒绝未知目标/跳板，列表和 `UnsupportedConnectionPage` 不把未知字段当 SSH 配置解析。`ConnectionEndpointFields` 负责地址/用户名/端口显示与校验，草稿、凭据、路由仍由 HostEditor 及现有 RoutePlan 管理；Telnet 不索要未使用的 SSH 用户名。SSH/Mosh 保存时保留 Mosh 端口范围，仅在 Mosh 表单校验和运行时使用。定向回归见 `test/host_route_editor_test.dart`、`test/vault_model_test.dart`、`test/route_fail_closed_test.dart`。

R39 独立远控：`domain/vault/remote_entry.dart` 定义仅本机的条目元数据；`infrastructure/storage/remote_entry_store.dart` 负责一次性迁移和加密快照的写入/读回验证；两个 provider 的 typed store、controller 仍分别管理自己的秘密和调用。存储文件/钥匙串 namespace 不变，新增 `rustdesk.entries.v2` / `uuremote.entries.v2`，每个快照同时保存条目、绑定及 UU pending。v1 键仅保留作恢复副本；只要 v2 存在，读取损坏也不回退旧数据，避免复活已删除条目/已消费回调。恢复旧副本不是自动回滚，需先确认当前数据和待回调已失效，不能直接降级 App 复用旧 pending。

旧 owner ID 在各 provider namespace 内继续作为本地条目 ID，源 SSH ID 和目录引用另存为显式关联元数据；新建条目不关联任何 SSH 主机。`deviceLinksOf` 接收迁移后的条目元数据，不按名称/IP 合并，SSH 删除后仍能保留原有跨 provider 关联。迁入条目保留旧路由提示，发起时复核仍在的源主机路线；外部远控永不继承 SSH 路由。`ConnectionTypeScreen` 只选择类型/探测可用性，不连接、不授权；新建 SSH/Mosh 共用表单并可互换；编辑旧条目仍保留原协议转换入口，用于修复带残留路线的旧插件配置。首页远控列表和条目编辑操作已拆成共用 widgets，旧主机详情入口不再保留。

新增定向入口：`test/remote_entry_migration_test.dart`（完整迁移、读写中断、冷启动待回调、删除和设备关联），`test/connection_type_screen_test.dart`（类型入口/无 SSH 字段/客户端状态），并回归原 RustDesk、UU、HostEditor 和路由测试。设备脚本的环境、安全检查与四阶段流程见 [R39 Android 验收](r39-device-acceptance.md)。**本轮执行结果只看 `plan/v3/evidence/R39.md`，测试文件存在不代表已通过。**

R41 主机编辑页（分区、高级折叠、底部操作栏）的定向入口是 `test/host_editor_r41_test.dart`；Mosh 覆盖项和测试连接的只读 tmux 查询在 `test/mosh_fixture_test.dart` 的 R41 两组（要先 `tool/mosh-fixture/up.sh`，含 Debian 那台 moshalt）。键盘弹出时真实触摸点保存、真实返回键要确认，在模拟器上用 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r41-device.py` 跑（用法、拦截哪些设备见脚本开头）。结果只看 `plan/v3/evidence/R41.md`。

R43 主机列表：菜单里列哪些项在 `lib/application/vault/host_actions.dart`（纯判断，不碰网络），Tailscale 分节的数据在 `lib/application/tailscale/catalog_overview.dart`（只读本机缓存，只有 `refresh` 发请求）。定向入口 `test/vault_host_menu_test.dart`、`test/vault_catalog_section_test.dart`、`test/connection_switch_test.dart` 的「主机菜单（R43）」组。模拟器上先起 `tool/fixture-environment/up.sh`，再 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r43-device.py`：脚本自己起假 Tailscale API、转 18480 / 22201、截图，跑完清掉 App 数据；模拟器上要是先手动存过主机也没关系，开跑前会 `pm clear`。结果只看 `plan/v3/evidence/R43.md`。

R24 借用标签连接的功能（文件、转发、性能监控面板）：怎么借、三种结果、绕开的 dartssh2 坑见 [architecture.md 「借用标签连接的功能」](architecture.md#借用标签连接的功能r24)。先跑不连网的 `flutter test --no-pub test/r24_borrowers_test.dart`（约 3 秒），再起 `tool/fixture-environment/up.sh` 跑 `flutter test --no-pub test/integration_ssh_fixture_test.dart --plain-name R24`（约 10 秒，会杀容器里的 sshd 会话）。设备上从主机 ⋮ 菜单进文件页那一段：模拟器开好、拿了锁（第 3 节）以后 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r24-device.py`，约 2 分钟，docker 要在 PATH 里（脚本按测试的 `R24 KILL` 标记去杀容器里的会话），跑完清掉 App 数据。结果只看 `plan/v3/evidence/R24.md`。

R59 安全密钥：不连网的 `flutter test test/security_key_test.dart test/security_key_prompt_test.dart test/security_key_actions_test.dart`；对真 OpenSSH 的 `flutter test test/security_key_fixture_test.dart`（先起测试环境）；Kotlin 那头 `(cd android && ./gradlew :app:testDebugUnitTest --tests '*SecurityKeyOperationsTest*')`，是真 yubikit 对假钥匙。真钥匙的走法见 `plan/v3/evidence/R59.md`。

R25 连接日志：值从哪来、存在哪、哪些名字不能改见 [architecture.md 2.10](architecture.md#210-连接日志r25)。不连网的 `flutter test --no-pub test/r25_connection_events_test.dart test/r25_connection_log_screen_test.dart test/r25_probe_record_test.dart`（约 10 秒）；起了 `tool/fixture-environment/up.sh` 再跑 `flutter test --no-pub test/integration_ssh_fixture_test.dart --plain-name 'R25 连接日志'`（约 5 秒，会杀 ssh-edge 里的 sshd 会话）。设备上：模拟器开好、拿了锁以后 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r25-device.py`，约 1.5 分钟，docker 要在 PATH 里；脚本在清除前把 App 的记录文件拷到证据目录、在本机再查一遍有没有登录信息和地址，跑完清掉 App 数据。结果只看 `plan/v3/evidence/R25.md`。

F31–F37 走查（会话总览的真实单指、两指触摸、中文字体下性能监控和凭据各页的布局）：不用测试环境，开好模拟器、拿锁，再 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r70-device.py`，约 2 分半，截图在 `../.toolchain/artifacts/r70-device-<时间>/`。会话是塞进去的，没有真 SSH，所以性能监控各页都读不到数，这里只证明手势和布局，不证明登录。报 `Could not resolve androidx.test:runner:1.2+` 见第 7 节。

R77 Tailscale 失败页：不连网的 `flutter test --no-pub test/connection_diagnosis_test.dart`；真 OpenSSH、模拟器上真连接失败和拉起 App 的走法见 `plan/v3/evidence/R77.md`。

MON01（性能监控面板的三个入口、真数据、真断线）：先起 `tool/fixture-environment`，开好模拟器、拿锁，再 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r68-device.py`，约 2 分钟。结果只看 `plan/v3/evidence/R68.md`。

R67 / TSC11（Tailscale 状态自动刷新）：不用测试环境，开好模拟器、拿锁，再 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r67-device.py`，约 11 分钟，每一步都要真等 60 秒的间隔。真前后台切换、真实时钟、真 HTTP，Tailscale API 是本机假服务器。脚本最后自己核对假 API 的日志：后台 0 次、429 和 401 之后 70 秒内 0 次，这些在界面上看不出来。mock 测试抓不到页面和自动读同时 reload 的那种问题（11-01 真撞到了：自动刷新没启动，单测全过）。

R25 / UX04（从常见错误进诊断、看实际引擎和路线）：同样先起测试环境、开好模拟器、拿锁，再 `SHUN_R39_AVD=shun-r39-a30 python3 tool/r25-ux04-device.py`，约 2 分钟（不用 docker 命令）。它跑 `integration_test/r25_ux04_test.dart`：直连密码错、经 SOCKS 密码错、代理连不上（模拟器的 1 号端口）、代理配置被删，各看失败页提示、实际路线和连接日志，再看主机详情、「选择连接类型」和设置里的终端引擎。页面上的字以 `UX04 <键>=<值>` 打在输出里，截图和日志在 `../.toolchain/artifacts/r25-ux04-<时间>/`。类型面板的状态跟模拟器上装了什么走，`device.txt` 里记了装没装 Mosh 插件、RustDesk、UU。

SEC12（崩溃、通知、Intent、最近任务、整机日志里有没有密码、私钥、按键、终端原文）：同样先起测试环境、开好模拟器、拿锁，再 `SHUN_R39_AVD=shun-r39-a30 python3 tool/sec12-device.py native`（再跑一遍 `java`），每遍约 1.5 分钟。`native` 用 `run-as … kill -SEGV` 弄崩（项目模拟器是 Play 镜像，没有 root），`java` 用 `am crash`。脚本每轮随机生成标记，跑完在两份 logcat、`dumpsys dropbox`（崩溃记录和 tombstone 全文）、通知、Activity、最近任务、App 私有文件里搜，只打名字和个数；还往 logcat 写一个对照标记，搜不到就算失败（说明搜索本身不灵）。两个坑：不加 `--no-uninstall` 的话 `flutter test` 一结束就卸掉 App，私有目录跟着没了，脚本打包时报 `truncated header`；`app_flutter/flutter_assets/kernel_blob.bin` 是调试包自己的代码，测试经 `--dart-define` 拿到的标记和登录会被编进去，脚本不搜这个目录，否则全是误报。结果只看 `plan/v3/evidence/R25.md` 第六部分。

LIFE06（反复开关标签后原生内存涨不涨）：同样先起测试环境、开好模拟器、拿锁。最接近发布包的量法是 `SHUN_R39_AVD=shun-r39-a30 python3 tool/life06-device.py view --profile --same-host --timeline-off --cycles 400 --every 100`，约 10 分钟（第一次要编 profile 包，再加约 7 分钟）；`view` 换成 `hidden` 就是只开关 SSH、不显示终端。每个采样点读三次 Native Heap（不 GC、Dart GC 后、再加 Java GC 后），按第一个采样点之后的斜率算每次涨多少，打在 `LIFE06HOST slopes` 那一行。想知道涨的是谁：加 `--heapprofd 100:400 --flutter-symbols <没裁符号的 libflutter.so>`（Android 10 以上；从哪下、怎么核对 Build ID 写在 `tool/heapprofd-summary.py` 开头），按库和调用方列出这几轮里分配了、没释放的；Dart 对象这层用 `--classdiff`（再加 `--retainers '类名@库,…'` 打引用链）。踩过的坑：

- 量之前别调 `getAllocationProfile`（DevTools 内存页、R20 的 `_heapAfterGc` 都会调）：调一次 Native Heap 多出 15–19 MB、不还。R20 / R22 记的「每次约 40 KiB」就是第 100 轮读数在它之前、第 500 轮在它之后量出来的。`--classdiff` 也要调它，那一轮的 Native Heap 读数不算。
- debug / profile 包里 Dart 时间线的记录器给每个异步事件 ID 存一条、不删，引擎每请求一帧发一个新 ID，所以原生内存按帧涨，和 App 无关；发布版引擎里这一步是空函数。不加 `--timeline-off` 量到的大头是它。
- debug 包的读数 GC 后也会上下跳约 2 MB（profile 包不跳，多半是 JIT），分不出每次 1 KiB 这个量级，要用 `--profile`。`--profile` 走 `flutter drive --no-dds`（不加 `--no-dds`，测试连自己的 VM service 报 `Connection refused`），包名 `top.xdwa.shun.profile`。
- 不加 `--same-host` 时每轮是一台新主机，连接日志会一直涨到一共 1000 条的上限，Dart 堆读数跟着涨。

结果只看 `plan/v3/evidence/R22.md`「LIFE06 复查」。

R81（UI 迁移前的截图/性能基线）：图库用 `SHUN_UI_GALLERY=<绝对目录> flutter test --no-pub -j 1 test/ui_gallery_test.dart`，需 macOS 的 Arial Unicode、Courier New 和 Flutter MaterialIcons 字体；未设目录或缺字体会跳过，不能算通过。当前生成浅/深 44 张图，没有自动 golden 比较，需实际看图；内存会话不证明 SSH，独立 SFTP 场景不证明远端传输。

profile 测量先按第 1、3 节准备环境、拿锁、启动项目模拟器，再启动 `tool/fixture-environment`，整个候选期间不要重建 fixture。只使用专用模拟器上的 `top.xdwa.shun.profile`，不接用户手机：

```bash
# 用一个未存在的新目录；以下步骤必须串行，四段都复用同一 APK。
SHUN_R39_AVD=shun-r39-a30 python3 tool/r81-ui-baseline.py build --output build/r81-profile-01
SHUN_R39_AVD=shun-r39-a30 python3 tool/r81-ui-baseline.py run --build-dir build/r81-profile-01 --stage lists
SHUN_R39_AVD=shun-r39-a30 python3 tool/r81-ui-baseline.py run --build-dir build/r81-profile-01 --stage panels
SHUN_R39_AVD=shun-r39-a30 python3 tool/r81-ui-baseline.py run --build-dir build/r81-profile-01 --stage terminal
SHUN_R39_AVD=shun-r39-a30 python3 tool/r81-ui-baseline.py run --build-dir build/r81-profile-01 --stage lifecycle
python3 tool/r81-ui-baseline.py summarize --build-dir build/r81-profile-01
```

正式 7 场景各热身 5 秒、采样 30 秒、重复 3 轮，另做 100 次真实连接/64 KiB 输出/关闭。每段重启进程，固定 100 条主机、4 个常驻真实 SSH 和 5 MiB VT；保留 21 份原始 FrameTiming、Dart/RSS/Native/TOTAL PSS 及清理结果。脚本核对源码（含本地 flterm/libghostty）、APK、fixture、SDK、视口和主题，不允许中途换候选。短冒烟要另建目录，在 build 加 `--smoke`、run 用 `--stage all`；smoke 永远不是正式基线。截图、构建和测量时不要并行跑其他 Flutter/设备测试。

产物先落在仓库内 `build/`；验收完成后把截图索引、原始帧、内存记录和摘要存档到本项目的 `../.toolchain/artifacts/`，再运行可能清空 build 的命令。不要把含临时测试凭据的 APK 或临时定义文件放进公开证据。未完成的阶段、失败日志和真实设备缺口保留；最终结论看 `plan/v3/evidence/R81.md`。R97 在相同环境/脚本口径下复验，API 30 模拟器读数不等于真机流畅度。

R40 的 `lib/presentation/vault/connection_route_editor.dart` 是共用链式编辑器，接收页面已有 `RoutePlan`，通过 `describeRoute` 显示已验证的节点；无有效计划时只显示草稿和错误。`connection_route_draft.dart` 管理选择及兼容字段，保留未修正的失效引用和旧内联配置；不读仓库、不执行网络请求。两页负责预览和提交，只有 `resolveRoutePlan` 决定路线规则。`domain/connection/jump_route_choices.dart` 是 RoutePlan 库的一部分，集中做有界展开、首跳代理候选及确认复核；`jump_route_choice_dialog.dart` 只展示方案并返回明确选择。确认前、来源变化后和后续跳板自带代理时均拒绝执行。

R40 确认信息保存在原 `hostChain` 的 `shunRouteConfirmation` 扩展中：只有版本、顺序、来源的非秘密路线信息和入口选择，没有密码或私钥。`hostIds`、`proxyProfileId` / `proxyConfig` 仍是完整平面路线，不迁移或修改其他主机；缺失/损坏/失效确认一律拒绝。旧客户端的确认语义未实测，不以 JSON 字段兼容冒充跨端执行兼容。

代理 UI 分为 `proxy_profiles_page.dart`（列表、选择、删除确认）和 `proxy_profile_editor.dart`（表单、旧内联配置另存）。`domain/connection/proxy_profiles.dart` 校验配置和确认范围；`VaultController.saveProxyProfile/deleteProxyProfile` 复用主机写入队列并复核旧配置、删除引用，调用现有仓库加密保存。未知桌面字段保留，删除不改主机引用；钥匙串/同步原有的直接 `replace` 路径并未因本轮改成统一事务队列。定向入口：

```bash
flutter test --no-pub test/connection_route_editor_test.dart test/host_route_editor_test.dart test/proxy_profiles_test.dart test/proxy_profiles_page_test.dart test/route_plan_test.dart test/route_fail_closed_test.dart test/localization_coverage_test.dart
```

两页对照测试覆盖直连、代理、1–3 跳和组合路线；管理测试覆盖引用更新/删除、过期确认拒绝、凭据与未知字段保留、内联转换及窄屏键盘布局。真实 SSH 路由回归仍用下文的隔离主环境，未启动的环境测试不计通过。

```bash
flutter test -j 4     # 测试环境开着时不要跑全量：几组真实 SSH 用例会抢同一台 sshd，报「收到了登录数据（Accepted）」这类假失败（10-31 R58 实测 11 条，单跑全过）。真实 SSH 的文件一个一个跑。全量约 1510 条，几分钟；10-21 没起测试环境时 1311 过、199 跳过、0 失败。没起环境时真实 SSH/tmux/Mosh 的用例自动跳过，不算通过。刚关模拟器、内存紧时不加 -j 4 可能被系统杀掉
flutter analyze --no-pub  # 应为 No issues found（连 spikes/、packages/ 一起查）
```

`flutter analyze` 不加 `--no-pub` 会先 `pub get`：本机全局设了 `PUB_HOSTED_URL` 镜像，它会按镜像重新解析，把 `pubspec.lock` 里几十个传递依赖升级、url 改成镜像（11-14 R84 实际发生，改了 438 行）。改了就 `git checkout -- pubspec.lock`，再 `env -u PUB_HOSTED_URL flutter pub get --enforce-lockfile --offline` 按锁文件装回，之后跑过的测试作废重跑。

R55 的 AI CLI 检测有两组本机测试。普通单元/widget 测试随全量执行；真实 SSH 路由测试连接同一套 Docker 主环境，须与会重启 sshd、统计连接数的 `integration_ssh_fixture_test.dart` 分开跑。全量命令用 `flutter test -j 4 --exclude-tags ai-cli-ssh-fixture`；主环境启动后单独执行 `flutter test test/ai_cli_ssh_fixture_test.dart`。这组验证 Direct、SOCKS、Jump、组合路线、拒绝未知指纹与错误代理口令、活动终端零探测输入；若同时启动 `tool/ai-cli-fixture`，还会只读检查本机隔离容器中真实安装的 Claude Code/Codex 文件和相邻 package.json，不登录或运行工具。检测范围、操作入口和版本含义见[使用手册](../user/README.md#19-发现启动与继续-ai-命令行工具)。

AI CLI 的身份规则在 `lib/domain/ai/ai_cli_identity.dart` / `host_identity.dart`，首页、启动与返回共用，存储模块只负责读写。`lib/infrastructure/ssh/ai_cli_launch_handshake.dart` 负责启动确认的分包、长度限制与失败状态；`ssh_service.dart` 负责连接、15 秒期限、取消和释放资源。调整协议时先跑 `test/ai_cli_launch_handshake_test.dart` 和 `test/ai_cli_identity_test.dart`，再跑原有启动/存储/返回测试。身份序列化影响已保存入口，不能随重构修改；普通 SSH 原始字节流和 tmux 协议保持各自处理。

启动 fixture 前先确认 Docker daemon 已运行（本机为 OrbStack），再运行各环境的 `up.sh`；先前环境未启动而跳过的测试不能算复验通过。`up.sh` 构建时报 `failed to fetch anonymous token: Get "https://auth.docker.io/token?...": ... i/o timeout`，是 Docker 直连 Docker Hub 连不上：先 `python3 tool/docker-pull-via-proxy.py <Dockerfile 里 FROM 的镜像>` 经本机代理把基础镜像拉下来（不改 OrbStack 全局设置，用法和校验见脚本开头），再重跑 `up.sh`。2026-10-16 本机拉 `alpine:3.22` + `debian:trixie-slim` 用了约 11 分钟。模拟器要有足够空闲磁盘；清理本项目 Gradle transforms 缓存前，确认没有正在进行的构建并停止空闲 daemon，避免它保留已删除 JAR 的引用。历史测试日志/截图不作为构建缓存删除，其他项目的容器与 AVD 不清理。

R56/R57 无账号故障矩阵复跑（先启动主 SSH 环境和 `tool/tmux-fixture/up.sh`，不要与全量测试同时运行）：

```bash
flutter test --no-pub test/ai_cli_launch_ssh_fixture_test.dart
flutter test --no-pub test/ai_cli_tmux_ssh_fixture_test.dart
flutter test --no-pub test/ai_cli_fault_matrix_test.dart
```

Android 用项目专用模拟器（现在是 `shun-r39-a30`，仅 `emulator-5580`），启动方式见第 3 节；执行 `bash tool/r56-ai-cli.sh`。脚本会清空该模拟器上的本项目测试数据、安装测试包、转发 22314、授权通知，运行真实界面/SSH/加密存储；后台按 HOME、息屏再唤醒。第一阶段完成断言后，在 SSH 仍连接时强制结束 App，因此 seed 日志的 `did not complete` 是有意中断；只有出现 `KILL_READY`、确认进程消失且第二进程 cold 全部通过，整轮才算成功。使用 `--no-uninstall` 保留两阶段之间的数据，不要拆成默认卸载的两次测试。日志和截图在 `../.toolchain/artifacts/r56-<基线提交>/`。凭据租期仅测试时缩短到 2 秒，不等于生产 10 分钟长时验收；不改 PIN、输入法或 Wi-Fi，不使用真实 AI 账号。测完卸载本项目包、移除 22314 reverse、关闭专用模拟器，两套 fixture 各用自己的 `down.sh` 关闭。结果范围见[故障矩阵证据](../../plan/v3/evidence/R56-R57-fault-matrix.md)。

真的 Claude Code / Codex 续上同一段对话（AIC06，`integration_test/aic06_real_cli_test.dart`，**只在模拟器上跑**）：先拿锁、开好 `emulator-5580`（第 3 节），然后 `bash tool/aic06-real-cli.sh`。
不用账号、不花额度：脚本重建 `tool/ai-cli-fixture` 容器，再用 `mock-model.sh` 把两个工具的模型接口指到容器里的假服务，工具本身、App、SSH、tmux 都是真的。
约 7 分钟（编包 2 分钟 + 测试 5 分钟），最后一行是 `AIC06 PASS=…` 和 `All tests passed!` 才算过。日志、截图、假服务的请求记录在 `../.toolchain/artifacts/aic06-<提交>/`。
每次都重建容器是有意的：Codex 历史列表默认选中哪段，取决于容器里已经有哪些对话，接着上一轮跑会选错。
擞墙时：卡在「Timed out: Claude started」、屏幕上是「Yes, I trust this folder」或「Try the new fullscreen renderer?」，是换了项目目录或 Claude 版本而 `mock-model.sh` 没跟着改；
旧版 Claude 1.0.0 报「B.allowedTools is not iterable」也是夹具配置的问题，不是 App 的（为什么都写在 `mock-model.sh` 开头）。
测完 `(cd tool/ai-cli-fixture && ./down.sh)`，卸包、关模拟器、还锁同上。结果范围见[真实 CLI 证据](../../plan/v3/evidence/R56-R57-real-cli.md)。

真实 SSH/SOCKS/跳板的集成测试要先起 Docker 测试环境：

```bash
(cd tool/fixture-environment && ./up.sh && ./selfcheck.sh)   # selfcheck 8 项全 PASS
flutter test test/integration_ssh_fixture_test.dart
(cd tool/fixture-environment && ./down.sh)                   # 用完关掉，删除临时凭据
```

- 只用 `down.sh` 收尾，**别 `orb stop`**：OrbStack 里还跑着你别的项目。
- 测试环境的镜像里有 vim、less、htop、tmux（终端引擎的全屏程序用例要用），改了 `Dockerfile` 后 `up.sh` 会重新构建。
- 第一次跑测试会用 Zig 编 Ghostty 的原生库，多一分钟左右；`zig version` 不是 0.16 就会编译失败，见第 1 节。
- Ghostty 在设备上的验证（R17，`integration_test/ghostty_engine_test.dart`）：起好上面的测试环境，再
  `adb -s <设备> reverse tcp:22201 tcp:22201`，然后
  `flutter test integration_test/ghostty_engine_test.dart -d <设备> --dart-define=R17_SSH="$(python3 tool/fixture-environment/r17_config.py)"`。
  每次 `up.sh` 都换密码，参数要重新取。
- 测试环境细节见 `tool/fixture-environment/README.md`，终端引擎验证工程见 `spikes/terminal_spike/README.md`。
- 键盘和输入法的设备测试（R18，前三份只在模拟器上跑，第四份要真人在真机上，都要上面的测试环境）：
  - 横竖屏 + 真软键盘下终端不被挡、远端尺寸对（`integration_test/r18_keyboard_test.dart`）：跑法同上一条（`adb reverse` + `R17_SSH`），
    另开一个终端先预授权通知，不然一连上就弹「允许通知」挡住键盘：
    `until adb -s emulator-5580 shell pm grant top.xdwa.shun.debug android.permission.POST_NOTIFICATIONS 2>/dev/null; do sleep 0.3; done`
    （Android 13 才有这个权限。`shun-r39-a30` 是 Android 11，通知本来就允许，这条会一直转下去，别跑。脚本里的同一步有次数上限，空转几分钟就自己停。）
  - 输入法回放（`integration_test/r18_ime_replay_test.dart`）：先 `(cd plugins && ./build-fixtures.sh)`，再 `tool/ime-replay.sh emulator-5580`。
    脚本装回放输入法、临时设成默认、预授权通知、跑完换回原输入法并卸载，见 `plugins/README.md`「R18 回放输入法」。
  - 硬件键和快捷键栏修饰键（`integration_test/r18_keys_test.dart`）：要模拟器有硬件键盘设备。关掉模拟器，把
    `../.toolchain/avd/shun-r39-a30.avd/config.ini` 的 `hw.keyboard = no` 改成 `yes`，重新起，再
    `tool/ime-replay.sh emulator-5580 "" integration_test/r18_keys_test.dart`；**测完改回 `no` 再重起**，
    不然软键盘默认不弹，别的设备测试会等不到键盘。不要 root：脚本写不了输入设备时会说「硬件键改用 hid 临时造的 USB 键盘」，
    结果一样；要是只看到一串 `sendevent: … Permission denied`，是脚本是旧的。
  - 真人在真机上用自己的输入法打拼音、说话（`integration_test/r18_voice_device_test.dart`，TER02）：要所有者当次同意、本人拿着手机。
    `tool/r18-real-device.sh xdwmbp /opt/homebrew/share/android-commandlinetools/platform-tools/adb <手机序列号>`，
    约 4 分钟（构建安装 1 分多钟，6 项每项半分钟）。手机上出现「点一下这里叫出键盘」后照屏幕说明做，每项按一次回车。
    脚本不碰手机的输入法设置，开始结束各记一次默认输入法；测完 App 被卸掉。
- 粘贴、滑动、选字、链接、远端效果的设备测试（R19，`integration_test/r19_terminal_test.dart`，只在模拟器上跑过）：跑法同 R17 那条
  （测试环境 + `adb reverse` + `R17_SSH`），另开终端预授权通知（同下面 R18 那条）。
  `--plain-name "Ghostty：TER07"` 只跑一项。四项全跑约 1.5 分钟（不算构建）。会往模拟器剪贴板里写测试文字；打开链接换成了假的，不开浏览器。
  用到测试环境镜像里的 bash 和 tmux（R19 起镜像带 bash，改 Dockerfile 后 `up.sh` 自己重建）。
  真 bash 上的粘贴行为（bracketed paste 开关、断线不补发）在本机就能测：`test/integration_ssh_fixture_test.dart` 的「R19 粘贴到真 bash」。
- 终端输入面板的设备测试（R25，`integration_test/r25_input_panel_test.dart`，只在模拟器上跑过）：要上面的测试环境和回放输入法，经脚本跑
  `tool/ime-replay.sh emulator-5580 "" integration_test/r25_input_panel_test.dart`（脚本负责装回放输入法、转发 22201、预授权通知、跑完复原）。
  约 2 分钟（不算构建）。按键面板的键、回放输入法打进大输入框的字（微信语音、拼音）、发到真 bash 的效果都在远端逐字节核对；
  面板切换时远端收到几次窗口变化，用前台一个只数 SIGWINCH 的 bash 记到 `/tmp/r25-winch` 里，另开 exec 通道读。会把屏幕转成横屏再转回来。
  经 Mosh 的那一段在 `integration_test/mosh_session_test.dart` 的 `panel` 场景（跑法见下面 Mosh 那条，`X09_SCENARIO=panel`）。
- R20 终端门禁（模拟器和真机都跑过）：
  - 同素材两引擎对比（本机，不要 Docker）：`flutter test test/terminal_vt_corpus_test.dart`，约 3 秒；素材怎么重录见 `tool/vt-corpus/README.md`。
  - 设备上的门禁：`tool/r20-gate.sh emulator-5580 tui|resources|ai-cli`（脚本转发端口、预授权通知、截图到 `../.toolchain/artifacts/r20-shots-<提交>/`）。
    `tui` 约 1 分钟：App 里用 Ghostty 跑 vim/less/htop/tmux，远端同时起一个同尺寸的后台 tmux 跑同一个脚本、按同样的键，逐行比屏幕；
    `resources`：4 个标签吃输出、开关 500 次，量 RSS/PSS/fd/线程和回显延迟（真机上 23 分钟）；
    `ai-cli` 要先 `(cd tool/ai-cli-fixture && ./up.sh)`（第一次要下 npm 包，几分钟），用完 `./down.sh`。
  - 关掉的标签有没有被拿着（查泄漏用）：`tool/r20-gate.sh emulator-5580 leak`，开关 10 次后强制 GC，还活着的会话打出从 GC 根到它的引用链
    （R20 就是这样查到文件页拿着关掉的会话）。脚本先试 `adb root`，能 root（模拟器）就读 App 的 `/proc/<pid>/net/tcp` 数连 SSH 的连接；
    root 不了（真机 user 版）就改在电脑侧数连 `127.0.0.1:22201` 的连接，这时别让别的东西同时连这个测试环境。
  - 发布包冒烟（REL03）：`tool/build-release.sh` 之后 `tool/release-smoke.sh emulator-5580`，脚本装包、用 uiautomator 点「设置 → 终端引擎 → 检查」，
    界面上是「正常，这次运行建过的终端：1」才算这个包的原生库在这台设备上能用；测完卸掉。Android 7.0 没有 `getconf`，页大小那项写「读不到」。
    真机上它不用 monkey 启动、每次点之前查前台是本 App 且没锁屏，手机上已装着同名 App 就不跑（卸掉会清所有者的数据）。
  - 外连抓包（BAS02、SYN03）：模拟器带 `-tcpdump <文件>` 启动、装正式包，依次 `python3 tool/r28-bas02-device.py <目录> measure`（没配置，约 2.5 分钟）、`control`（对照，要先起测试环境）、
    `sync`（在云端备份页配好 S3 点「立即备份」，再点「从云端恢复」到确认框，取消，核对没多写一次；假服务器在脚本里，约 2 分钟），最后 `pcap <文件>` 按时间段列 DNS 和连接。`sync` 段 netstats 是 0 不代表没连：走的是 `adb reverse`，本机回环不计字节，看脚本打印的服务器日志。
    云端备份页防截屏（R44），这页 `screencap` 得到 0 字节，不是坏了，用 `uiautomator dump` 看。
  - 加密备份走真文件选择器和真安全存储（SYN01）：`python3 tool/r60-backup.py emulator-5580`，约 2 分钟，最后一行是 `退出码 0` 才算过。改了 `VaultCrypto` 或备份逻辑就要重跑。
  - 只要真 App 加测试环境 ssh-edge 的设备测试（SEC14 等）：`SHUN_R39_AVD=shun-r39-a30 python3 tool/fixture-drive.py integration_test/<x>_test.dart`，脚本转端口、用临时文件传凭据（`SHUN_FIXTURE`）、前后清 App 数据。没设 `SHUN_R39_AVD` 会拒绝跑：默认认的是另一个模拟器。
  - 引擎起不来（TER12）：`tool/r20-engine-failure.sh emulator-5580`，脚本编测试 APK、删掉里面的 libghostty.so、重新签名、用 `flutter drive` 装这个包跑，
    跑完卸掉。会先卸掉模拟器上的 App（签名不同装不上），里面的测试数据随之清掉。
  - 在真机上跑这几条：先 `tool/remote-device/up.sh`（见那里的 README）、`source /tmp/shun-remote-device/env`，把上面的 `emulator-5580` 换成手机序列号。
    要所有者当次同意、本人解锁手机；一串跑下来一个多小时，手机 30 分钟会熄屏，熄了测试就失败，所以 G3 复核时临时开了 `adb shell svc power stayon ac`，测完 `svc power stayon false` 改回。
    用完 `down.sh` 后，`android/local.properties` 的 `sdk.dir` 还指着已删的假 SDK，怎么改回见 `tool/remote-device/README.md`「撞墙时」。
- 连接生命周期（R22，`integration_test/r22_lifecycle_test.dart`，**只在模拟器上跑**）：起好上面的测试环境，`tool/r22-lifecycle.sh emulator-5580 <场景>`。
  脚本转发 22201/21080、预授权通知（不要 root，带 Play 的 `shun-r39-a30` 也能跑），再按测试打出的 `R22 ACTION=…` 去按 HOME、点通知、开关 Wi-Fi、锁屏、停代理容器，做完用 `run-as` 在 App 私有目录放个文件告诉测试。
  | 场景 | 测什么 | 时长 |
  |---|---|---|
  | `notify` / `svcstop` | 通知上「全部断开」/ `am stopservice` 停服务，再切网：不复活、不登录；回前台有状态条 | 各约 1.5 分钟 |
  | `network` | 一个标签走 adb、一个走模拟器网络（10.0.2.2，只有蜂窝通），Wi-Fi 开关 20 次（10 次短、10 次长） | 约 16 分钟 |
  | `lock` | 后台锁屏（临时设 PIN 1234）时服务器断开：不登录；解锁回 App 才恢复 | 约 2 分钟 |
  | `saver` | 后台、息屏时打开省电模式 60 秒：连接不被掐、App 不乱断乱连 | 约 2 分钟 |
  | `proxy` | 经 SOCKS 到 target：代理容器停了再起、target 重启 | 约 3 分钟 |
  | `activity` | 首页返回键、「不保留活动」、从最近任务划掉：会话对象和 SSH 连接不变 | 约 2 分钟 |
  | `engine` | 只建/销毁 Ghostty 终端各 400 次（挂视图、不挂视图），每 100 次抓 meminfo | 约 5 分钟 |
  | `restore` | 进程被「停止」、强行停止后放回标签：先 `flutter drive` 跑 seed，再装正式 debug 包用 uiautomator 点「重新连接」。「停止」要 Android 14 起，更早的跳过、摘要里记 `NOT_RUN` | 约 5 分钟 |

  日志、截图、meminfo 在 `../.toolchain/artifacts/r22-<提交>/`。脚本会改模拟器设置（Wi-Fi、锁屏 PIN、「不保留活动」），正常结束会复原；
  中途停掉的话手动复原：`adb shell 'settings put global always_finish_activities 0; locksettings clear --old 1234; svc wifi enable; cmd wifi connect-network AndroidWifi open'`（Android 11 上只 `svc wifi enable` 不会连回去）。会改手机设置，**别在真机上跑**。
  撞过的墙：截图全黑——测试在等脚本回执时不出帧（集成测试只在 `pump` 时画），要看画面用测试请求的 `shot-…` 截图；
  uiautomator 找不到「全部断开」——通知在「静音」区折叠着，要先点它右边的展开箭头（脚本已处理）；
  脚本悄悄退出、测试卡在等回执——别给这类脚本开 `pipefail`，`adb … | grep -m1` 会让 adb 收到 SIGPIPE；
  跑完 `proxy` 别的测试连 target 报「主机指纹没有通过校验」——这个场景故意给 target 换了主机密钥、换不回去，重新 `tool/fixture-environment/up.sh` 就好。
- 连接长测（LIFE07，同一个测试文件的 `soak` 场景，**真机**，要所有者当次同意、本人在场）：接好 `tool/remote-device/`，
  `tool/r22-soak.sh <手机序列号> default 30`（不加省电豁免），`… exempt 30`（临时加，结束减掉）。一轮约 65 分钟。
  前台 30 分钟（脚本临时开「插电不灭屏」）；然后所有者按 `OWNER:` 提示**先拔 USB 线、再按电源键**锁屏，30 分钟后插回线、解锁回到 App。
  三条标签：一条走 USB（adb reverse 22201，拔线就断，解锁后该自己恢复），两条走手机 Wi-Fi 到接手机那台电脑上的临时转发
  （`tool/remote-device/tcp-relay.py`，只放行手机的 IP，脚本退出就关），其中一条远端每 5 分钟打一行 `tick-N`。
  每个检查点在 App 说「连着」的标签上真跑一条命令（`NOREPLY` 就是嘴上连着）；「连上次数 ≤ 1 + 断开次数」才算没重复登录。
  日志：电脑这头 `soak-<模式>-<时间>.log`，手机里那份 `…-device.log`，摘要 `…-summary.txt`。撞过的墙：
  - 插着 USB 线手机 CPU 不睡（锁屏 187 秒、睡了 0 秒），锁屏测出来的「没断」不算数，所以要拔线。拔了线 flutter 就连不上手机：
    脚本拔线前 `kill -9` 掉它（不然它可能按测试失败收尾、插回线时去卸 App），测试把同样的日志写到 App 私有目录 `files/r22/log.txt`，插回后读。
  - 插着电按电源键进的是屏保（`mWakefulness=Dreaming`，手机开了「充电时显示屏保」），拔了线屏保也可能不退、手机照样醒着，所以先拔线再锁屏。
  - 测试 App 被锁屏或屏保盖住时出不了帧，`tester.pump` 会一直等：`soak` 只在 App 在最前时 pump，开跑前手机要解锁（脚本会提示）。
    **别图省事改成 `framePolicy = fullyLive`**：flutter_test 的 live binding 在那种模式下画完一帧立刻排下一帧，debug 包 120 帧/秒一直重画、占满一个核，
    第一轮正式跑到 25 分钟时一条命令 10 秒才回，Native Heap 涨到 78 MB（模拟器上换成普通 `Text` 一直出帧也一样涨，见 evidence/R22.md）。
  - 解锁后测试包黑屏几十秒：测试包只在 pump 时出帧，要等脚本确认 App 回到最前、测试画一帧才有画面。不是 App 的问题，正式包不这样。
  - 测试主机要先存进保险库再打开：后台满 10 分钟会清掉标签里的凭据副本，恢复时回保险库重取；不在保险库里的临时主机恢复不了，会停在「这台主机已经从保险库里删掉了」。
  - 解锁时手机 USB 重新握手，adb 断 2–3 秒、反向转发跟着没了：脚本重建转发、给测试回话失败会重试。
  - 手机开着 Google VPN，发往本机所在 192.168.2.x 的流量进了隧道、连不到，所以 Wi-Fi 那条路走接手机的那台电脑（和手机同网段）。
- tmux 的测试（R21，`test/tmux_fixture_test.dart`）用另一套环境：四个真实 tmux 版本（2.4、2.7、3.0a、3.5a）加「没有 tmux」「假 tmux」两台，
  `(cd tool/tmux-fixture && ./up.sh)` 起、`./down.sh` 关，和上面那套互不影响、可以同时开；没起时整组跳过。细节见 `tool/tmux-fixture/README.md`。
- Tailscale SSH 的测试（`test/tailscale_ssh_login_test.dart`）要 Go：会自己构建、起停仿制服务器，没装 Go 时整组跳过。仿制服务器和「Headscale + 真 tailscaled」环境的用法见 `tool/tailscale-ssh-fixture/README.md`。
- 目录设备经四条路线连接的设备测试（R15，`integration_test/catalog_route_matrix_test.dart`）只在模拟器/真机上跑：`./up.sh routes` 后用同目录的 `route-matrix.sh`，见上面那份 README 的「R15」一节。
- Mosh（X08、X09）有自己独立的测试环境 `tool/mosh-fixture`（compose 项目 `shun-mosh`，SSH 22301、UDP 60101–60108，
  另有一台没装 mosh 的 22302），和上面那套互不影响。Mosh 插件 APK 怎么编见 `plugins/mosh/README.md`。
  - 桌面上（不要模拟器）：`(cd tool/mosh-fixture && ./up.sh)` 后 `flutter test test/mosh_fixture_test.dart`，13 条，约 10 秒。
    真实 OpenSSH + mosh-server 上的引导、指纹、密码错、缺 mosh-server、五种路线拒绝，计数来自测试环境的记账（`counts.sh`）。没起环境时整组跳过。
  - 模拟器上（X09，用户点「连接」的那条路 + 真插件）：先**关掉模拟器的 Wi-Fi**（原因见第 3 节「别用 10.0.2.2 连 TCP」那段），装插件，再跑：
    ```bash
    adb -s emulator-5580 shell svc wifi disable
    adb -s emulator-5580 install -r plugins/mosh/build/outputs/apk/release/mosh-release.apk
    flutter test integration_test/mosh_session_test.dart -d emulator-5580 \
      --dart-define=X09_MOSH="$(python3 tool/mosh-fixture/x08_config.py)" --dart-define=X09_SCENARIO=all
    adb -s emulator-5580 shell svc wifi enable      # 测完开回来
    ```
    `all` 约 45 秒（不算构建）；另有 `cycles`、`kill`（打出 `X09 kill.READY` 后在电脑上强杀插件）、`ime`（经 `tool/ime-replay.sh`，
    额外参数放 `IME_REPLAY_DEFINES`，写法见脚本开头）。
    多行的报告（阶段、屏幕）只有第一行带 `X09 ` 前缀，grep 时带上 `-A`。
  - **Mosh 插件换签名（包括以后换正式签名、删了 `plugin-keys` 重新生成）必须同步改宿主的 `lib/domain/plugins/official_plugins.dart`**：
    宿主只认那里登记的证书，别的证书签的包自称 `shun.mosh` 一律「已拒绝」、不给批准，真 Mosh 插件也一样被拒。
    新证书从安装包读：`$ANDROID_HOME/build-tools/36.0.0/apksigner verify --print-certs plugins/mosh/build/outputs/apk/release/mosh-release.apk`。
  - 插件已有会话时进出连接测试、会话测试不断开它（X12，`integration_test/x12_plugin_reuse_test.dart`）：同上关 Wi-Fi、装 Mosh 插件，
    另装 `plugins/out/echo-author.apk`，`--dart-define=X09_MOSH=…` 照上面取，约 25 秒（不算构建）。测试不 pkill、只看前后差值，
    别人开着的 mosh-server 不受影响。报告行以 `X12 ` 开头。
  - 换网、断网、后台、Doze、各种崩溃和停止（X10，`integration_test/x10_mosh_lifecycle_test.dart`）：只经 `tool/x10-mosh.sh` 跑，
    它自己开关 Wi-Fi 和蜂窝数据、加 adb reverse、按测试的请求点通知和弄崩进程，收尾时把网络开回来（不用先手动关 Wi-Fi）。
    场景和用法见脚本开头。大致时长（不算构建）：`roam` 5 分钟、`life` 6 分钟、`hostkill` 2 分钟（第一次要先编正式 debug 包）、
    `doze` 2 分钟、`socks` 2 分钟（要另起 `tool/fixture-environment`）、`cycles` 100 轮 2.5 分钟。只在模拟器上跑，序列号不是 `emulator-*` 就拒绝。
    摘要和每步的 dumpsys 在 `../.toolchain/artifacts/x10-<提交>/`。
  - 同一个测试的真机版（关开 Wi-Fi、拔线锁屏、弄崩插件）：`tool/x10-phone.sh <手机序列号> [锁屏分钟，默认 30]`，
    要在接手机的那台 Mac 上跑、先起 `tool/mosh-fixture`，**每次都要所有者当次同意、在场**（脚本打 `OWNER:` 的行是要人做的）。
    全程约 50 分钟：构建 1 分钟、等人关开 Wi-Fi、锁屏 30 分钟、弄崩 2 分钟。不用 adb reverse：Mosh 的 UDP 发往 SSH 连上的地址，
    SSH 走 127.0.0.1 的话 UDP 也发到手机自己身上，所以脚本在 Mac 局域网地址上开只放行手机 IP 的 TCP + UDP 转发。
    拔线前脚本会 kill -9 掉 flutter，结果看摘要里手机日志最后的 `X10 DONE=` / `X10 FAILED=` 和 `CHECK` 行，不看 flutter 的退出码。
    解锁后测试包是黑屏：测试不出帧，不是坏了。跑完两个包都卸，中途 Ctrl-C 也卸。

### R40 路线编辑设备回归

`integration_test/r40_route_editor_test.dart` 在真实手机尺寸、系统键盘和加密保险库上测试两页共用链、三跳排序/移除、代理管理及旧内联代理转换；核对本地 OpenSSH 每跳指纹，并在目标执行 `hostname`。第二次启动使用另一 App 进程，重读代理引用、跳板顺序与密码，再验证删除代理后拒绝连接。还覆盖递归三跳展开、首跳沿用代理/明确直连、取消、循环拒绝、确认跨进程保留和来源变化后零拨号。目录批量导入用合成目录，不请求真实 Tailscale，也不拨目录里的地址。

```bash
source ../.toolchain/env.sh
# 先确认没有其他本项目测试占用此环境；up.sh 会更换测试凭据。
bash tool/fixture-environment/up.sh
bash tool/fixture-environment/selfcheck.sh
emulator -avd shun-r39-a30 -port 5580 -no-window -no-snapshot -gpu host &
adb -s emulator-5580 wait-for-device
adb -s emulator-5580 shell getprop sys.boot_completed  # 等到 1
bash tool/r40-route-editor.sh
# 完成后清理本轮环境（其他项目/容器保持运行）：
adb -s emulator-5580 uninstall top.xdwa.shun.debug
adb -s emulator-5580 emu kill
bash tool/fixture-environment/down.sh
```

脚本先用 `flutter build apk` 构建一次，再由 `flutter drive --keep-app-running` 运行两阶段，阶段间 force-stop 保留真实数据。仅复用本轮相同源码和 fixture 凭据构建的 APK 时，可设 `R40_APK` 跳过构建；不能复用 `flutter test` 生成的协议引导 APK。

脚本只接受 `emulator-5580` 上的项目专用模拟器（`shun-r39-a30` 或 `shun-a35-4k`），**会清空该模拟器的 shun 测试数据**。使用临时 define 文件传入 fixture 凭据，不把密码拼进命令或证据；截图、两阶段日志和明文凭据扫描摘要默认在 `../.toolchain/artifacts/r40-simulator-<提交>/`，可用 `R40_OUT` 指定新目录。21082 是 21080 认证 SOCKS 的第二个 adb 入口；首跳显式直连走 22201。脚本结束会撤销本轮端口转发、删除 define 文件；App 保留供检查，由以上命令卸载。真实设备/iOS 不在这条脚本范围内。

## 3. 模拟器

本项目的模拟器在 `../.toolchain/avd`，现在只有一台 `shun-r39-a30`（Android 11 / API 30，带 Play 商店的镜像，自带 Gboard，4 KiB 页）。
10-13 搬到这台 Mac 后，原来的专用机 `shun-a35-4k`（Android 15）连同 API 35 镜像都不在了。这台的系统镜像只有 API 25、29、30，
是 Homebrew `android-commandlinetools` 里所有者原有的（`../.toolchain/android-sdk/system-images` 是指过去的链接）。
设备脚本只认这两个名字，`shun-a35-4k` 留着给以后重建。API 30 上测过不等于 API 35 或真机测过。

```bash
mkdir ../.toolchain/locks/emulator && echo "<你是谁>" > ../.toolchain/locks/emulator/owner   # 先拿锁，见第 7 节
emulator -avd shun-r39-a30 -port 5580 -no-window -no-snapshot -gpu host &   # 要看画面就去掉 -no-window
adb -s emulator-5580 wait-for-device; adb -s emulator-5580 shell getprop sys.boot_completed   # 等到 1
flutter run -d emulator-5580
adb -s emulator-5580 logcat -s flutter      # 看 Flutter 框架报的错。App 不往 logcat 写自己的日志；崩溃、出错、同步记在 App 里「设置 → 连接 → 日志」（去敏后只存本机，lib/application/app/app_log.dart）
adb -s emulator-5580 emu kill && rm -r ../.toolchain/locks/emulator   # 关机、还锁
```

在模拟器里连本机的测试环境：先 `adb reverse tcp:22201 tcp:22201`（SOCKS 再加 21080、21081），App 里地址填 `127.0.0.1`。
别用 `10.0.2.2` 连 TCP：模拟器的默认网络是虚拟 Wi-Fi，经它连 `10.0.2.2` 的 TCP 能建上但收不到数据（Mac 上一个普通的 Python HTTP 服务也一样，
不是 OrbStack 的问题，X09 查实），App 会报「对方在登录前断开」，看着像配置错。UDP 经 `10.0.2.2` 是通的。
**Mosh 例外**：UDP 必须发往 SSH 实际连上的那个 IP，SSH 走 adb reverse 就成了 127.0.0.1，UDP 会发到模拟器自己身上。
这时 `adb shell svc wifi disable` 关掉 Wi-Fi，默认网络换成模拟器的蜂窝那张网卡，经 `10.0.2.2` 的 TCP 就正常了；测完 `svc wifi enable`。

**别在模拟器或本机上直连 `100.x`。** 这台 Mac 自己在真实 tailnet 上（`utun4`，`100.64/10` 走它），模拟器发出的连接也是 Mac 发的，
直连 100.x 等于往你的真实 tailnet 里拨号（R13 曾这样连过 `100.64.0.10`，那里恰好没有设备）。测试用的 tailnet 只经 SOCKS 或跳板去连，见 `tool/tailscale-ssh-fixture/README.md`。

其他版本测完已删（省磁盘）。要复测某个版本，按需重建、用完再删。镜像会装进 Homebrew 那个共用目录、要联网下 1–2 GB，装之前先问所有者：

```bash
V="system-images;android-24;google_apis;arm64-v8a"      # 换成要测的版本，见下表
S=$ANDROID_HOME/cmdline-tools/latest/bin
$S/sdkmanager --install "$V"
echo no | $S/avdmanager create avd -n shun-tmp -k "$V" -d pixel_7
# 启动前在 ../.toolchain/avd/shun-tmp.avd/config.ini 里设 hw.audioInput=no（不让模拟器用 Mac 麦克风）
emulator -avd shun-tmp -no-window -no-snapshot -gpu host &
# 用完：
adb emu kill; $S/avdmanager delete avd -n shun-tmp; $S/sdkmanager --uninstall "$V"
```

| 用途 | 镜像 |
|---|---|
| 最低版本 Android 7.0–8.1 | `android-24`～`android-27`，tag `google_apis` |
| libghostty 构建目标以下 | `android-28;google_apis` |
| 16 KiB 页（新手机，native 库没对齐会加载失败） | `android-36;google_apis_ps16k` |

每台测出了什么见 `plan/v3/evidence/R04.md`。模拟器结果只算部分证据，不能代替真机。

## 4. 装到真机

手机开 USB 调试 → `adb devices` 显示 `device` 后，二选一：

```bash
flutter run -d <设备ID>                    # 调试着用，改代码能热重载；装成「shun 调试」（top.xdwa.shun.debug），不碰正式包
tool/build-release.sh && adb install -r build/app/outputs/flutter-apk/app-release.apk   # 只装不调试；没配正式签名时用 debug 证书签
```

- 内嵌远程桌面核心原生库 `libshun_desktop_core.so`（Apache-2.0，源码在相邻工作区 `/Users/bing/xdw/xshun/crates/shun-desktop-core`，可通过 `SHUN_DESKTOP_CORE_CRATE` 指定路径）在装真机或打 APK 前先跑 `./android/build-desktop-core.sh`：脚本用 NDK Clang 交叉编译 `aarch64-linux-android`、写到 `android/app/build-native/jniLibs/arm64-v8a/libshun_desktop_core.so`（`build.gradle.kts` 自动把 `build-native/jniLibs` 收入 `jniLibs.srcDirs`），并用 `llvm-readelf` 核对所有 `LOAD` 段 16 KiB（`0x4000`）页对齐且只依赖 Android 系统库。
- 发布用的包一律走 `tool/build-release.sh`，别直接 `flutter build apk --release`：直接打会沿用缓存里的终端原生库，
  缓存被改了也照样打进包（实测翻一个字节，构建照常成功）。脚本先丢掉缓存、从核对过 SHA256 的源码重编，
  再查每个 `.so` 都是 16 KiB 对齐。要联网，比平时慢一两分钟。
- 发布包只保留 arm64-v8a：只有它在设备上测过，`android/app/build.gradle.kts` 的 JNI 排除规则仅应用于 release。R82 的普通 debug 包仍附带其他 ABI 的第三方小库，Flutter/Ghostty 运行时只有 arm64，不能把 aapt 列出的其他 ABI 当成可运行支持（见 [R82](../../plan/v3/evidence/R82.md)）。

- 包名 `top.xdwa.shun`，和原版 Netcatty（`app.netcatty.mobile`）并存、数据互不影响。**别把 applicationId 改成上游的值**，会覆盖原版。
  这是正式包（`tool/build-release.sh`、CI 打的）。调试包（`flutter run`、`flutter test`、`flutter drive` 装的）是 `top.xdwa.shun.debug`，
  桌面上叫「shun 调试」，和正式包是两个 App、数据不相通，为什么见下面「调试包单独一个包名」。
  2026-10-11 前包名是 `top.xdwa.xwshun`：手机上还装着它的，新包会装成另一个 App，数据怎么搬见 [使用手册第 1 节](../user/README.md#1-安装与搬数据)。
- 包用 `~/.android/debug.keystore` 签名；换台电脑构建的包签名不同，`adb install` 报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，要先卸载（会清掉 App 数据）才能装。
- CI 打的包（Actions 里的 `shun-v<版本>-android-apks-<编号>`）用仓库里那把固定密钥签，证书 SHA-256 是
  `9eac1da143c76115e6bfe257a738f2631ab898673fed8db1bb02da89dc367bb0`（`apksigner verify --print-certs <包>` 看）。它和本机包互相盖不上，同样报上面那个错。
  手机从本机包换到 CI 包只能先卸载：先「备份到文件」（带密码和私钥，[使用手册第 12 节](../user/README.md#12-备份恢复与凭据)），卸载后从文件恢复；
  RustDesk、UU 的本机关联恢复不了。换过去以后，CI 包之间可以直接覆盖。
- CI 包的 versionCode 是 GitHub 运行编号（10-20 那次是 2），本机包取 pubspec 的 `+26`。哪天本机也配上那把固定密钥签，
  装过本机包的手机再装编号更小的 CI 包，会报 `INSTALL_FAILED_VERSION_DOWNGRADE`。
- **调试包单独一个包名**（10-21 所有者同意）：以前调试包也叫 `top.xdwa.shun`，手机上留着用的正式包（比如 CI 包）签名不同，
  `flutter run` / `flutter test` 装调试包时只打一行 `Uninstalling old version...`，就把正式包连数据卸掉再装，不先问
  （Flutter 3.47.7 `android_device.dart` 的 `installApp`；10-21 在模拟器上拿 CI 包实测复现过）。现在包名不同，互不影响。跟着要注意：
  - 对调试包敲 adb 命令用 `top.xdwa.shun.debug`（`run-as`、`pm grant`、`pidof`、`uninstall`）。`am start -n` 要写完整类名
    `top.xdwa.shun.debug/top.xdwa.shun.MainActivity`：代码的包名还是 `top.xdwa.shun`，写成 `/.MainActivity` 会去找
    `top.xdwa.shun.debug.MainActivity`，报 `Error: Activity class {top.xdwa.shun.debug/top.xdwa.shun.debug.MainActivity} does not exist.`。
  - 给调试宿主用的插件要信任 `top.xdwa.shun.debug`：`plugins/build-fixtures.sh` 默认就这么编；自己编时带 `-PhostPackage=top.xdwa.shun.debug`
    （样例插件是 `gradle.properties` 的 `shunHostPackage`）。不带的话插件只认正式包，宿主来连时报「调用方 UID … 不是 top.xdwa.shun」。
  - profile 包（`flutter run/build/drive --profile`）是 `top.xdwa.shun.profile`。Flutter 插件照 debug 复制 profile 时 debug 还没加后缀，
    `build.gradle.kts` 不单独写的话它就是正式包的 `top.xdwa.shun`（10-25 编出来看过），在装着正式包的手机上会同样把它连数据卸掉。
  - 两个都装着时，UU 远程在两边都发不出请求：它们声明了同一个回调地址 `shun-uuremote://callback`，各自把对方当成抢回调的 App，
    报「另有 App 也声明了本 App 的 UU 回调地址……先卸载它再试：top.xdwa.shun.debug」（按 `UuRemoteBridge.kt` 的检测和 `lib/application/plugins/uuremote.dart` 的报错推的，没实测）。
    在正式版里用 UU 之前先 `adb uninstall top.xdwa.shun.debug`。`flutter test` 跑完默认会自己卸（加了 `--no-uninstall` 就不卸），`flutter run` 不卸。
- 要发给别人的包用 CI 的：本机打的 release 包会把构建目录的绝对路径编进 `libapp.so`（10-21 实测含 `/Users/<用户名>/...`），
  CI 包里只有 `/home/runner/...`。
- AI、检查更新、GitHub 同步默认关闭且不显示，开关在 `lib/application/app/fork_features.dart`。

真机 Pixel 9 Pro 接在 xdwmbp 上，项目现在也在 xdwmbp 上跑（10-21 确认，`scutil --get LocalHostName` 输出 `xdwmbp`），插上就是本机设备，按上面的命令直接用。
在别的电脑上开发、手机还接在 xdwmbp 时，用 `tool/remote-device/`，见那里的 README。

装好之后怎么用，看 [使用手册](../user/README.md)。测试插件怎么构建、插件会话怎么在设备上验证，看 `plugins/README.md`。

## 5. 改任务状态

```bash
P=python3    # 用 PATH 上的（这台是 mise 装的 3.12，带 jsonschema）；别用 /usr/bin/python3
$P plan/v3/scripts/set_status.py case <用例ID> <PASS|FAIL|...> --evidence evidence/<任务ID>.md
$P plan/v3/scripts/sync_docs.py       # 同步到 docs/08、09；别手改那两张表
$P plan/v3/scripts/validate_plan.py   # 只查计划本身，不测 App
```

`set_status.py`、`sync_docs.py` 只用标准库，哪个 Python 都行；`validate_plan.py` 要 `jsonschema` 查插件描述符样例。
macOS 自带的 `/usr/bin/python3`（3.9）没装它，跑出来是 `"passed": false`、错误只有一条 `jsonschema missing`，
看着像计划坏了，其实是那一段检查没跑。换 PATH 上的 `python3`，或给那个 Python 装上：`python3 -m pip install jsonschema`。

## 6. 磁盘与清理

这台 Mac 的磁盘用了九成多（10-21 剩 31 GiB）。下面是 `../.toolchain/` 里的东西，删了能重建的写了代价；**签名密钥那一行别删**：

| 目标 | 大小 | 删了会怎样 |
|---|---|---|
| `gradle-home/caches/9.1.0/transforms` | 1–3.5 GB | 下次构建在本机重建（spike release 17 秒→45 秒），构建一次又长回来。先 `(cd android && ./gradlew --stop)` |
| `gradle-home/` 整个 | 2.5–6 GB | 下次构建要联网重新下依赖 |
| `avd/<名字>.avd/*.img`、`*.qcow2` | 1–3 GB/台 | 关机后删；下次启动是空系统，装过的 App、Gboard 拼音设置都没了 |
| `avd/<名字>.avd/snapshots/` | 约 2.5 GB/台 | 快速启动的快照。我们都用 `-no-snapshot` 冷启动，删了没影响，装过的 App 和设置都在 |
| `baseline-495f5d31/` | 0.1 GB | 原版代码的 worktree，2026-09-29 已删。要重新构建原版时：`git worktree add ../.toolchain/baseline-495f5d31 495f5d3`，再 `chmod +x android/gradlew`（上游仓库里它没有可执行位，不加会报 Permission denied）。删用 `git worktree remove --force`，直接 rm 会留下失效记录 |
| `artifacts/` | 0.5 GB | 设备测试的日志和截图（`r39-*`、`r41-*`）和 CI 包核对材料（`android-signing-20261020/`），evidence 里引用了这些路径，删了就没法复核。**10-13 搬机时没带过来**：原版 debug APK、Tailscale 官方 OpenAPI 原件、UU 4.42.0 和 RustDesk 1.4.9 的官方 APK——App 里固定的 UU、RustDesk 证书就是从后两个包读的，要复核得按 `plan/v3/docs/17` 重新下 |
| `zig-cache/` | 0.1 GB 起 | Zig 编 Ghostty 的缓存，每多编一个平台涨一些。删了下次编要重新下 Zig 依赖 |
| `plugin-keys/` | 8 KB | 测试插件的两把签名密钥（`fixture-author`、`fixture-impostor`）。还有 X12 样例的作者密钥 `example-author` 和它的 `example-signing.properties`（10-25 重新生成，搬机前那把没带过来；怎么用见 `plugins/README.md`）。删了下次 `plugins/build-fixtures.sh` 会生成新的，设备上已批准的测试插件随之变「已拒绝（换签）」，在插件页撤销旧批准重新核对即可。**Mosh 插件也用 `fixture-author` 签，宿主把 `shun.mosh` 绑在这张证书上**（`lib/domain/plugins/official_plugins.dart`）：删了它、Mosh 插件换了证书，宿主就当它是冒充者直接拒，得同步改那个文件 |
| `mosh-build/` | 0.25–0.65 GB | X08 Mosh 运行时的源码包（60 MB，带 SHA256 核对）、交叉编译目录、装好的静态库（`prefix-arm64-v8a/`）和本机 protoc/tic（`host/`）。`build/` 下的编译目录随时可删（约 0.4 GB），只要 `prefix-*`、`host/` 在，`plugins/mosh/native/build-mosh-client.sh` 只重编 mosh 本身；整个删了要联网重下源码、从零编约 2 分钟 |
| `android-signing/`、`signing-backups/` | 各 24 KB | **别删。** 正式签名密钥（CI 包用的那把，证书见第 4 节）、它的密码和一份本机副本，说明在 `android-signing/README.txt`。丢了就再也签不出能覆盖已装 CI 包的包，只能换密钥、让所有设备卸载重装。副本和原件在同一块盘上，不算灾备 |
| 整个 `.toolchain/` | — | 回到安装前，**连正式签名密钥一起没了**：先把上一行的两个目录挪走 |

仓库里能删的（都在 `.gitignore` 里）：`build/`（约 1 GB）、`.dart_tool/flutter_build`（2–3 GB），下次构建重新生成；
`.dart_tool/hooks_runner`（约 0.5 GB）是终端原生库的构建缓存，删了下次构建要用 Zig 重编，多一两分钟。

- `flutter_build` 越跑越大：每次 `--dart-define` 的值不同（比如 `up.sh` 换了测试密码后再跑集成测试）就多一个约 120 MB 的子目录，
  10-06 攒到 24 个共 2.8 GB。只留最新的一个、其余删掉就行，正在构建时别删。
- 新开 worktree 时用 `cp -cR <主仓库>/.dart_tool/hooks_runner <worktree>/.dart_tool/` 带过去：`-c` 是 APFS 克隆，不占额外空间，也省得再用 Zig 重编。
- 空闲空间掉得比文件长得快时，看一眼 `sysctl vm.swapusage`：系统 swap 和数据盘共用同一块空间（10-06 用到 5.5 GB），
  模拟器、Gradle、Flutter 同时开着内存一紧，磁盘就跟着掉。

Android SDK 在 `../.toolchain/android-sdk`（3.3 GB）：`build-tools`、`cmake`、`ndk`、`platforms` 是 10-15 为本项目装的，不用了直接删这几个目录；
`cmdline-tools`、`emulator`、`platform-tools`、`system-images` 是指向 Homebrew `android-commandlinetools` 的符号链接，
那边是所有者原有的（`~/.android/avd` 里所有者自己的模拟器也用这些镜像），**只能删链接，别动链接指向的东西**，
也别对它 `sdkmanager --uninstall`。

迁移前机器在 2026-10-04 用 brew 安装过 `zig@0.16`、`llvm@21`、`lld@21`，这不是当前机器的安装清单。当前（2026-10-14）项目 Zig 0.16.0 由 mise 管理；Homebrew 的 Zig 0.17.0 / LLVM 22 / LLD 22 保留作全局工具。不要照旧清单卸载软件；删除 mise 中的版本前先核对其他项目是否也依赖它，移除项目 `mise.toml` 不会自动卸载全局工具。

## 7. 撞墙时

- **编集成测试包报 `Could not resolve androidx.test:runner:1.2+`、`Remote host terminated the handshake`**：看着像依赖坏了，其实是这台机器连 Google、Maven 时好时坏（11-01 实测：直连 `dl.google.com` 通、`dl-ssl.google.com` 超时，走 7890 代理正好反过来）。`integration_test` 插件写的是动态版本，Gradle 的版本列表 24 小时过期就要联网刷新，依赖本身都在缓存里。离线编就行，编完把这个文件删掉（留着的话，以后真要下新依赖会报 `No cached version`）：

  ```bash
  echo 'gradle.startParameter.offline = true' > ../.toolchain/gradle-home/init.d/offline.gradle
  SHUN_R39_AVD=shun-r39-a30 python3 tool/r70-device.py
  rm ../.toolchain/gradle-home/init.d/offline.gradle
  ```
- **集成测试里 `adb shell input swipe` 没反应，看着像手势坏了**：测试框架默认丢掉设备发来的触摸，要写 `binding.shouldPropagateDevicePointerEvents = true`（`integration_test/r70_walkthrough_test.dart`）。
- **`adb exec-out screencap` 得到 0 字节的文件**：屏幕上有带密码框的页面，窗口带 FLAG_SECURE（R44），不是 adb 坏了。测试里调 `updateAllowSensitiveScreenshots(true)`，只开在用完就清数据的测试 App 上。
- **`git push` 报 `Repository not found`**：`uxiew/shun` 在 GitHub 上还没建（或还没从 `uxiew/xwshun` 改名过去），或者这把 SSH 钥匙没有写权限。推送等所有者说，见 `docs/decisions/base-decision.md`。
- **zsh 里把命令存进变量再执行，报 `command not found: adb -s ...`**：zsh 不按空格拆变量，改用 `bash -c '...'` 或函数。`export ANDROID_SERIAL=emulator-5580` 后 adb 默认就打到那台，最省事。
- **`adb shell input text` 打字，分号后面的东西在模拟器上被当成命令执行了**：参数是交给模拟器的 shell 解释的，`;`、`$` 都会生效。整段用单引号包起来再传（`adb shell input text "'echo%s\$HOME'"`，`%s` 是空格），或者一次只打一条不带分号的命令。
- **新 AVD 起不来，日志 `FATAL | Not enough space to create userdata partition ... need 7372.80 MB`**：
  首次启动要建 6 GB 数据盘，需要空闲 ≥ 7.2 GB（分区的 1.2 倍）；改 `config.ini` 的分区大小没用，会被改回。按第 6 节腾空间。
- **`flutter emulators --launch` 报 `Running multiple emulators with the same AVD`**：这台已在后台无窗口运行，先 `adb -s <ID> emu kill`。
- **`adb devices` 显示 `offline`**：还没启动完，等 `adb shell getprop sys.boot_completed` 输出 `1`（实测 18 秒到 2 分钟）。
- **adb 断开（`waiting for device`）又连上后，`emulator-5554` 可能已经不是本项目的模拟器了**：
  X06 时（迁移前那台 Mac）本项目的模拟器在内存只剩几十 MB 时被关掉，同一个端口随即出现的是所有者自己无窗口启动的模拟器，
  后面几条命令就打到了它上面（一次界面导出、一次点在桌面空白处，已删掉导出文件、确认桌面原样）。
  所以本项目的模拟器一律用固定端口 `-port 5580` 起、每条 adb 都带 `-s emulator-5580`（这台 Mac 的 `~/.android/avd` 里也有所有者自己的模拟器）；
  重连后先 `adb -s emulator-5580 emu avd name`，是 `shun-r39-a30` 才继续。两台同时开时内存也更紧。
- **跑过 `flutter test integration_test/...` 之后再 `adb install build/app/outputs/flutter-apk/app-debug.apk`，App 一打开就「isn't responding」**：
  集成测试会用测试入口重新构建并覆盖同一个 `app-debug.apk`，装的其实是测试包；而且测试跑完会把 App 卸掉（数据清空）。先重新 `flutter build apk --debug --target-platform android-arm64` 再装。
- **用 adb 注入按键（`input keyevent` / `input text`）之后，微信输入法的软键盘不出来了，只剩底部「收起」和「切换输入法」**：
  微信输入法收到注入的键就当接了实体键盘，切进实体键盘模式，重开 App、回桌面都不恢复，换到别的 App 打字也一样。
  在它的中文模式下，注入的字母还会先进拼音组字区：一行最多剩 60 字节，`_` 变成「——」，回车被拿去提交组字，Esc 被它吃掉。
  所以装着中文输入法的真机上，别用 adb 注入按键测终端（`spikes/terminal_spike/tool/adb_key_check.sh` 只适合 Gboard 或没弹键盘时）。
  恢复要用**一条**命令：`adb shell 'am force-stop com.tencent.wetype; ime set com.tencent.wetype/.plugin.hld.WxHldService'`。
  只 force-stop 的话，系统会把默认输入法换成 Gboard（R04 时发生过一次，马上改回了）。改之前后各跑一次
  `settings get secure default_input_method`（还有 `selected_input_method_subtype`、`enabled_input_methods`）对比，确认没变。
- **模拟器里按电脑的 Esc，App 退回上一页**：模拟器键位表把 Esc 映射成了返回键，真机蓝牙键盘不会这样。用终端快捷键栏的 Esc。
  用 sendevent 写扫描码也一样：`qwerty2.kl` 里扫描码 1 是 BACK，没有任何扫描码映射到 ESCAPE，模拟器上测不了硬件 Esc。
- **集成测试里等软键盘超时（「等待软键盘弹出超时」），截图上是「Allow shun to send you notifications?」**：
  每次 `flutter test` 都重装 App，一连上 SSH 就为前台保活服务申请通知权限，系统框挡在 App 前面，键盘出不来。按第 2 节预授权。
- **跑着跑着 `adb reverse` 没了，App 报连不上 127.0.0.1:22201**：`adb root` 会重启 adbd，端口转发跟着清掉。先 root 再 reverse
  （`tool/ime-replay.sh` 就是这个顺序）。
- **别用 `pkill -f flutter_tester` 收拾卡住的测试**：它会把别的 worktree、别的代理正在跑的测试一起杀掉（R18/R21 并行时撞过，
  对方的测试重跑四次都被中途杀掉）。只杀自己那条：`pgrep -f "flutter_tools.snapshot test <你的测试文件>"`。
- **几个代理共用一台模拟器时，锁被占着却没人在用**（10-07 撞了两次：锁占了 1.5 小时，设备上什么都没装）：
  后台等锁的循环自己 `mkdir` 抢到了锁，但等锁的代理没被叫醒，以为还在排队。排队的循环**只盯锁、不替你抢**，锁空了先叫醒代理，
  由代理自己拿锁；看到锁占着，先 `cat ../.toolchain/locks/emulator/owner` 看是谁，再看设备上 `pm list packages` 有没有它的 App，
  都没有动静就去问那个代理，别直接删别人的锁。另外两条：
  - **Gradle daemon 是共用的**（都在 `../.toolchain/gradle-home`），别人可能正在构建时别 `./gradlew --stop`，会把对方的构建停掉；
    收尾停 daemon 交给最后走的人。
  - 测试环境谁起谁关：`tool/fixture-environment`、`tool/mosh-fixture` 的 `up.sh` 每次都换密码和主机密钥，正在用它的人会全部连不上。
    别人起着的环境只读它的 `.run/` 配置借用，不 up、不 down、不 pkill，用完告诉起它的人。
- **widget 测试在 `tester.pump(时长)` 里卡死、CPU 100%**：flterm 在终端闲 250ms 后排一个「空闲优先级」任务压缩滚动区；
  这时如果还有动画在跑（比如刚点过按钮的水波纹），调度器推迟它、用零延时计时器反复重试，假时钟里一次 pump 不出帧，就成了死循环
  （真机上帧照常出，动画结束就放行，不会卡）。只用 `pump()` 不推进时间的测试碰不上；要推进时间的，在测试里设
  `tester.binding.schedulingStrategy = ({required priority, required scheduler}) => true`（`test/terminal_input_routing_test.dart` 有）。
  查这种卡死：`flutter test --start-paused`，用 vm_service 的 `getStack` 看卡在哪（R18 就是这么找到的）。
- **设备测试里远端逐字节收（`captureRemote`）读回来的字节缺一截、或者夹着不该有的字节**（R19 撞上的两种）：
  一是收之前切到了备用屏（测全屏程序），结果打在备用屏上，备用屏没有滚动区，比屏幕长的开头被挤掉——用 `postlude` 在打结果前切回来；
  二是从屏幕上抄回来的十六进制会混进旧行的残字（R19 时 xterm2 上撞的，同一次收的，exec 通道读文件是干净的）。
  要准确的字节，收完另开 exec 通道读 `/tmp/r18.bin`（`integration_test/r19_terminal_test.dart` 的 `capture`）。
- **两个测试文件都连 `tool/fixture-environment` 时，`-j 4` 全量跑互相搅乱**：`integration_ssh_fixture_test` 会数 ssh-edge 上的连接数、
  读 sshd 日志、pkill 全部会话，别的文件同时开会话就让它随机失败（R19 时 JMP01/JMP02、R10 两条）。连这个环境的测试都放进那一个文件。
- **模拟器里连 `10.0.2.2` 的 SSH 报 `Connection closed before authentication`，测试环境的 sshd 日志里却根本没有这条连接**：
  模拟器的虚拟 Wi-Fi 吃掉了发往 `10.0.2.2` 的 TCP（`toybox nc` 偶尔能收到一行版本号，换成真的 SSH 握手就断）。
  X09 先以为是 OrbStack，在 Mac 上垫了一个 TCP 中继、又起了个 Python HTTP 服务，都一样收不到；`adb shell svc wifi disable` 之后立刻正常。
  刚开机、Wi-Fi 还没接管默认网络的那十几秒里是通的，所以第一次试可能骗过你。见第 3 节。
- **关了 Wi-Fi 反而连不上 `10.0.2.2`，报 `Network is unreachable`（errno 101）**（R25 撞上的）：这次开机模拟器的蜂窝网络没注册上，
  `adb shell dumpsys telephony.registry | grep mDataRegState` 是 `OUT_OF_SERVICE`，关了 Wi-Fi 就一条网都没有。
  `adb emu gsm data home`、开关飞行模式、`svc data enable` 都没用；`emu kill` 后冷启动一次就是 `IN_SERVICE` 了。
  跑 Mosh 测试前先看一眼这一项，别把它当成 App 或测试环境的问题。
- **设备测试里点按键面板的键，结果切到了「文件」页**（R25 撞上的）：键被挡在看得见的范围外（面板太矮、后两行被剪掉），
  `tester.tap` 只给一句警告、照样在那个坐标点下去，点中的是底下的导航栏。R25 的设备测试打开了
  `WidgetController.hitTestWarningShouldBeFatal`，点不中就直接失败；新写设备测试也建议这样。
- **回放输入法的键盘只有 200dp，还盖住了底部导航栏**：终端页只被压掉一百来 dp。照「键盘压掉多少」开按键面板就太矮了，
  所以面板有最低高度（竖屏 256dp、横屏 156dp），见 `lib/presentation/terminal/terminal_screen_input.dart`。
- **想数远端收到几次窗口变化，在交互 shell 里 `trap ... WINCH` 数不到**：断线恢复后的新 shell 是测试环境的 busybox sh，
  它的 WINCH trap 不记数（R25 第一次跑全是 0）。在前台跑一个只数 SIGWINCH 的 bash 往文件里记（`r25_input_panel_test.dart` 第 4 段）。
- **页面测试结束时报 `A Timer is still pending`，挂在 `_sendSize` 的 100ms 定时器上**：面板换回系统键盘后要给键盘空 700ms 的位置，
  到点终端变高、再发一次尺寸、再起一个 100ms 的合并定时器。测试里每步之后至少等 1.2 秒（`terminal_input_panel_test.dart` 的 `settle`）。
- **`shun-r39-a30` 上 `svc wifi enable` 之后 Wi-Fi 一直是「not connected」**（X10 撞上的，等 40 秒也一样）：这台 API 30 镜像不会自己连回 AndroidWifi，
  看着像切到了 Wi-Fi，其实默认网络还在蜂窝上。再 `adb shell cmd wifi connect-network AndroidWifi open` 就连上；
  用 `dumpsys connectivity | grep 'Active default network'` 核对。R22 当时的 API 35 镜像会自己连。
- **`adb shell run-as <包> kill -9 <进程>` 返回 1、进程还在**（X10，`shun-r39-a30`）：logcat 里 `avc: denied { sigkill } … runas_app → untrusted_app`，
  这台镜像的 SELinux 不让 run-as 给应用进程发 SIGKILL（X09 在 API 35 上能杀）。普通信号放行：要「原生崩溃」发 `kill -SEGV`，
  要「App 崩溃」用 `adb shell am crash <包>`（进程报一次 `RemoteServiceException: shell-induced crash` 退出）。
- **用 App 自己的 uid 停它的服务（`run-as <包> am stopservice …`）报 `asks to run as user -2 … requires INTERACT_ACROSS_USERS`**：
  加 `--user 0`。不加的话命令看着跑了，服务其实没停（没有 root 时想模拟「系统停掉服务」就用这个）。
- **设备测试中途把 App 杀了（测进程被杀后放回标签那类），之后 App 数据没了**：`flutter test` 发现 App 死了会顺手卸掉它。
  用 `flutter drive --driver test_driver/integration_test.dart --target … --keep-app-running`（`tool/r22-lifecycle.sh` 的 restore、`tool/x10-mosh.sh` 的 hostkill）。
- **按 uid 数流量时 `dumpsys netstats detail` 里 App 一直是 0 字节，连开了 SSH 也是 0**（R28，`shun-r39-a30`）：
  先看 `dumpsys netstats --poll` 的输出——API 30 上它报 `Security exception: Requires ... NETWORK_STACK`，什么都没刷新，
  detail 里是系统自己（默认 30 分钟一次）读的旧数。网络一变系统会自己读一次：`svc data disable`、等 3 秒、`svc data enable`、等 8 秒再读
  （`tool/r28-bas02-device.py` 的 `force_poll`）。这之前在这台镜像上记的「netstats 前后 0」都不是测量结果。API 36 上 `--poll` 是通的（R01）。
- **模拟器 `-tcpdump` 抓的包，按宿主机时间划窗口一个包都对不上**：它写的时间戳比宿主机慢整整一个时区（这台 Mac 是 JST，慢 9 小时）。
  拿文件最后写入时间减最后一个包的时间来校（`tool/r28-bas02-device.py pcap`）。包里还有 IPv6（`fec0::`），只解 IPv4 会漏一半。
- **Android 8.1 及更早的模拟器上 `adb logcat -c` 清不掉日志**（8.0 直接报 `failed to clear the 'main' log`）：
  按日志核对结果时别依赖清空，按"操作前已有几行"截取（`spikes/terminal_spike/tool/adb_key_check.sh` 就是这么做的）。

## 8. 仓库里有什么

| 目录 | 内容 |
|---|---|
| `lib/` | App 本体（Flutter + Riverpod + dartssh2）。终端引擎只经 `lib/infrastructure/terminal/` 的适配层接入 |
| `android/` | Android 工程和原生代码：SSH 保活前台服务、画中画、手机目录授权、插件桥、内嵌远程桌面 GPU 表面通道（`DesktopSurfaceChannel.kt` + `build-desktop-core.sh`）、拉起 UU 和 RustDesk 的桥 |
| `packages/plugin_api/` | 插件契约 v1.1（Dart 端，含内嵌桌面表面与控制帧契约） |
| `plugins/` | 插件的 Android 契约与 SDK（`provider-sdk/`，AIDL v1.1）、插件样例（`example/`）、真实的 Mosh 插件（`mosh/`）、本地 Shell 插件（`local-shell/`）与串口 / USB 插件（`serial/`），加上只用于测试的插件 APK（含 `fixture-surface/`）及 `linux-userland/` 评估说明 |
| `third_party/` | 自己维护的上游 fork（现在是 libghostty / flterm），说明见 `third_party/README.md` |
| `tool/` | 发布构建脚本（`build-release.sh`）；App 图标的源图和生成脚本（`brand/`，怎么改看 `render_icons.py` 开头）；测试工具：真实 SSH / 代理 / 跳板的 Docker 环境、多版本 tmux 环境（`tmux-fixture/`）、Tailscale 测试环境、假 Tailscale API、远程真机（`remote-device/`） |
| `spikes/` | 终端引擎验证工程（R04，现在用来在 Android 上验 fork），不进 App |
| `plan/v3/` | 计划、任务、用例、每批的实测证据 |
| `docs/` | 只有 shun 自己写的文档，地图在 `docs/README.md`：使用手册和 Mosh 使用指南（`user/`）、本机手册和架构、安全（`dev/`）、插件作者文档（`plugin-authors/`）、决策记录（`decisions/`） |
