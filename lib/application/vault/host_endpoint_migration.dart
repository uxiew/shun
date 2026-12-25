import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/host.dart';
import '../../domain/vault/remote_entry.dart';
import '../plugins/external_remote.dart';
import '../plugins/rustdesk.dart';
import '../tailscale/tailscale_catalog_refresh.dart';
import 'vault_controller.dart';

/// Storage key in `shun_rustdesk` recording which `RustDeskLink.id`s have already
/// been migrated into [HostProfile.endpoints] (ADR-16 §3.3).
///
/// Recording individual link IDs instead of a single boolean ensures:
/// 1. Deleted endpoints or hosts are NEVER resurrected on subsequent launches.
/// 2. Newly created legacy links (before UI switch-over in RDESK-4) still migrate.
/// 3. Crash recovery between Vault save and ledger write is 100% idempotent.
const rustDeskEndpointMigrationLedgerKey = 'rustdesk.endpoint_migration.v1';

/// Prefix for standalone `HostProfile` IDs promoted from independent/orphaned
/// [RemoteEntry] rows so crashes before ledger commit remain deterministic.
const promotedRemoteHostIdPrefix = 'rd_';

class HostEndpointMigrationResult {
  const HostEndpointMigrationResult({
    required this.attachedEndpoints,
    required this.promotedHosts,
    required this.skippedAlreadyMigrated,
  });

  final int attachedEndpoints;
  final int promotedHosts;
  final int skippedAlreadyMigrated;

  bool get changed => attachedEndpoints > 0 || promotedHosts > 0;
}

/// Non-destructively migrates `RustDeskStore` links into [HostProfile.endpoints].
///
/// Security boundary:
/// - `RustDeskLink` holds only a non-secret `RustDeskPeerId`, safe for Vault sync.
/// - `UuRemoteStore` (`UuBinding.anonymousDeviceId`) is an account/device-bound
///   opaque token (`docs/17`) and intentionally stays in device-local encrypted
///   storage rather than being copied into synced [HostProfile.data].
/// - Original `RustDeskStore` records remain untouched as a read-only recovery copy.
Future<HostEndpointMigrationResult> migrateRustDeskToHostEndpoints({
  required RustDeskStore rustDeskStore,
  required VaultController vaultController,
  DateTime Function()? now,
}) async {
  final clock = now ?? DateTime.now;
  final initialVault = await vaultController.ready();
  await rustDeskStore.local.initialize(
    () async => [
      for (final h in initialVault.hosts) RemoteControlHost.of(h),
    ],
  );

  final links = await rustDeskStore.links();
  if (links.isEmpty) {
    return const HostEndpointMigrationResult(
      attachedEndpoints: 0,
      promotedHosts: 0,
      skippedAlreadyMigrated: 0,
    );
  }

  final migratedIds = await _readMigratedLedger(rustDeskStore.backend);
  final pendingLinks = [
    for (final link in links)
      if (!migratedIds.contains(link.id)) link,
  ];
  final alreadyMigratedCount = links.length - pendingLinks.length;
  if (pendingLinks.isEmpty) {
    return HostEndpointMigrationResult(
      attachedEndpoints: 0,
      promotedHosts: 0,
      skippedAlreadyMigrated: alreadyMigratedCount,
    );
  }

  final entriesById = {
    for (final entry in rustDeskStore.local.entries) entry.id: entry,
  };

  var attached = 0;
  var promoted = 0;
  final newlyProcessedIds = <String>{};

  await vaultController.applyHostsMigration((currentVault) {
    attached = 0;
    promoted = 0;
    newlyProcessedIds.clear();

    final nextHosts = [...currentVault.hosts];
    final hostIndexById = <String, int>{
      for (final (idx, host) in nextHosts.indexed) host.id: idx,
    };
    final timestampMs = clock().millisecondsSinceEpoch;
    var mutated = false;

    for (final link in pendingLinks) {
      final entry = entriesById[link.hostId];
      if (entry == null) continue;
      newlyProcessedIds.add(link.id);

      final endpoint = HostEndpoint(
        label: 'RustDesk',
        tunnel: DesktopTunnelMode.direct,
        credential: const EndpointCredentialBinding.prompt(),
        resolution: const DesktopResolutionPolicy.dynamicFit(),
        protocol: EndpointProtocolConfig.rustdesk(
          peerId: link.peer.value,
          preferEmbedded: false,
        ),
      );

      final targetIdx = entry.sourceHostId == null
          ? null
          : hostIndexById[entry.sourceHostId!];
      if (targetIdx != null) {
        final targetHost = nextHosts[targetIdx];
        if (_hasRustDeskPeer(targetHost, link.peer.value)) {
          continue;
        }
        final epId = _allocateRustDeskEndpointId(targetHost, link.id);
        final updated = targetHost.upsertEndpoint(epId, endpoint);
        nextHosts[targetIdx] = HostProfile({
          ...updated.data,
          'updatedAt': timestampMs,
        });
        attached += 1;
        mutated = true;
      } else {
        final promotedId = '$promotedRemoteHostIdPrefix${entry.id}';
        final existingPromotedIdx = hostIndexById[promotedId];
        if (existingPromotedIdx != null) {
          final existingHost = nextHosts[existingPromotedIdx];
          if (!_hasRustDeskPeer(existingHost, link.peer.value)) {
            final epId = _allocateRustDeskEndpointId(existingHost, link.id);
            final updated = existingHost.upsertEndpoint(epId, endpoint);
            nextHosts[existingPromotedIdx] = HostProfile({
              ...updated.data,
              'updatedAt': timestampMs,
            });
            attached += 1;
            mutated = true;
          }
          continue;
        }
        final promotedHost = _buildPromotedHost(
          promotedId: promotedId,
          entry: entry,
          endpoint: endpoint,
          timestampMs: timestampMs,
        );
        hostIndexById[promotedId] = nextHosts.length;
        nextHosts.add(promotedHost);
        promoted += 1;
        mutated = true;
      }
    }

    return mutated ? nextHosts : null;
  });

  if (newlyProcessedIds.isNotEmpty) {
    await _writeMigratedLedger(
      rustDeskStore.backend,
      {...migratedIds, ...newlyProcessedIds},
    );
  }

  return HostEndpointMigrationResult(
    attachedEndpoints: attached,
    promotedHosts: promoted,
    skippedAlreadyMigrated: alreadyMigratedCount,
  );
}

