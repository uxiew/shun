// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/presentation/desktop/host_endpoints_sheet.dart';
import 'package:shun/presentation/ui/components.dart';
import 'package:shun/presentation/vault/host_editor.dart';
import 'package:shun/presentation/vault/vault_screen.dart';

import '../support/prism_test_host.dart';

void main() {
  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (_) async => null);
  });

  testWidgets(
    'HostEndpointsSheet 支持新增 RDP / VNC / PVE / RustDesk 多端点、编辑与删除，落盘 JSON 零明文密钥',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({
        'shun_vault_v1': jsonEncode({
          'hosts': [
            {
              'id': 'pve-node',
              'label': '内网虚拟化宿主机',
              'hostname': '10.0.10.2',
              'port': 22,
              'username': 'root',
              'protocol': 'ssh',
            },
          ],
          'keys': const [],
          'snippets': const [],
          'customGroups': const [],
        }),
      });
      final repository = await VaultRepository.open();
      final container = ProviderContainer(
        overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      );
      addTearDown(container.dispose);
      await container.read(vaultControllerProvider.notifier).ready();

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: Scaffold(body: HostEndpointsSheet(hostId: 'pve-node')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 初始为空状态，点击「添加端点」新增 RDP 端点
      expect(find.text('还没有远程桌面端点'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('host-endpoints-empty-add')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('endpoint-label-field')),
        'Windows 跳板桌面',
      );
      await tester.enterText(
        find.byKey(const ValueKey('endpoint-port-field')),
        '13389',
      );
      final saveBtn = find.byKey(const ValueKey('endpoint-editor-save'));
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(find.text('Windows 跳板桌面'), findsOneWidget);

      // 2. 再新增 Proxmox VE 控制台端点
      await tester.tap(find.byKey(const ValueKey('host-endpoints-add')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('endpoint-tab-proxmox')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('endpoint-pve-node-field')),
        'pve-core',
      );
      await tester.enterText(
        find.byKey(const ValueKey('endpoint-pve-vmid-field')),
        '208',
      );
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(find.text('Proxmox VNC'), findsOneWidget);

      // 3. 核验 VaultController 持久化结构与零明文敏感字段
      final savedHost = container
          .read(vaultControllerProvider)
          .data!
          .hosts
          .singleWhere((h) => h.id == 'pve-node');
      expect(savedHost.endpoints.keys, containsAll(['ep_rdp', 'ep_pve_vnc']));
      final serialized = jsonEncode(savedHost.data['shunEndpoints']);
      expect(serialized, isNot(contains('password')));
      expect(serialized, isNot(contains('secret')));
      expect(serialized, isNot(contains('ticket')));
      expect(serialized, isNot(contains('token')));

      // 4. 删除 RDP 端点并确认仅剩 PVE 端点
      await tester.tap(
        find.byKey(const ValueKey('host-endpoint-delete-ep_rdp')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('host-endpoint-delete-confirm')),
      );
      await tester.pumpAndSettle();

      final afterDelete = container
          .read(vaultControllerProvider)
          .data!
          .hosts
          .singleWhere((h) => h.id == 'pve-node');
      expect(afterDelete.endpoints.keys.toList(), ['ep_pve_vnc']);
    },
  );

  testWidgets(
    'VaultScreen 与 HostEditor 集成：协议胶囊徽标、独立迁移远控主机（protocol: remote-desktop）与真未知协议区分',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      SharedPreferences.setMockInitialValues({
        'shun_vault_v1': jsonEncode({
          'hosts': [
            {
              'id': 'ssh-with-rdp',
              'label': '混合运维机',
              'hostname': '10.0.1.5',
              'port': 22,
              'username': 'ops',
              'protocol': 'ssh',
              'shunEndpoints': {
                'ep_rdp': {
                  'label': '图形桌面',
                  'tunnel': 'inherit_route',
                  'credential': 'inherit_host',
                  'resolution': {'mode': 'dynamic_fit'},
                  'protocol': {'kind': 'rdp', 'port': 3389},
                },
              },
            },
            {
              'id': 'rd_standalone',
              'label': '迁移独立桌面',
              'hostname': '',
              'port': 22,
              'username': '',
              'protocol': 'remote-desktop',
              'shunEndpoints': {
                'ep_rustdesk_1': {
                  'label': 'RustDesk 1',
                  'tunnel': 'direct',
                  'credential': 'prompt',
                  'resolution': {'mode': 'dynamic_fit'},
                  'protocol': {'kind': 'rustdesk', 'peer_id': '123456789'},
                },
                'ep_vnc_2': {
                  'label': '内网 VNC',
                  'tunnel': 'direct',
                  'credential': 'prompt',
                  'resolution': {'mode': 'dynamic_fit'},
                  'protocol': {'kind': 'vnc', 'port': 5901},
                },
              },
            },
            {
              'id': 'truly-unknown',
              'label': '未来未知主机',
              'hostname': '10.0.9.9',
              'port': 9999,
              'username': 'nobody',
              'protocol': 'quantum-shell',
            },
          ],
          'keys': const [],
          'snippets': const [],
          'customGroups': const [],
        }),
      });

      final repository = await VaultRepository.open();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
          child: const MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: Scaffold(body: VaultScreen()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 混合 SSH 主机显示 RDP 胶囊；独立远控主机显示端点摘要而非「不支持的连接类型」；真未知协议仍标「不支持的连接类型」
      expect(find.text('RDP'), findsWidgets);
      expect(
        find.byKey(const ValueKey('standalone-desktop-host-address')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('unsupported-host-address')),
        findsOneWidget,
      );

      // 2. 点击多端点独立远控主机 -> 弹出「远程桌面端点」面板，绝不误入 UnsupportedConnectionPage
      await tester.tap(find.text('迁移独立桌面'));
      await tester.pumpAndSettle();
      expect(find.text('远程桌面端点'), findsOneWidget);
      expect(find.text('RustDesk 1'), findsOneWidget);
      expect(find.text('内网 VNC'), findsOneWidget);
      Navigator.of(tester.element(find.text('RustDesk 1'))).pop();
      await tester.pumpAndSettle();

      // 3. 打开混合主机的 ⋮ 菜单 -> 点击「远程桌面」入口可直达端点面板
      await tester.tap(
        find.byKey(const ValueKey('vault-host-menu-ssh-with-rdp')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('host-menu-remoteDesktop')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('host-menu-remoteDesktop')));
      await tester.pumpAndSettle();
      expect(find.text('图形桌面'), findsOneWidget);
    },
  );

  testWidgets('HostEditor 高级分组支持草稿态新增桌面端点并随主机一并保存', (tester) async {
    tester.view.physicalSize = const Size(1200, 4800);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    HostProfile? savedResult;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
        child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    savedResult = await Navigator.of(context).push<HostProfile>(
                      MaterialPageRoute(builder: (_) => const HostEditor()),
                    );
                  },
                  child: const Text('open-editor'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open-editor'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(ShunTextFormField, '主机名 / IP'),
      '10.20.30.40',
    );
    await tester.enterText(
      find.widgetWithText(ShunTextFormField, '用户名'),
      'ubuntu',
    );

    // 展开「高级」并点击「添加桌面端点」
    final advHeader = find.byKey(const ValueKey('advanced-all'));
    await tester.ensureVisible(advHeader);
    await tester.tap(advHeader);
    await tester.pumpAndSettle();

    final addEpBtn = find.byKey(const ValueKey('host-editor-add-endpoint'));
    await tester.ensureVisible(addEpBtn);
    await tester.tap(addEpBtn);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('endpoint-tab-vnc')));
    await tester.pumpAndSettle();
    final saveEpBtn = find.byKey(const ValueKey('endpoint-editor-save'));
    await tester.ensureVisible(saveEpBtn);
    await tester.tap(saveEpBtn);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('host-editor-endpoint-ep_vnc')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('host-editor-save')));
    await tester.pumpAndSettle();

    expect(savedResult, isNotNull);
    expect(savedResult!.endpoints.keys, contains('ep_vnc'));
    expect(
      savedResult!.endpoints['ep_vnc']!.protocol,
      isA<VncEndpointConfig>(),
    );
  });
}
