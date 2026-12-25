# 给 shun 写插件

> 对应插件 API **1.1**（2026-12-24）。宿主的插件 API 版本在「设置 → 插件（实验）」最底下；不是 1.1 时，先看这几份文档有没有跟着改。

shun 是 Android 上的 SSH 终端与远控工作台 App（[Netcatty Mobile](https://github.com/kmh1145/Netcatty-mobile) 的 fork，包名 `top.xdwa.shun`，下面叫「宿主」）。
**插件是你自己写、用你自己的密钥签名的另一个 Android App。** 它给宿主提供终端会话或内嵌远程桌面画面（1.1 新增 `remote-desktop-surface`）：宿主把用户敲的键或控制帧发给它，它把终端字节流或渲染到宿主 `Surface` 的画面交回来。
用户在宿主的「设置 → 插件（实验）」里核对你的签名证书、点「批准」之后，宿主才会启动你的代码。

照这份文档做，你不需要宿主的源码，也不需要宿主的签名私钥。

| 文档 | 讲什么 |
|---|---|
| 本页 | 最快路线；从零做出一个插件、装上、批准、验证（第 1–8 步） |
| [capabilities.md](capabilities.md) | **先读**：每种能力、权限宿主用不用，插件做不到什么、为什么 |
| [contract.md](contract.md) | 接口约定：描述符每个字段、AIDL 每个方法、字节流/画面流和状态、报错怎么让宿主看见 |
| [troubleshooting.md](troubleshooting.md) | 出错了：按你看到的那句话查原因 |
| [compatibility.md](compatibility.md) | 版本号、升级规则、Android 版本和 ABI、测过什么 |
| [licensing.md](licensing.md) | 许可：宿主、SDK、样例、Mosh 插件、远控伴生插件各是什么许可 |

## 最快路线（约 10 分钟）

工具都装好的前提下（JDK 17、Android SDK，见下面「你要准备什么」；项目这台 Mac 上 `source ../.toolchain/env.sh` 就全有了）：

```bash
# 1. 宿主装到设备上（安装包由项目所有者给你）
adb install -r 宿主.apk
# 2. 一步起工程：复制样例、改名、生成你的密钥、从宿主安装包读证书、自查、构建（不改仓库里的任何文件）
<仓库>/plugins/example/tools/new-plugin.sh com.alice.notes com.alice.notes "Alice 的笔记终端" --host-apk 宿主.apk --build
# 3. 装插件（路径脚本最后会打出来）
adb install -r ~/shun-plugins/notes/app/build/outputs/apk/release/app-release.apk
```

4. 宿主「设置 → 插件（实验）」→ 点你的插件 → 详情页的证书 SHA-256 和脚本打出的「你的证书」对一下 →「批准」。
5. 点「会话测试」→「开始」：看到「插件回报：运行中（active）」和欢迎语就通了。敲 `help` 发送、点「改成 100×30」、点「关闭会话」，见第 7 步。

项目这台 Mac 上（Gradle 有缓存）第 2 步实测 7–9 秒；新机器第一次要下载 Gradle 和 Android Gradle Plugin，看网速。
脚本做了第 1–4 步的全部手工活；想知道它做了什么、或者不想用脚本，看下面的手动做法。接着就是改 `TerminalShell.java` 写你自己的逻辑（第 8 步）。

## 先说清楚现在能做什么

- **只有 Android。** 插件是 APK，iOS 上没有这套东西。
- **「终端会话」（`terminal-session`）和「内嵌远控画面」（`remote-desktop-surface`，1.1 新增）两种插件可用。** 描述符里还能写设备目录、外部远控拉起之类的能力名，但宿主现在不会调用第三方插件的这些能力。每一项的现状见 [capabilities.md](capabilities.md)。
- **用户在宿主里这样用你的插件**：
  - 终端插件：主机编辑器里把协议选成「插件」、选你的插件，就能从主机列表开你的标签（标签名后面标着你的 `displayName`）；插件详情页的「会话测试」给你自己核对协议用。宿主**不给你任何主机数据**：`openSession` 只有尺寸和字节流，连哪里、用什么账号，由你的设置页让用户填。
  - 内嵌远控画面伴生插件（`apiMinor >= 1`，参考 `plugins/fixture-surface`）：可声明 `supportedRoutes: ["host-tunnel"]` 且无需申请 `android.permission.INTERNET`，由宿主按主机的 SOCKS5 / 多跳 SSH 跳板链自动打通隧道，把匿名 `socketpair` 一端 `tunnelStream`、控制帧流 `controlStream` 和宿主 `TextureRegistry` 的 `Surface` 交给你渲染（详见 [contract.md](contract.md) 第 3、5 节）。
  - Mosh 插件是宿主专门接进去的（它要宿主先 SSH 上去启动 mosh-server），不走上面两条通用入口。

## 仓库里这几类「插件」不是一回事

| 类别 | 在哪 | 是什么 | 能照着写吗 |
|---|---|---|---|
| **样例** | `plugins/example` | Hello 终端：一个很小的行编辑「shell」，演示认人、版本协商、字节流、改尺寸、关闭、设置页 | **能，从它开始** |
| 测试插件 | `plugins/fixture-*` | 只给宿主做测试：echo 原样回显，还有故意不理关闭、发假事件、握手抛异常的变体；rogue 故意冒充宿主；假 UU、假 RustDesk、回放输入法 | 不要。有的是故意做坏的 |
| 真实插件 | `plugins/mosh` | Mosh 运行时：官方 mosh-client 交叉编译进 APK，经 PTY 接到宿主给的字节流上 | 结构可以参考；它带 native 代码、按 GPL 分发，还用到一个只给 Mosh 的方法 |
| 外部 App 适配 | 宿主内置的「UU 远程调用」「RustDesk 调用」 | **不是插件 APK**：宿主按 UU、RustDesk 公开的链接格式去拉起它们自己的 App，它们不实现本 SDK | 不适用 |

## 你能读的材料

做插件只需要这些（复验时也只看这些）：

- `docs/plugin-authors/`：本目录。
- `plugins/example/`：样例工程。
- `plugins/provider-sdk/`：契约库。AIDL 接口（`src/main/aidl/`）和四个 Java 类：`CallerVerifier`（认调用方）、`SignerDigests`（从系统读证书）、`ProviderSessions`（会话表）、`PluginContract`（常量）。
- `packages/plugin_api/`：宿主判定插件能不能用的规则（Dart），以及构建前自查描述符的命令。
- `plan/v3/contracts/plugin-manifest.schema.json`：描述符的 JSON Schema。
- 可选参考：`plugins/mosh/`（带原生代码的真实插件）和它的许可台账 `plugins/mosh/LICENSES.md`。

宿主的 `lib/`、`android/` 不用看。

代码注释和测试名里还有 `PLG06`、`SDK03` 这类编号：那是本项目内部的验证用例编号，只标明这条规则由哪条用例守着。你不用去找它们对应的文档，规则本身都写在这几份作者文档里。

## 你要准备什么

| 东西 | 要求 | 没有会怎样 |
|---|---|---|
| 宿主 APK | 项目所有者给你（现在没有公开发布）。本机就是 `shun/v3` 分支编出来的 debug 包 | — |
| 设备 | Android 7.0（API 24）及以上、**arm64** 的手机或模拟器，开着 USB 调试 | 宿主只带 arm64-v8a 的原生库，别的 ABI 没测过 |
| JDK | 17 | `./gradlew` 报 `Unable to locate a Java Runtime`（macOS 上的说法） |
| Android SDK | platform 36、build-tools 36.0.0（里面有 `apksigner`）、platform-tools（`adb`）。设 `ANDROID_HOME` 指向它 | 报 `SDK location not found` |
| Gradle | 不用装：样例自带 wrapper，第一次构建自动下载 Gradle 9.1.0（压缩包 232 MB，解开连包约 740 MB）和 Android Gradle Plugin 9.0.1 及其依赖（这部分没在空缓存上量过），要联网 | 第一次构建失败 |
| Dart SDK | 可选，只给第 4 步的自查用；Flutter 自带的也行 | 跳过自查 |
| perl | `new-plugin.sh` 改名时用（macOS、Linux 一般自带） | 脚本报「要 perl」 |

**在项目这台 Mac 上**：`source ../.toolchain/env.sh`，上面的 JDK、SDK、Dart、Gradle 缓存就都有了，不用联网。

## 手动做法：第 1–4 步

用了上面的 `new-plugin.sh` 就不用做这四步，直接看第 5 步。

## 第 1 步：复制样例（先别改名）

```bash
mkdir -p ~/my-plugin
rsync -a --exclude build --exclude .gradle <仓库>/plugins/example <仓库>/plugins/provider-sdk ~/my-plugin/
rsync -a --exclude .dart_tool <仓库>/packages/plugin_api ~/my-plugin/example/tools/   # 第 4 步的自查用；不自查可以不拷
cd ~/my-plugin/example
```

先别改名：照第 2–7 步原样编通、装上、看到会话通了，再到第 8 步改成你自己的。这样工具链和设备有没有问题先排除了，之后改出毛病就知道是改出来的。
**现在还编不了**：没有签名配置（第 2 步）和宿主证书（第 3 步），`./gradlew assembleRelease` 在 `preBuild` 就停下，告诉你缺哪一步。

两个目录要放在同一个父目录下：样例默认在 `../provider-sdk` 找契约库。放别处就在 `gradle.properties` 里加一行 `shunSdkDir=<provider-sdk 的路径>`，
不加会报 `找不到 provider-sdk：…`。

## 第 2 步：生成你自己的签名密钥

```bash
mkdir -p ~/shun-plugin-keys
keytool -genkeypair -keystore ~/shun-plugin-keys/my-plugin.jks -alias plugin \
  -keyalg RSA -keysize 3072 -validity 10000 -dname "CN=你的名字"
# 会问两次密码（一次输入、一次确认），记住它
```

```bash
cp signing.properties.example signing.properties    # 已被 .gitignore 忽略，别提交
```

把 `signing.properties` 里的 `storeFile`、`storePassword`、`keyPassword` 改成你的（`keyAlias` 就是上面的 `plugin`）。
**`keyPassword` 和 `storePassword` 填同一个密码**：JDK 9 起 keytool 默认建 PKCS12 密钥库，里面的密钥口令就是密钥库口令，keytool 也只问这一个。
填成别的，构建时报 `KeytoolException: Failed to read key plugin from store "…": Get Key failed: Given final block not properly padded…`（实测）。

- **这把密钥要一直用下去。** 丢了就没法发新版本：同一个包名换了密钥，系统不让覆盖安装，用户只能卸载重装、在宿主里重新批准。
- 你的证书指纹要公布给用户，他们批准时拿来核对。构建出 APK 之后最准的读法（输出就是宿主详情页上那串小写、不带冒号的 64 位十六进制）：
  `$ANDROID_HOME/build-tools/36.0.0/apksigner verify --print-certs app/build/outputs/apk/release/app-release.apk`，取 `certificate SHA-256 digest` 那一行。
  只有密钥库时：`keytool -list -v -keystore ~/shun-plugin-keys/my-plugin.jks -alias plugin | awk '/SHA256:/{print $2}' | tr -d ':' | tr 'A-F' 'a-f'`
  （keytool 的输出带冒号、大写，中文系统上其他行是中文，只有 `SHA256:` 那一行要）。
- 别用 Android 调试证书（`~/.android/debug.keystore`）签：正式版宿主一律拒收（「debug 证书签名的插件只在开发构建中可用」），
  开发版宿主也会标出来。样例的 debug 包、release 包都用你的密钥签，避开这个坑。

## 第 3 步：告诉插件信任哪个宿主

插件只接受用某一张证书签名的宿主来调它，不然谁冒充宿主都能用你的插件。这张证书的 SHA-256 写进 `gradle.properties`：

```properties
shunHostSha256=67111bde75fa3a641411aa5659fde8ff3485bfaf9d60bb38be219f02bdf12589
```

上面这串是项目现在这台 Mac（10-13 搬机后）上编的 debug 宿主的证书。**你手里的宿主不一定是这张**，两种办法取：

- 装好宿主后打开「设置 → 插件（实验）」，拉到最底下「给插件作者」：「本 App 的签名证书 SHA-256」那一行，长按能复制；
- 或者对宿主 APK 文件：`$ANDROID_HOME/build-tools/36.0.0/apksigner verify --print-certs 宿主.apk`，取 `certificate SHA-256 digest` 那一行。
  （别用 `keytool -printcert -jarfile 宿主.apk`：它读不了这种只有 v2/v3 签名的包，只打印 `Not a signed jar file`。）

写错了会怎样：构建照样成功，装上也能批准，但「连接测试」报 **「连接失败：插件拒绝了宿主：top.xdwa.shun 的签名证书不是信任的那张」**。
debug 宿主是用编它那台电脑的调试证书签的，换一台电脑编的宿主证书就不同；要同时支持几个宿主，用逗号隔开写几张。

包名也要对上。插件只认一个宿主包名：`gradle.properties` 的 `shunHostPackage`，不写就是正式版的 `top.xdwa.shun`。
手上的宿主是自己 `flutter run`（或 `flutter build apk --debug`）编的调试版时，它的包名是 `top.xdwa.shun.debug`，要加一行：

```properties
shunHostPackage=top.xdwa.shun.debug
```

`new-plugin.sh --host-apk` 会从宿主安装包里读出包名替你写上。写错了：同样能批准，「连接测试」报
**「连接失败：插件拒绝了宿主：调用方 UID … 不是 top.xdwa.shun」**。要对着正式版和调试版都测，就分别编两次。

## 第 4 步：构建

```bash
./gradlew assembleRelease
# 产物：app/build/outputs/apk/release/app-release.apk（样例约 660 KB）
```

项目这台 Mac 上有缓存时约 6–13 秒。缺配置会在这一步报出来，并说去看哪一步：

```text
shunHostSha256 没填或格式不对：…怎么取见 docs/plugin-authors/README.md 第 3 步
缺签名配置 …/signing.properties：照 signing.properties.example 写一份。…第 2 步
```

**可选：构建前自查描述符**（要 Dart SDK）。报出来的话和宿主插件页上的一字不差，省得装到手机上才发现：

```bash
tools/check-descriptor.sh app/src/main/res/raw/shun_plugin.json \
  --package example.shun.hello --service example.shun.hello.HelloProviderService
# 通过（宿主 API 1.0 的判定）。证书和批准要装到设备上再看。
```

它用第 1 步拷进 `tools/plugin_api` 的那份判定代码，不 `pub get`、不往任何地方写文件（临时生成一份包配置，跑完就删）。
没拷的话报「找不到 plugin_api」；在 shun 仓库里直接跑 `<仓库>/plugins/example/tools/check-descriptor.sh …` 也行，它用仓库的 `packages/plugin_api`，同样不改仓库。
有提醒（比如「没写 license」「宿主不会调用 device-catalog」）不算失败，照样「通过」，但值得看一眼。

## 第 5 步：装到设备

```bash
adb install -r 宿主.apk                                        # 还没装宿主的话
adb install -r app/build/outputs/apk/release/app-release.apk
```

宿主不下载、不安装插件，都是你（或用户）自己装。插件 App 没有桌面图标，桌面上看不到它是正常的。

## 第 6 步：在宿主里核对证书、批准

1. 打开宿主 →「设置」→ 往下拉 →「插件（实验）」。你的插件在列表里，状态「待批准」。
   这时候宿主只读了你的描述符，**没启动你的任何代码**（`adb shell pidof example.shun.hello` 什么都不打印）。
2. 点进去看详情页：插件 ID、包名、版本、能力、申请的权限，以及**签名证书 SHA-256**——和第 2 步你自己读出的那串对一下。
3. 点「批准」，确认框里再显示一遍证书，点「批准」。状态变「可用」，出现「连接测试」「会话测试」「停用」「撤销批准」「打开插件的设置页」。

**用户不批准是什么样**：详情页**没有「拒绝」按钮**。确认框里点「取消」、或者干脆不点「批准」，插件就一直是「待批准」，宿主不启动它的任何代码。
批准过又不想用了：「停用」（批准记录留着，随时「启用」）或「撤销批准」（回到「待批准」）。
列表里的 **「已拒绝」不是用户点出来的**，是宿主按规则判的：包名和描述符不符、换了签名、冒用保留的 ID、debug 证书装在正式版宿主上等，原因写在条目上，没有批准按钮。

列表里没有你的插件、或者状态是「不兼容」「已拒绝」：看 [troubleshooting.md](troubleshooting.md)，条目上写着原因。

## 第 7 步：验证会话通了

**连接测试**：详情页点「连接测试」，应显示「握手成功（插件核对了宿主证书），ping 往返正常」。
这一步宿主绑定你的服务、调 `handshake`（你的插件核对宿主证书、协商版本）、再调一次 `ping`。
再点一次显示「已经连着（之前握过手），沿用这条连接：ping 往返正常…」：宿主对一个插件只留一条连接，连着就只 ping、不重新握手。

**会话测试**：点「会话测试」→「开始」。样例的结果应该是这样（模拟器上实测，毫秒数每次不同）：

```text
75 ms  连接：握手成功（插件核对了宿主证书），ping 往返正常
116 ms  打开会话：80×24，代次 1
117 ms  插件回报：运行中（active）
```

先点过「连接测试」（或者插件正有别的会话开着）时，第一行是「连接：已经连着（之前握过手），沿用这条连接：ping 往返正常…」——宿主对一个插件只留一条连接，连着就不重新握手。两种都算通。

框里是你的插件写回来的字节，控制字符写成 `^X`（`^[` 是 ESC）：

```text
^[[1;36mHello 终端^[[0m：shun 插件样例
宿主 API 1.0 · 终端 80×24 · 输入 help 看命令
hello>
```

接着：

| 做什么 | 应该看到 |
|---|---|
| 输入框敲 `help`，点「发送」 | 步骤里「内容：help^M」（`^M` 是回车 `\r`，默认勾着「末尾加回车」）；框里出现命令列表 |
| 点「改成 100×30」，再发 `size` | 「插件确认尺寸 100x30」；框里「终端大小：100 列 × 30 行」 |
| 发 `color` | 框里 `^[[31m红^[[0m …`：颜色转义序列原样到了宿主 |
| 点「关闭会话」 | 「正在关闭：本 App 先关了自己这一端，再请插件关」→「已关闭：插件确认已停止（closed）」 |
| 点「重新开始」，发 `exit` | 框里「再见。插件这边结束会话。」→「已关闭：插件自己结束了会话（closed）」 |

插件这边的日志：`adb logcat -s ShunHello`（样例的 TAG；改成你自己的）。宿主那边大多数问题只显示在界面上、不写 logcat，哪些有日志见 [troubleshooting.md](troubleshooting.md) 开头。

到这里，授权 → 版本协商 → 字节流 → 改尺寸 → 关闭都走过一遍了。

**像用户那样用一次**：宿主「保险库」右上角「添加连接」→ 点表单顶上的「连接类型」，在「终端」下面点你的插件 → 起个名字保存 → 点它连接。
列表里没有你的插件、或者按不动，就是它还没批准或者不可用，灰色那行下面写着原因。
标签里就是你的插件写出的终端，按键面板、粘贴照常；关标签时宿主请你的插件关会话。

## 不装宿主能测什么

**会话逻辑在电脑上测**：样例把「收到什么、回什么」写在纯 Java 的 `HelloShell`（脚本起的工程里叫 `TerminalShell`）里，不碰任何 Android 类，
`app/src/test` 里有它的 9 条 JVM 单测，`./gradlew :app:testDebugUnitTest` 几秒跑完，不用设备、不用宿主。你的插件也这样分：逻辑写成纯 Java，
`Session` 类只管把 FD 接到逻辑上。

**握手、认人、字节流这一层要装宿主测**，用宿主的「会话测试」。SDK 里不提供「假宿主」，原因：

- 插件只接受宿主那张证书签的、包名是 `shunHostPackage`（默认 `top.xdwa.shun`）的调用方（`CallerVerifier`）。假宿主要么用同一个包名（和真宿主装不到一台设备上），
  要么让插件额外信任一个假宿主——这得在插件里放开一个口子，只在 debug 包里放开也容易被带进发布包，削弱的正是这层认人。
- 假宿主要把宿主的插件桥（绑定、握手、socketpair、背压、关闭确认）重写一遍，几百行，写出来也不等于真宿主的行为。

宿主的会话测试只发你敲的那一行、把插件写回的字节原样（控制字符转义）显示出来，每一步写结果，够用来核对协议这一层。

## 第 8 步：改成你自己的插件

要一起改的（漏一处宿主就会报出来，见 [troubleshooting.md](troubleshooting.md)）：

| 改什么 | 在哪 | 规则 |
|---|---|---|
| 包名 | `app/build.gradle.kts` 的 `applicationId`、`namespace`；描述符的 `packageName`（用 `new-plugin.sh` 起的工程这几样已经改好了） | 描述符的 `packageName` 必须等于实际安装的包名，否则「已拒绝：描述符声称的包名与实际安装包不一致」 |
| Java 包和服务类 | `app/src/main/java/` 的目录和 `package` 行；描述符的 `serviceClass` | `serviceClass` 必须是声明插件 action 的那个服务的全名，否则「不兼容：描述符自称的服务类与实际声明插件 action 的服务不一致」 |
| 插件 ID | 描述符 `pluginId` | 小写字母、数字、下划线，至少两段用点隔开（`com.yourname.foo`）；`builtin.` 开头的是宿主保留的 |
| 名字、版本 | 描述符 `displayName`、`version`；`versionName`、`versionCode` | `version` 是 `x.y.z`；每次发新版本 `versionCode` 加 1 |
| 会话逻辑 | `HelloShell.java`（脚本起的工程里是 `TerminalShell.java`），连同它的 JVM 单测 | 换成你的。字节流约定见 [contract.md](contract.md)「会话」。接线（`HelloSession` / `TerminalSession`）一般不用动 |
| 设置页 | `SettingsActivity.java` | 不要就把它和清单里那个 `<activity>`（连同上面的注释）一起删掉，就这两样，删完照样编得过（实测）；欢迎语按默认用彩色 |
| 许可 | 描述符 `license` | 写你的插件实际的许可，见 [licensing.md](licensing.md) |

发新版本、换密钥、宿主升级 API 时会怎样，见 [compatibility.md](compatibility.md)。