final hostEndpointMigrationProvider =
    FutureProvider<HostEndpointMigrationResult>((ref) async {
  return migrateRustDeskToHostEndpoints(
    rustDeskStore: ref.watch(rustDeskStoreProvider),
    vaultController: ref.watch(vaultControllerProvider.notifier),
  );
});

bool _hasRustDeskPeer(HostProfile host, String peerId) {
  for (final ep in host.endpoints.values) {
    final protocol = ep.protocol;
    if (protocol is RustDeskEndpointConfig && protocol.peerId == peerId) {
      return true;
    }
  }
  return false;
}

String _allocateRustDeskEndpointId(HostProfile host, String linkId) {
  final raw = host.data[hostEndpointsKey];
  final taken =
      raw is Map ? raw.keys.map((k) => k.toString()).toSet() : <String>{};
  if (!taken.contains('ep_rustdesk')) return 'ep_rustdesk';
  final sanitized = linkId
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9_]'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^_|_$'), '');
  final suffix = sanitized.isEmpty
      ? 'alt'
      : (sanitized.length > 16 ? sanitized.substring(0, 16) : sanitized);
  final candidate = 'ep_rd_$suffix';
  if (!taken.contains(candidate)) return candidate;
  var i = 2;
  while (taken.contains('ep_rd_${i}_$suffix')) {
    i += 1;
  }
  return 'ep_rd_${i}_$suffix';
}

HostProfile _buildPromotedHost({
  required String promotedId,
  required RemoteEntry entry,
  required HostEndpoint endpoint,
  required int timestampMs,
}) {
  final base = HostProfile({
    'id': promotedId,
    'label': entry.label,
    'hostname': '',
    'username': '',
    'port': 22,
    // Non-SSH protocol string keeps HostProfile.protocol == HostProtocol.unknown
    // so tapping the host never attempts an SSH dial to an empty hostname.
    'protocol': 'remote-desktop',
    'tags': const ['remote-desktop'],
    'os': 'linux',
    'createdAt': timestampMs,
    'updatedAt': timestampMs,
    'authMethod': 'auto',
    'savePassword': false,
  }).upsertEndpoint('ep_rustdesk', endpoint);

  if (entry.sourceCatalogId != null && entry.sourceDeviceId != null) {
    return applyCatalogChange(
      base,
      CatalogHostChange(
        binding: CatalogBinding(
          catalogId: entry.sourceCatalogId!,
          deviceId: entry.sourceDeviceId!,
        ),
      ),
    );
  }
  return base;
}

Future<Set<String>> _readMigratedLedger(ProviderSecretBackend backend) async {
  final raw = await backend.read(rustDeskEndpointMigrationLedgerKey);
  if (raw == null) return const {};
  final decoded = jsonDecode(raw);
  if (decoded is! Map ||
      decoded['version'] != 1 ||
      decoded['migratedLinkIds'] is! List) {
    throw const FormatException('Corrupt rustdesk endpoint migration ledger');
  }
  final ids = <String>{};
  for (final item in decoded['migratedLinkIds'] as List) {
    if (item is! String || item.isEmpty) {
      throw const FormatException('Invalid link id in migration ledger');
    }
    ids.add(item);
  }
  return ids;
}

Future<void> _writeMigratedLedger(
  ProviderSecretBackend backend,
  Set<String> ids,
) async {
  final sorted = ids.toList()..sort();
  final encoded = jsonEncode({
    'version': 1,
    'migratedLinkIds': sorted,
  });
  await backend.write(rustDeskEndpointMigrationLedgerKey, encoded);
  final readBack = await backend.read(rustDeskEndpointMigrationLedgerKey);
  if (readBack != encoded) {
    throw StateError('Failed to verify endpoint migration ledger write');
  }
}
