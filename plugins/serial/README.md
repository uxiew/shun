# shun 串口 / USB 插件（`plugins/serial`，R48）

独立 Android 终端插件 APK（包名 `top.xdwa.shun.serial`，`pluginId = "shun.serial"`，许可证 `Apache-2.0`），通过 `X12` 标准插件接口（`PROVIDER_V1` AIDL + `socketpair`）向宿主提供 USB-OTG 串口控制台会话。

## 设计边界

- **USB 权限完全由插件自己申请，主 App 不拿任何 USB 串口权限**：
  - 宿主（`lib/` 与 `android/app/`）不包含任何 `UsbManager`、`UsbDeviceConnection`、`requestPermission` 或 `USB_DEVICE_ATTACHED` 设备过滤声明，也不把任何主机地址、密码、私钥或保险库数据传给插件；
  - 本插件 `AndroidManifest.xml` **不申请任何 `<uses-permission>`**（零 `INTERNET`、零外部存储、零 `QUERY_ALL_PACKAGES`），仅按 `android:required="false"` 声明 `android.hardware.usb.host`，并在插件自己的设置页（`SerialSettingsActivity`）里通过 `UsbManager.requestPermission` 指向非导出显式接收器 `UsbPermissionReceiver` 向系统申请所选适配器的访问权限。
- **四类主流 USB-OTG 串口协议/芯片支持**：
  - `CDC-ACM`（USB PSTN 1.2：`SET_LINE_CODING` `0x20` + `SET_CONTROL_LINE_STATE` `0x22`，覆盖标准 CDC 串口、ESP32-S3/C3、STM32 VCP、RP2040 及沁恒 CH9102/CH343 CDC 模式）；
  - `FTDI`（`0x0403`：FT232R/BM、FT2232C/D/H、FT4232H、FT232H、FT230X/231X/234XD；3 MHz 基准时钟 1/8 分数分频与 `< 3%` 误差校验，并按 `maxPacketSize` 包边界剥除每包前 2 字节调制解调器状态头）；
  - `CP210x`（`0x10C4`：CP2101/2102/2102N/2104/2105/2108/2109；遵循 Silicon Labs AN571 的 `IFC_ENABLE`、`SET_BAUDRATE`、`SET_LINE_CTL`、`SET_CHARS`、16 字节 `SET_FLOW` 与 `SET_MHS`）；
  - `CH34x`（`0x1A86`：CH340/CH340G/CH340C/CH341A；12 MHz 预分频波特率寄存器 `0x1312`/`0x0F2C`、`LCR 0x2518`、`0x2727` 硬件 `RTS/CTS` 与 `0xA4` DTR/RTS 控制）；
  - 非串口 USB 外设（FIDO2 安全密钥/键盘等 HID `0x03`、U 盘 `0x08`、USB Hub `0x09`）一律跳过，绝不触碰。
- **热拔出如实结束，绝不假装还连着**：
  - `SerialProviderService` 动态监听 `UsbManager.ACTION_USB_DEVICE_DETACHED`，且 `AndroidUsbGateway` 在每次批量读写异常时复核系统 USB 在线状态与授权；
  - 一旦适配器拔出或权限被系统收回，立即先向宿主发送 `onSessionEvent(..., "failed:usb-detached")` 再关闭 `socketpair` 与 USB 连接，宿主终端红字显示断开原因且不自动重连、不排队重发断开前的按键。

## 本地验证与构建

```bash
# 1. 描述符契约自查
plugins/example/tools/check-descriptor.sh \
  plugins/serial/src/main/res/raw/shun_plugin.json \
  --package top.xdwa.shun.serial \
  --service top.xdwa.shun.serial.SerialProviderService

# 2. 协议寄存器编码、FTDI 状态头剥除、流控与热拔出断连 JVM 单测
./android/gradlew -g ../.toolchain/gradle-home --offline -p plugins \
  :serial:testDebugUnitTest :serial:assembleRelease \
  -PhostSha256=67111bde75fa3a641411aa5659fde8ff3485bfaf9d60bb38be219f02bdf12589 \
  -PhostPackage=top.xdwa.shun.debug \
  -PsignWith=author
```
