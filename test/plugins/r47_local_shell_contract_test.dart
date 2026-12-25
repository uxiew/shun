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

  group('R47 主 App 零 exec 守卫与本地 Shell 独立插件契约', () {
    test('主 App（lib/ 与 android/app/）不包含任何本地 Shell exec 或 /dev/ptmx 能力', () {
      final dartExecPatterns = [
        RegExp(r'\bProcess\s*\.\s*(run|runSync|start)\b'),
        RegExp(r'/system/bin/sh'),
        RegExp(r'/dev/ptmx'),
      ];
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final content = entity.readAsStringSync();
        for (final pattern in dartExecPatterns) {
          expect(
            pattern.hasMatch(content),
            isFalse,
            reason: '主 App Dart 层不得引入本地 exec 能力：${entity.path} 命中 ${pattern.pattern}',
          );
        }
      }

      final androidMainDir = Directory('android/app/src/main');
      final nativeExecPatterns = [
        RegExp(r'\bProcessBuilder\b'),
        RegExp(r'Runtime\s*\.\s*getRuntime\s*\(\s*\)\s*\.\s*exec\b'),
        RegExp(r'/system/bin/sh'),
        RegExp(r'/dev/ptmx'),
      ];
      for (final entity in androidMainDir.listSync(recursive: true)) {
        if (entity is! File) continue;
        if (!entity.path.endsWith('.kt') &&
            !entity.path.endsWith('.java') &&
            !entity.path.endsWith('.c') &&
            !entity.path.endsWith('.cpp')) {
          continue;
        }
        final content = entity.readAsStringSync();
        for (final pattern in nativeExecPatterns) {
          expect(
            pattern.hasMatch(content),
            isFalse,
            reason: '主 App Android 层不得引入本地 exec 或 PTY 能力：${entity.path} 命中 ${pattern.pattern}',
          );
        }
      }
    });

    test('plugins/local-shell 描述符与 AndroidManifest 满足零网络/零外部存储/零临时凭据约束', () {
      final descriptorFile = File(
        'plugins/local-shell/src/main/res/raw/shun_plugin.json',
      );
      expect(descriptorFile.existsSync(), isTrue);
      final check = AuthorCheck.run(
        descriptorFile.readAsStringSync(),
        packageName: 'top.xdwa.shun.localshell',
        serviceClass: 'top.xdwa.shun.localshell.LocalShellProviderService',
      );
      expect(check.errors, isEmpty);
      expect(check.warnings, isEmpty);
      final descriptor = check.descriptor!;
      expect(descriptor.pluginId, 'shun.local_shell');
      expect(descriptor.displayName, '本地 Shell');
      expect(descriptor.license, 'Apache-2.0');
      expect(descriptor.capabilities, {Capability.terminalSession});
      expect(descriptor.permissions, {Permission.ownSessionInputOutput});
      expect(
        descriptor.permissions.contains(Permission.ownSessionEphemeralSecret),
        isFalse,
      );

      final manifest = File(
        'plugins/local-shell/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      expect(manifest, isNot(contains('<uses-permission')));
      expect(manifest, isNot(contains('android.permission.INTERNET')));
      expect(manifest, isNot(contains('EXTERNAL_STORAGE')));
      expect(manifest, isNot(contains('QUERY_ALL_PACKAGES')));
      expect(manifest, isNot(contains('sharedUserId')));
      expect(manifest, contains('top.xdwa.shun.plugin.action.PROVIDER_V1'));
      expect(manifest, contains('top.xdwa.shun.plugin.action.SETTINGS_V1'));

      final adrFile = File('docs/decisions/local-shell-and-linux-userland.md');
      expect(adrFile.existsSync(), isTrue);
      final adrText = adrFile.readAsStringSync();
      expect(adrText, contains('SHA-256'));
      expect(adrText, contains('GPL'));
      expect(adrText, contains('W^X'));
    });

    test('本地 Shell 插件在宿主中按 X12 终端插件接入：出现在类型列表、批准前阻断、批准后不透传任何宿主秘密',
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
        'plugins/local-shell/src/main/res/raw/shun_plugin.json',
      ).readAsStringSync();
      final bridge = FakePluginBridge()
        ..installed = [
          const DiscoveredPackage(
            packageName: 'top.xdwa.shun.localshell',
            serviceClass:
                'top.xdwa.shun.localshell.LocalShellProviderService',
            settingsActivity:
                'top.xdwa.shun.localshell.LocalShellSettingsActivity',
            descriptorJson: null,
            signers: [
              (
                sha256:
                    '7feb58259ea7ca210fc268f8df42ed4bd378ae04be2c270e31c559d6e9d00001',
                androidDebug: false,
              ),
            ],
            versionName: '0.1.0',
            versionCode: 1,
          ),
        ];
      // 填入真实描述符文本。
      bridge.installed = [
        DiscoveredPackage(
          packageName: bridge.installed.single.packageName,
          serviceClass: bridge.installed.single.serviceClass,
          settingsActivity: bridge.installed.single.settingsActivity,
          descriptorJson: descriptorJson,
          signers: bridge.installed.single.signers,
          versionName: bridge.installed.single.versionName,
          versionCode: bridge.installed.single.versionCode,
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

      // 1. 出现在「连接类型 → 更多 → 终端插件」候选列表中，初始为待批准。
      final selectableBefore =
          terminalPluginEntries(container.read(pluginRegistryProvider));
      expect(selectableBefore.map((e) => e.pluginId), ['shun.local_shell']);
      expect(selectableBefore.single.status, PluginStatus.needsApproval);

      final host = HostProfile({
        'id': 'local-1',
        'label': '手机本地 Shell',
        'hostname': 'should-not-leak.internal',
        'username': 'secret-user',
        'password': 'NEVER-SENT-TO-PLUGIN',
        'port': 22,
        'protocol': 'plugin',
        pluginIdKey: 'shun.local_shell',
      });
      Future<bool> accept(HostProfile _, String __, String ___) async => true;
      final sessions = container.read(sessionControllerProvider.notifier);

      // 2. 未批准前连接直接在本机阻断，不绑定插件服务。
      await expectLater(
        sessions.connect(host, accept),
        throwsA(
          isA<PluginHostUnavailable>()
              .having((e) => e.message, 'message', contains('还没批准')),
        ),
      );
      expect(bridge.connects, isEmpty);
      expect(bridge.opened, isEmpty);

      // 3. 用户核对证书批准后可打开本地 Shell 标签，输入/输出/改尺寸双向流转且不泄漏任何主机字段。
      await discovery.approve(selectableBefore.single);
      expect(await sessions.connect(host, accept), isTrue);
      expect(bridge.connects, ['top.xdwa.shun.localshell']);
      expect(bridge.opened.single.cols, 80);
      expect(bridge.opened.single.rows, 24);

      final tab = sessions.state.sessions.single;
      final link = tab.plugin! as PluginTerminalProvider;
      expect(link.protocol, '本地 Shell');
      bridge.event(1, 'active');
      bridge.data('本地 Shell（/system/bin/sh · 独立插件沙箱，无网络权限）\r\n\$ ');
      await pumpEventQueue();
      expect(tab.terminal.allText(), contains('/system/bin/sh'));

      tab.terminal.sendText('pwd\r');
      await pumpEventQueue();
      expect(bridge.writes, ['pwd\r']);
      expect(bridge.writes.join(), isNot(contains('NEVER-SENT-TO-PLUGIN')));
      expect(bridge.writes.join(), isNot(contains('should-not-leak.internal')));

      // 4. 在本地 Shell 中敲 exit 正常退出后标签自动关闭、不自动重连。
      bridge.event(2, 'closed');
      await pumpEventQueue();
      expect(link.remoteExited, isTrue);
      expect(sessions.state.sessions, isEmpty);
    });
  });
}
