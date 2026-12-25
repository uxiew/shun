import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/plugins/rustdesk.dart';
import 'package:shun/application/plugins/uuremote.dart';
import 'package:shun/application/tailscale/tailscale_catalog_refresh.dart';
import 'package:shun/application/vault/host_endpoint_migration.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/vault/remote_entry.dart';
import 'package:shun/infrastructure/plugins/rustdesk_external.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';

import '../rustdesk_fakes.dart';

class _FailLedgerBackend extends MemoryRustDeskBackend {
  bool failLedgerWrite = false;

  @override
  Future<void> write(String key, String value) async {
    if (failLedgerWrite && key == rustDeskEndpointMigrationLedgerKey) {
      throw StateError('simulated-crash-before-ledger-commit');
    }
    await super.write(key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async => null);
  });

  final fixedNow = DateTime.utc(2026, 12, 22, 12);

  Future<VaultController> openEmptyVault() async {
    SharedPreferences.setMockInitialValues({});
    final controller = VaultController(await VaultRepository.open());
    await controller.ready();
    return controller;
  }

  test('已关联 SSH 主机的 RustDesk 条目挂载为 ep_rustdesk，独立与孤儿条目提升为带标签主机', () async {
    final vault = await openEmptyVault();
    addTearDown(vault.dispose);

    final sshHost = applyCatalogChange(
      HostProfile.create(
        id: 'ssh-win-1',
        label: '办公 Windows',
        hostname: '100.64.0.10',
        username: 'ops',
      ).copyWith(
        hostChainIds: const ['bastion-1'],
        tags: const ['office'],
      ),
      const CatalogHostChange(
        binding: CatalogBinding(
          catalogId: 'cat-tailscale',
          deviceId: 'node-win',
        ),
      ),
    );
    await vault.upsertHost(sshHost);

    final rdBackend = MemoryRustDeskBackend();
    final rdStore = RustDeskStore(rdBackend);
    // 准备三条 v2 记录：
    // 1) 指向现有 ssh-win-1 的条目
    // 2) sourceHostId == null 的纯独立远控条目
    // 3) sourceHostId 指向已删除主机的孤儿条目（带目录绑定）
    rdBackend.values['rustdesk.entries.v2'] = jsonEncode({
      'version': 2,
      'pending': null,
      'entries': [
        const RemoteEntry(
          id: 'ssh-win-1',
          label: '办公 Windows',
          sourceHostId: 'ssh-win-1',
        ).toJson(),
        const RemoteEntry(
          id: 'standalone-1',
          label: '家里台式机',
        ).toJson(),
        const RemoteEntry(
          id: 'orphan-1',
          label: '旧开发机',
          sourceHostId: 'deleted-ssh-id',
          sourceCatalogId: 'cat-tailscale',
          sourceDeviceId: 'node-orphan',
        ).toJson(),
      ],
      'records': [
        RustDeskLink(
          id: 'link-ssh',
          hostId: 'ssh-win-1',
          peer: RustDeskPeerId.parse('111222333'),
          createdAt: fixedNow,
        ).toJson(),
        RustDeskLink(
          id: 'link-standalone',
          hostId: 'standalone-1',
          peer: RustDeskPeerId.parse('444555666'),
          createdAt: fixedNow,
        ).toJson(),
        RustDeskLink(
          id: 'link-orphan',
          hostId: 'orphan-1',
          peer: RustDeskPeerId.parse('777888999'),
          createdAt: fixedNow,
        ).toJson(),
      ],
    });

    // 同时验证 UU 远程的设备本地秘密（anonymousDeviceId）绝不混入可同步的 HostProfile
    final uuBackend = MemoryRustDeskBackend();
    uuBackend.values['uuremote.bindings.v1'] = jsonEncode([
      UuBinding(
        id: 'uu-1',
        hostId: 'ssh-win-1',
        anonymousDeviceId: 'uu-device-bound-secret-token',
        createdAt: fixedNow,
      ).toJson(),
    ]);
    final uuStore = UuRemoteStore(uuBackend);
    await uuStore.local.initialize(() async => const []);

    final firstRun = await migrateRustDeskToHostEndpoints(
      rustDeskStore: rdStore,
      vaultController: vault,
      now: () => fixedNow,
    );
    expect(firstRun.attachedEndpoints, 1);
    expect(firstRun.promotedHosts, 2);
    expect(firstRun.skippedAlreadyMigrated, 0);

    final afterHosts = (await vault.ready()).hosts;
    expect(afterHosts, hasLength(3));

    // 1) 原 SSH 主机：路由链与地址一字未改，新增 ep_rustdesk
    final migratedSsh = afterHosts.singleWhere((h) => h.id == 'ssh-win-1');
    expect(migratedSsh.hostname, '100.64.0.10');
    expect(migratedSsh.hostChainIds, ['bastion-1']);
    expect(migratedSsh.protocol, HostProtocol.ssh);
    final sshEp = migratedSsh.endpoints['ep_rustdesk']!;
    expect(sshEp.tunnel, DesktopTunnelMode.direct);
    expect(
      (sshEp.protocol as RustDeskEndpointConfig).peerId,
      '111222333',
    );

    // 2) 独立远控主机：protocol 非 SSH（HostProtocol.unknown），带 remote-desktop 标签
    final promotedStandalone =
        afterHosts.singleWhere((h) => h.id == 'rd_standalone-1');
    expect(promotedStandalone.label, '家里台式机');
    expect(promotedStandalone.protocol, HostProtocol.unknown);
    expect(promotedStandalone.tags, contains('remote-desktop'));
    expect(
      (promotedStandalone.endpoints['ep_rustdesk']!.protocol
              as RustDeskEndpointConfig)
          .peerId,
      '444555666',
    );

    // 3) 孤儿条目：提升为主机并完整保留目录绑定
    final promotedOrphan = afterHosts.singleWhere((h) => h.id == 'rd_orphan-1');
    expect(
      CatalogBinding.of(promotedOrphan)?.catalogId,
      'cat-tailscale',
    );
    expect(
      CatalogBinding.of(promotedOrphan)?.deviceId,
      'node-orphan',
    );

    // 整份 Vault JSON 绝不含 UU 绑定秘密，且原 RustDeskStore 记录完好保留
    final vaultDump = jsonEncode([for (final h in afterHosts) h.toJson()]);
    expect(vaultDump, isNot(contains('uu-device-bound-secret-token')));
    expect((await rdStore.links()), hasLength(3));

    // 第二次执行完全幂等，0 写入
    final secondRun = await migrateRustDeskToHostEndpoints(
      rustDeskStore: rdStore,
      vaultController: vault,
      now: () => fixedNow,
    );
    expect(secondRun.changed, isFalse);
    expect(secondRun.skippedAlreadyMigrated, 3);
  });

  test('防复活与增量迁移：用户删除已迁移端点或主机后重启绝不复活，新加链接照常迁移', () async {
    final vault = await openEmptyVault();
    addTearDown(vault.dispose);

    final rdBackend = MemoryRustDeskBackend();
    rdBackend.values['rustdesk.links.v1'] = jsonEncode([
      RustDeskLink(
        id: 'link-1',
        hostId: 'entry-1',
        peer: RustDeskPeerId.parse('123456789'),
        createdAt: fixedNow,
      ).toJson(),
    ]);
    final rdStore = RustDeskStore(rdBackend);

    await migrateRustDeskToHostEndpoints(
      rustDeskStore: rdStore,
      vaultController: vault,
      now: () => fixedNow,
    );
    expect((await vault.ready()).hosts.map((h) => h.id), ['rd_entry-1']);

    // 用户手动删掉了迁移生成的主机
    await vault.deleteHost('rd_entry-1');
    expect((await vault.ready()).hosts, isEmpty);

    // 再次启动迁移：账本已记下 link-1，绝不复活用户已删的主机！
    final rerun = await migrateRustDeskToHostEndpoints(
      rustDeskStore: rdStore,
      vaultController: vault,
      now: () => fixedNow,
    );
    expect(rerun.changed, isFalse);
    expect((await vault.ready()).hosts, isEmpty);

    // 若旧入口又新增了一条 link-2，则只增量迁移 link-2，不复活 link-1
    await rdStore.local.saveEntry(
      const RemoteEntry(id: 'entry-2', label: '新加远控'),
    );
    await rdStore.saveLinks([
      ...(await rdStore.links()),
      RustDeskLink(
        id: 'link-2',
        hostId: 'entry-2',
        peer: RustDeskPeerId.parse('987654321'),
        createdAt: fixedNow,
      ),
    ]);
    final incremental = await migrateRustDeskToHostEndpoints(
      rustDeskStore: rdStore,
      vaultController: vault,
      now: () => fixedNow,
    );
    expect(incremental.promotedHosts, 1);
    expect(incremental.skippedAlreadyMigrated, 1);
    expect((await vault.ready()).hosts.map((h) => h.id), ['rd_entry-2']);
  });

  test('崩溃恢复幂等：Vault 已落盘但账本写入前崩溃，重试不产生重复主机或重复端点', () async {
    final vault = await openEmptyVault();
    addTearDown(vault.dispose);

    final backend = _FailLedgerBackend()..failLedgerWrite = true;
    backend.values['rustdesk.links.v1'] = jsonEncode([
      RustDeskLink(
        id: 'link-crash',
        hostId: 'entry-crash',
        peer: RustDeskPeerId.parse('555666777'),
        createdAt: fixedNow,
      ).toJson(),
    ]);
    final rdStore = RustDeskStore(backend);

    await expectLater(
      migrateRustDeskToHostEndpoints(
        rustDeskStore: rdStore,
        vaultController: vault,
        now: () => fixedNow,
      ),
      throwsStateError,
    );
    // Vault 已经写入了一次确定性 ID 主机 rd_entry-crash
    expect((await vault.ready()).hosts.map((h) => h.id), ['rd_entry-crash']);

    // 恢复正常后重试：识别已有 rd_entry-crash + 相同 peerId，不重复建主机，只补写账本
    backend.failLedgerWrite = false;
    final recovered = await migrateRustDeskToHostEndpoints(
      rustDeskStore: rdStore,
      vaultController: vault,
      now: () => fixedNow,
    );
    expect(recovered.promotedHosts, 0);
    expect(recovered.attachedEndpoints, 0);
    expect((await vault.ready()).hosts, hasLength(1));
    expect(
      backend.values[rustDeskEndpointMigrationLedgerKey],
      contains('link-crash'),
    );
  });
}
