import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/plugins/plugin_discovery.dart';
import 'package:shun/application/plugins/plugin_host_session.dart';
import 'package:shun/application/plugins/plugin_registry.dart';
import 'package:shun/application/plugins/plugin_terminal.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/plugins/plugin_host.dart';
import 'package:shun/infrastructure/plugins/android_plugin_bridge.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/presentation/vault/connection_type_sheet.dart';

import '../fixtures/fake_plugin_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('R48 主 App 零 USB 权限守卫与串口 / USB 独立插件契约', () {
    test('主 App（lib/ 与 android/app/）不持有任何 UsbManager / USB 串口授权或设备过滤能力', () {
      final dartUsbPatterns = [
        RegExp(r'android\.hardware\.usb'),
        RegExp(r'\bUsbManager\b'),
        RegExp(r'\bUsbDeviceConnection\b'),
        RegExp(r'USB_DEVICE_ATTACHED'),
      ];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final content = entity.readAsStringSync();
        for (final pattern in dartUsbPatterns) {
          expect(
            pattern.hasMatch(content),
            isFalse,
            reason: '主 App Dart 层不得申请或直接操作 USB 串口：${entity.path} 命中 ${pattern.pattern}',
          );
        }
      }

      final hostManifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(hostManifest, isNot(contains('USB_DEVICE_ATTACHED')));
      expect(hostManifest, isNot(contains('usb_device_filter')));
      expect(hostManifest, isNot(contains('android.permission.USB_PERMISSION')));

      final nativeUsbPatterns = [
        RegExp(r'\bUsbDeviceConnection\b'),
        RegExp(r'\bUSB_CLASS_COMM\b'),
        RegExp(r'\bUSB_CLASS_CDC_DATA\b'),
        RegExp(r'requestPermission\s*\('),
        RegExp(r'ACTION_USB_DEVICE_ATTACHED'),
        RegExp(r'0x0403|0x10[cC]4|0x1[aA]86'),
      ];
      for (final entity
          in Directory('android/app/src/main').listSync(recursive: true)) {
        if (entity is! File) continue;
        if (!entity.path.endsWith('.kt') &&
            !entity.path.endsWith('.java') &&
            !entity.path.endsWith('.c') &&
            !entity.path.endsWith('.cpp')) {
          continue;
        }
        final content = entity.readAsStringSync();
        for (final pattern in nativeUsbPatterns) {
          expect(
            pattern.hasMatch(content),
            isFalse,
            reason:
                'USB 串口授权与收发必须由独立插件自己承担，主 App Android 层不得持有：${entity.path} 命中 ${pattern.pattern}',
          );
        }
        // 主 App 中除 FIDO2 安全密钥桥（仅过滤 USB_CLASS_HID 通用 HID 钥匙）外，任何文件均不得接触 UsbManager。
        if (!entity.path.endsWith('SecurityKeyChannel.kt')) {
          expect(
            content.contains('UsbManager'),
            isFalse,
            reason: '主 App 非 FIDO2 模块不得引用 UsbManager：${entity.path}',
          );
        } else {
          expect(content, contains('UsbConstants.USB_CLASS_HID'));
        }
      }
    });

    test('plugins/serial 描述符与 AndroidManifest 满足零网络权限、显式非导出 USB 授权接收器与四类芯片表',
        () {
      final descriptorFile = File(
        'plugins/serial/src/main/res/raw/shun_plugin.json',
      );
      expect(descriptorFile.existsSync(), isTrue);
      final check = AuthorCheck.run(
        descriptorFile.readAsStringSync(),
        packageName: 'top.xdwa.shun.serial',
        serviceClass: 'top.xdwa.shun.serial.SerialProviderService',
      );
      expect(check.errors, isEmpty);
      expect(check.warnings, isEmpty);
      final descriptor = check.descriptor!;
      expect(descriptor.pluginId, 'shun.serial');
      expect(descriptor.displayName, '串口 / USB');
      expect(descriptor.license, 'Apache-2.0');
      expect(descriptor.capabilities, {Capability.terminalSession});
      expect(descriptor.permissions, {Permission.ownSessionInputOutput});
      expect(
        descriptor.permissions.contains(Permission.ownSessionEphemeralSecret),
        isFalse,
      );

      final manifest = File(
        'plugins/serial/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, isNot(contains('<uses-permission')));
      expect(manifest, isNot(contains('android.permission.INTERNET')));
      expect(manifest, isNot(contains('EXTERNAL_STORAGE')));
      expect(manifest, isNot(contains('QUERY_ALL_PACKAGES')));
      expect(manifest, isNot(contains('sharedUserId')));
      expect(
        manifest,
        contains('android:name="android.hardware.usb.host"'),
      );
      expect(manifest, contains('android:required="false"'));
      expect(manifest, contains('top.xdwa.shun.plugin.action.PROVIDER_V1'));
      expect(manifest, contains('top.xdwa.shun.plugin.action.SETTINGS_V1'));
      expect(manifest, contains('android:name=".UsbPermissionReceiver"'));
      expect(manifest, contains('android:exported="false"'));

      final usbFilterXml = File(
        'plugins/serial/src/main/res/xml/usb_device_filter.xml',
      ).readAsStringSync();
      // CDC-ACM (class=2 subclass=2), FTDI (1027), CP210x (4292), CH34x (6790)
      expect(usbFilterXml, contains('class="2" subclass="2"'));
      expect(usbFilterXml, contains('vendor-id="1027"'));
      expect(usbFilterXml, contains('vendor-id="4292"'));
      expect(usbFilterXml, contains('vendor-id="6790"'));
    });

    test('串口 / USB 插件接入宿主：未批准阻断、零凭据泄露，拔出适配器回报 failed:usb-detached 时如实结束且不假装在线',
        () async {
      const secureStorage =
          MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureStorage, (call) async => null);
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(secureStorage, null);
      });
      SharedPreferences.setMockInitialValues({});

      final descriptorJson = File(
        'plugins/serial/src/main/res/raw/shun_plugin.json',
      ).readAsStringSync();
      final bridge = FakePluginBridge()
        ..installed = [
          DiscoveredPackage(
            packageName: 'top.xdwa.shun.serial',
            serviceClass: 'top.xdwa.shun.serial.SerialProviderService',
            settingsActivity: 'top.xdwa.shun.serial.SerialSettingsActivity',
            descriptorJson: descriptorJson,
            signers: const [
              (
                sha256:
                    '7feb58259ea7ca210fc268f8df42ed4bd378ae04be2c270e31c559d6e9d00048',
                androidDebug: false,
              ),
            ],
            versionName: '0.1.0',
            versionCode: 1,
          ),
        ];

      final repository = await VaultRepository.open();
      final container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        androidPluginBridgeProvider.overrideWithValue(bridge),
      ]);
      addTearDown(container.dispose);

      await container.read(vaultControllerProvider.notifier).ready();
      final discovery = await container.read(pluginDiscoveryProvider.future);
      await discovery.start();

      final selectable =
          terminalPluginEntries(container.read(pluginRegistryProvider));
      expect(selectable.map((e) => e.pluginId), ['shun.serial']);
      expect(selectable.single.status, PluginStatus.needsApproval);

      final host = HostProfile({
        'id': 'serial-console-1',
        'label': '机柜交换机 Console',
        'hostname': 'do-not-leak.internal',
        'username': 'vault-admin',
        'password': 'VAULT-SECRET-NEVER-SENT',
        'port': 22,
        'protocol': 'plugin',
        pluginIdKey: 'shun.serial',
      });
      Future<bool> accept(HostProfile _, String __, String ___) async => true;
      final sessions = container.read(sessionControllerProvider.notifier);

      // 1. 未批准前直接拦截，不拉起插件服务。
      await expectLater(
        sessions.connect(host, accept),
        throwsA(
          isA<PluginHostUnavailable>()
              .having((e) => e.message, 'message', contains('还没批准')),
        ),
      );
      expect(bridge.connects, isEmpty);

      // 2. 批准证书后可正常打开串口控制台并双向传输字节，不透传任何保险库字段。
      await discovery.approve(selectable.single);
      expect(await sessions.connect(host, accept), isTrue);
      expect(bridge.connects, ['top.xdwa.shun.serial']);

      final tab = sessions.state.sessions.single;
      final link = tab.plugin! as PluginTerminalProvider;
      expect(link.protocol, '串口 / USB');

      bridge.event(1, 'active');
      bridge.data(
        '串口 / USB（FTDI · 0403:6001 · 115200 8N1 · 流控 无 · 独立插件直连，无网络权限）\r\nswitch# ',
      );
      await pumpEventQueue();
      expect(link.active, isTrue);
      expect(tab.terminal.allText(), contains('115200 8N1'));
      expect(tab.terminal.allText(), contains('switch#'));

      tab.terminal.sendText('show version\r');
      await pumpEventQueue();
      expect(bridge.writes, ['show version\r']);
      expect(bridge.writes.join(), isNot(contains('VAULT-SECRET-NEVER-SENT')));
      expect(bridge.writes.join(), isNot(contains('do-not-leak.internal')));

      // 3. 拔出 USB-OTG 适配器：插件立即发断开提示并先通过 Binder 回报 failed:usb-detached 再关闭流。
      // 宿主必须立刻解除活动状态（link.active == false），保留标签展示红字原因，绝不假装在线，后续按键直接丢弃不排队。
      bridge.data('\r\n\x1b[31m[串口已断开：USB 适配器已拔出]\x1b[0m\r\n');
      bridge.event(2, 'failed:usb-detached');
      await pumpEventQueue();

      expect(link.active, isFalse);
      expect(link.remoteExited, isFalse);
      expect(link.session.phase, SessionPhase.interrupted);
      expect(link.session.failure, 'usb-detached');
      expect(link.endNotice, contains('usb-detached'));
      expect(link.endNotice, contains('不会自动重连'));
      // 拔出断开不是正常 exit，标签应留在界面让用户看清断开原因而不是悄悄消失。
      expect(sessions.state.sessions, hasLength(1));

      final writesBeforeDetachInput = bridge.writes.length;
      tab.terminal.sendText('reboot\r');
      await pumpEventQueue();
      expect(
        bridge.writes.length,
        writesBeforeDetachInput,
        reason: '适配器拔出、会话结束后绝不能再向插件发送或积压按键',
      );
    });
  });
}
