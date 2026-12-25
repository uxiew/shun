// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/connection/tunnel_supervisor.dart';
import '../../application/plugins/plugin_registry.dart';
import '../../application/plugins/rustdesk.dart';
import '../../application/vault/vault_controller.dart';
import '../../domain/models/host.dart';
import '../../domain/vault/credential_identity.dart';
import '../../infrastructure/desktop/android_aidl_desktop_engine.dart';
import '../../infrastructure/plugins/rustdesk_external.dart';
import '../localization/localized_widgets.dart';
import '../ui/choice_segments.dart';
import '../ui/components.dart';
import '../ui/empty_state.dart';
import '../ui/form_gap.dart';
import '../ui/hint.dart';
import '../vault/connection_prompts.dart';
import 'remote_desktop_workspace_screen.dart';

/// 协议短徽标名（供主机卡片胶囊、端点列表与详情共用）。
String endpointProtocolBadge(EndpointProtocolConfig protocol) =>
    switch (protocol) {
      RdpEndpointConfig() => 'RDP',
      VncEndpointConfig() => 'VNC',
      ProxmoxVncEndpointConfig() => 'PVE',
      RustDeskEndpointConfig() => 'RustDesk',
    };

/// 端点目标与隧道模式一行摘要（不含任何敏感字段）。
String describeHostEndpointSummary(HostProfile host, HostEndpoint endpoint) {
  final target = switch (endpoint.protocol) {
    RdpEndpointConfig(:final port) => 'RDP :$port',
    VncEndpointConfig(:final port) => 'VNC :$port',
    ProxmoxVncEndpointConfig(:final node, :final guestKind, :final vmid) =>
      'PVE $node/${guestKind.wire}/$vmid',
    RustDeskEndpointConfig(:final peerId, :final directPort) =>
      directPort != null ? 'RustDesk :$directPort' : 'RustDesk ${peerId ?? ""}',
  };
  final tunnelText = switch (endpoint.tunnel) {
    DesktopTunnelMode.inheritRoute => localized('沿用路由'),
    DesktopTunnelMode.viaSelfSsh => localized('自身 SSH'),
    DesktopTunnelMode.direct => localized('直连'),
  };
  return '$target · $tunnelText';
}

/// 打开指定远控端点：
/// - `RDP` / `VNC` / `Proxmox VNC` 直接推入内嵌工作台 `RemoteDesktopWorkspaceScreen`；
/// - `RustDesk` 若开启 `preferEmbedded` 或设备已就绪 `shun.rustdesk.surface` 伴生插件且配置了直连，走内嵌工作台；
///   否则走外部客户端兼容拉起（支持公网 Peer ID，或经 `ManagedOneShotLoopback` 单次本地回环隧道直连内网 `21118`）。
Future<void> launchHostEndpoint(
  BuildContext context,
  WidgetRef ref, {
  required HostProfile host,
  required String endpointId,
  required HostEndpoint endpoint,
}) async {
  final protocol = endpoint.protocol;
  if (protocol is RustDeskEndpointConfig) {
    final companionReady = ref
            .read(pluginRegistryProvider.notifier)
            .readyEntry(AndroidAidlDesktopEngine.rustDeskSurfacePluginId) !=
        null;
    final useEmbedded = protocol.preferEmbedded ||
        (companionReady &&
            (protocol.directPort != null ||
                endpoint.tunnel != DesktopTunnelMode.direct));
    if (!useEmbedded) {
      await _launchExternalRustDesk(
        context,
        ref,
        host: host,
        endpoint: endpoint,
        config: protocol,
      );
      return;
    }
  }

  await pushShunPage<void>(
    context,
    (_) => RemoteDesktopWorkspaceScreen(
      host: host,
      endpointId: endpointId,
      endpoint: endpoint,
    ),
  );
}

Future<void> _launchExternalRustDesk(
  BuildContext context,
  WidgetRef ref, {
  required HostProfile host,
  required HostEndpoint endpoint,
  required RustDeskEndpointConfig config,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  await ref.read(rustDeskProvider.notifier).refreshApp();
  if (!context.mounted) return;
  final appStatus = ref.read(rustDeskProvider).app;
  if (appStatus is! RustDeskReady) {
    messenger.showSnackBar(
      const SnackBar(content: LText('手机上未就绪可用的 RustDesk 客户端')),
    );
    return;
  }

  // 模式 A：走宿主 SSH 隧道 + 单次连接即关监听（One-Shot Single-Accept `127.0.0.1:0`）
  if (endpoint.tunnel != DesktopTunnelMode.direct &&
      (config.directPort != null || host.hostname.trim().isNotEmpty)) {
    final targetEndpoint = config.directPort != null
        ? endpoint
        : HostEndpoint(
            label: endpoint.label,
            tunnel: endpoint.tunnel,
            remoteBindHost: endpoint.remoteBindHost,
            credential: endpoint.credential,
            resolution: endpoint.resolution,
            protocol: EndpointProtocolConfig.rustdesk(
              peerId: config.peerId,
              directPort: 21118,
              preferEmbedded: false,
            ),
          );
    ManagedOneShotLoopback? loopback;
    try {
      loopback = await ref.read(tunnelSupervisorProvider).openOneShotLoopback(
            host: host,
            endpoint: targetEndpoint,
            verifyHostKey: hostKeyVerifier(context),
            keyboardInteractive: keyboardInteractivePrompt(context),
          );
      final uri = rustDeskLoopbackConnectUri(loopback.port);
      await AndroidRustDeskPlatform().launch(
        uri,
        package: appStatus.client.package,
        signer: appStatus.signer,
      );
      if (context.mounted) {
        messenger.showSnackBar(
          const SnackBar(content: LText('已建立单次本地隧道并交给 RustDesk')),
        );
      }
    } catch (error) {
      await loopback?.close();
      if (context.mounted) {
        messenger.showSnackBar(SnackBar(content: Text('$error')));
      }
    }
    return;
  }

  // 模式 B：使用 Peer ID 调起外部 RustDesk（若主机配置了代理/跳板但端点选直连，先请用户明确确认）
  final rawPeer = config.peerId;
  if (rawPeer == null || rawPeer.isEmpty) {
    messenger.showSnackBar(
      const SnackBar(content: LText('该 RustDesk 端点未填写 ID 或直连端口')),
    );
    return;
  }
  final hasHostRoute = host.proxyProfileId != null ||
      host.proxyConfig != null ||
      host.hostChainIds.isNotEmpty;
  if (hasHostRoute) {
    final confirmed = await showShunDialog<bool>(
      context: context,
      builder: (dialogContext) => ShunAlertDialog(
        title: '外部 RustDesk 不走跳板或代理',
        content: const LText(
          '当前端点设为直连外部 RustDesk，将使用 RustDesk 自身的网络与中继服务；如需走本机 SSH 隧道，请将端点隧道改为「沿用主机路由」并配置直连端口（默认 21118）。',
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            label: '取消',
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          ShunButton(
            key: const ValueKey('endpoint-rd-direct-confirm'),
            label: '继续唤起',
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
  }

  try {
    final peer = RustDeskPeerId.parse(rawPeer);
    await AndroidRustDeskPlatform().launch(
      peer.connectUri,
      package: appStatus.client.package,
      signer: appStatus.signer,
    );
    if (context.mounted) {
      messenger.showSnackBar(
        const SnackBar(content: LText('已交给外部 RustDesk')),
      );
    }
  } catch (error) {
    if (context.mounted) {
      messenger.showSnackBar(SnackBar(content: Text('$error')));
    }
  }
}

/// 弹出某台主机的多端点管理与一键远控面板（直接落盘至 `VaultController`）。
Future<void> showHostEndpointsSheet(
  BuildContext context, {
  required String hostId,
}) =>
    showShunSheet<void>(
      context: context,
      expanded: true,
      title: '远程桌面端点',
      builder: (_) => HostEndpointsSheet(hostId: hostId),
    );

/// 主机多端点管理面板：支持查看、一键连接、新增、编辑与删除 `HostEndpoint`。
class HostEndpointsSheet extends ConsumerWidget {
  const HostEndpointsSheet({super.key, required this.hostId});

  final String hostId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final vault = ref.watch(vaultControllerProvider).data;
    final host = vault?.hosts.where((h) => h.id == hostId).firstOrNull;
    if (host == null) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: EmptyState(
          icon: Icons.dns_outlined,
          title: '主机不存在',
        ),
      );
    }

    final endpoints = host.endpoints.entries.toList(growable: false);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (endpoints.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: EmptyState(
                icon: Icons.desktop_windows_outlined,
                title: '还没有远程桌面端点',
                action: ShunButton(
                  key: const ValueKey('host-endpoints-empty-add'),
                  icon: Icons.add,
                  label: '添加端点',
                  onPressed: () => _addOrEditEndpoint(context, ref, host),
                ),
              ),
            )
          else ...[
            ShunSection(
              title: host.label,
              hint:
                  '同一台主机可挂载多个 RDP、VNC、Proxmox VE 控制台与 RustDesk 端点，默认复用主机的跳板机或代理路线，零本地明文监听端口。',
              children: [
                for (final entry in endpoints)
                  ShunListRow(
                    key: ValueKey('host-endpoint-row-${entry.key}'),
                    localizeTitle: false,
                    title: entry.value.label,
                    leading: Icon(_protocolIcon(entry.value.protocol)),
                    details: Text(
                      describeHostEndpointSummary(host, entry.value),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ShunBarButton(
                          key: ValueKey('host-endpoint-edit-${entry.key}'),
                          icon: Icons.edit_outlined,
                          tooltip: localizedOf(context, '编辑端点'),
                          onPressed: () => _addOrEditEndpoint(
                            context,
                            ref,
                            host,
                            existingId: entry.key,
                            existing: entry.value,
                          ),
                        ),
                        ShunBarButton(
                          key: ValueKey('host-endpoint-delete-${entry.key}'),
                          icon: Icons.delete_outline,
                          tooltip: localizedOf(context, '删除端点'),
                          onPressed: () => _confirmDeleteEndpoint(
                            context,
                            ref,
                            host,
                            entry.key,
                            entry.value,
                          ),
                        ),
                      ],
                    ),
                    onTap: () async {
                      Navigator.pop(context);
                      await launchHostEndpoint(
                        context,
                        ref,
                        host: host,
                        endpointId: entry.key,
                        endpoint: entry.value,
                      );
                    },
                  ),
              ],
            ),
            const SizedBox(height: 16),
            ShunButton(
              key: const ValueKey('host-endpoints-add'),
              kind: ShunButtonKind.tonal,
              icon: Icons.add,
              label: '添加端点',
              onPressed: () => _addOrEditEndpoint(context, ref, host),
            ),
          ],
        ],
      ),
    );
  }

  static IconData _protocolIcon(EndpointProtocolConfig protocol) =>
      switch (protocol) {
        RdpEndpointConfig() => Icons.desktop_windows_outlined,
        VncEndpointConfig() => Icons.connected_tv_outlined,
        ProxmoxVncEndpointConfig() => Icons.dns_outlined,
        RustDeskEndpointConfig() => Icons.screen_share_outlined,
      };

  Future<void> _addOrEditEndpoint(
    BuildContext context,
    WidgetRef ref,
    HostProfile host, {
    String? existingId,
    HostEndpoint? existing,
  }) async {
    final result = await showHostEndpointEditorSheet(
      context,
      takenIds: host.endpoints.keys.toSet(),
      existingId: existingId,
      existing: existing,
    );
    if (result == null || !context.mounted) return;
    await ref.read(vaultControllerProvider.notifier).updateHost(
          host.id,
          (current) => current.upsertEndpoint(result.id, result.endpoint),
        );
  }

  Future<void> _confirmDeleteEndpoint(
    BuildContext context,
    WidgetRef ref,
    HostProfile host,
    String endpointId,
    HostEndpoint endpoint,
  ) async {
    final confirmed = await showShunDialog<bool>(
      context: context,
      builder: (dialogContext) => ShunAlertDialog(
        destructive: true,
        title: '删除远程桌面端点？',
        content: Text('将移除端点“${endpoint.label}”（$endpointId）。'),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            label: '取消',
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          ShunButton(
            key: const ValueKey('host-endpoint-delete-confirm'),
            label: '删除',
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(vaultControllerProvider.notifier).updateHost(
          host.id,
          (current) => current.removeEndpoint(endpointId),
        );
  }
}

/// 弹出单个 `HostEndpoint` 新建/编辑表单弹层，返回 `(id, endpoint)`（零明文凭据，不直接写盘，方便 `HostEditor` 草稿与已存主机复用）。
Future<({String id, HostEndpoint endpoint})?> showHostEndpointEditorSheet(
  BuildContext context, {
  required Set<String> takenIds,
  String? existingId,
  HostEndpoint? existing,
}) =>
    showShunFormSheet<({String id, HostEndpoint endpoint})>(
      context: context,
      expanded: true,
      title: existing == null ? '新建桌面端点' : '编辑桌面端点',
      builder: (_) => HostEndpointEditorSheet(
        takenIds: takenIds,
        existingId: existingId,
        existing: existing,
      ),
    );

enum _EndpointProtocolTab { rdp, vnc, proxmox, rustdesk }

enum _ResolutionChoice { dynamicFit, fhd1080p, hd720p, wxga }

class HostEndpointEditorSheet extends ConsumerStatefulWidget {
  const HostEndpointEditorSheet({
    super.key,
    required this.takenIds,
    this.existingId,
    this.existing,
  });

  final Set<String> takenIds;
  final String? existingId;
  final HostEndpoint? existing;

  @override
  ConsumerState<HostEndpointEditorSheet> createState() =>
      _HostEndpointEditorSheetState();
}

class _HostEndpointEditorSheetState
    extends ConsumerState<HostEndpointEditorSheet> {
  final _formKey = GlobalKey<FormState>();
  var _triedSave = false;

  late _EndpointProtocolTab _tab;
  late final TextEditingController _label;
  late final TextEditingController _port;
  late final TextEditingController _domain;
  late final TextEditingController _usernameOverride;
  late final TextEditingController _remoteBindHost;
  late final TextEditingController _pveNode;
  late final TextEditingController _pveVmid;
  late final TextEditingController _rdPeerId;
  late final TextEditingController _rdDirectPort;

  late DesktopTunnelMode _tunnel;
  late EndpointCredentialMode _credMode;
  String? _directCredentialId;
  late _ResolutionChoice _resChoice;

  bool _nlaRequired = true;
  bool _clipboardSharing = false;
  bool _audioPlayback = true;
  bool _viewOnly = false;
  VncColorDepth _vncDepth = VncColorDepth.trueColor24;
  ProxmoxGuestKind _pveGuestKind = ProxmoxGuestKind.qemu;
  bool _rdPreferEmbedded = false;

  @override
  void initState() {
    super.initState();
    final ep = widget.existing;
    final proto = ep?.protocol;

    _tab = switch (proto) {
      VncEndpointConfig() => _EndpointProtocolTab.vnc,
      ProxmoxVncEndpointConfig() => _EndpointProtocolTab.proxmox,
      RustDeskEndpointConfig() => _EndpointProtocolTab.rustdesk,
      _ => _EndpointProtocolTab.rdp,
    };

    _label = TextEditingController(text: ep?.label ?? 'RDP');
    _port = TextEditingController(
      text: switch (proto) {
        RdpEndpointConfig(:final port) => '$port',
        VncEndpointConfig(:final port) => '$port',
        ProxmoxVncEndpointConfig(:final apiPort) => '$apiPort',
        _ => '3389',
      },
    );
    _domain = TextEditingController(
      text: proto is RdpEndpointConfig ? (proto.domain ?? '') : '',
    );
    _usernameOverride = TextEditingController(
      text: proto?.usernameOverride ?? '',
    );
    _remoteBindHost = TextEditingController(
      text: ep?.remoteBindHost ?? '',
    );
    _pveNode = TextEditingController(
      text: proto is ProxmoxVncEndpointConfig ? proto.node : 'pve',
    );
    _pveVmid = TextEditingController(
      text: proto is ProxmoxVncEndpointConfig ? '${proto.vmid}' : '100',
    );
    _rdPeerId = TextEditingController(
      text: proto is RustDeskEndpointConfig ? (proto.peerId ?? '') : '',
    );
    _rdDirectPort = TextEditingController(
      text: proto is RustDeskEndpointConfig && proto.directPort != null
          ? '${proto.directPort}'
          : '21118',
    );

    _tunnel = ep?.tunnel ?? DesktopTunnelMode.inheritRoute;
    _credMode = ep?.credential.mode ?? EndpointCredentialMode.inheritHost;
    _directCredentialId = ep?.credential.refId;

    _resChoice = switch (ep?.resolution) {
      FixedResolution(width: 1920, height: 1080) => _ResolutionChoice.fhd1080p,
      FixedResolution(width: 1280, height: 720) => _ResolutionChoice.hd720p,
      FixedResolution() => _ResolutionChoice.wxga,
      _ => _ResolutionChoice.dynamicFit,
    };

    if (proto is RdpEndpointConfig) {
      _nlaRequired = proto.nlaRequired;
      _clipboardSharing = proto.clipboardSharing;
      _audioPlayback = proto.audioPlayback;
    } else if (proto is VncEndpointConfig) {
      _viewOnly = proto.viewOnly;
      _clipboardSharing = proto.clipboardSharing;
      _vncDepth = proto.colorDepth;
    } else if (proto is ProxmoxVncEndpointConfig) {
      _pveGuestKind = proto.guestKind;
      _viewOnly = proto.viewOnly;
    } else if (proto is RustDeskEndpointConfig) {
      _rdPreferEmbedded = proto.preferEmbedded;
    }
  }

  @override
  void dispose() {
    for (final c in [
      _label,
      _port,
      _domain,
      _usernameOverride,
      _remoteBindHost,
      _pveNode,
      _pveVmid,
      _rdPeerId,
      _rdDirectPort,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _switchProtocol(_EndpointProtocolTab next) {
    if (_tab == next) return;
    setState(() {
      final prevDefaultLabel = _defaultLabelFor(_tab);
      _tab = next;
      if (_label.text.trim().isEmpty ||
          _label.text.trim() == prevDefaultLabel) {
        _label.text = _defaultLabelFor(next);
      }
      _port.text = switch (next) {
        _EndpointProtocolTab.rdp => '3389',
        _EndpointProtocolTab.vnc => '5900',
        _EndpointProtocolTab.proxmox => '8006',
        _EndpointProtocolTab.rustdesk => '21118',
      };
    });
  }

  static String _defaultLabelFor(_EndpointProtocolTab tab) => switch (tab) {
        _EndpointProtocolTab.rdp => 'RDP',
        _EndpointProtocolTab.vnc => 'VNC',
        _EndpointProtocolTab.proxmox => 'Proxmox VNC',
        _EndpointProtocolTab.rustdesk => 'RustDesk',
      };

  String _allocateEndpointId() {
    if (widget.existingId != null) return widget.existingId!;
    final base = switch (_tab) {
      _EndpointProtocolTab.rdp => 'ep_rdp',
      _EndpointProtocolTab.vnc => 'ep_vnc',
      _EndpointProtocolTab.proxmox => 'ep_pve_vnc',
      _EndpointProtocolTab.rustdesk => 'ep_rustdesk',
    };
    if (!widget.takenIds.contains(base)) return base;
    var i = 2;
    while (widget.takenIds.contains('${base}_$i')) {
      i++;
    }
    return '${base}_$i';
  }

  String? _validateRequired(String? v) =>
      (v == null || v.trim().isEmpty) ? '必填' : null;

  String? _validatePort(String? v) {
    final parsed = int.tryParse((v ?? '').trim());
    if (parsed == null || parsed < 1 || parsed > 65535) {
      return '端口需在 1–65535';
    }
    return null;
  }

  String? _validatePositiveInt(String? v) {
    final parsed = int.tryParse((v ?? '').trim());
    if (parsed == null || parsed < 1) {
      return '需为正整数';
    }
    return null;
  }

  void _save() {
    if (!(_formKey.currentState?.validate() ?? false)) {
      setState(() => _triedSave = true);
      return;
    }

    final messenger = ScaffoldMessenger.of(context);
    try {
      final cred = switch (_credMode) {
        EndpointCredentialMode.inheritHost =>
          const EndpointCredentialBinding.inheritHost(),
        EndpointCredentialMode.prompt =>
          const EndpointCredentialBinding.prompt(),
        EndpointCredentialMode.direct => EndpointCredentialBinding.direct(
            _directCredentialId ?? '',
          ),
        EndpointCredentialMode.alias => EndpointCredentialBinding.alias(
            _directCredentialId ?? '',
          ),
      };

      final resolution = switch (_resChoice) {
        _ResolutionChoice.dynamicFit =>
          const DesktopResolutionPolicy.dynamicFit(),
        _ResolutionChoice.fhd1080p => DesktopResolutionPolicy.fixed(
            width: 1920,
            height: 1080,
          ),
        _ResolutionChoice.hd720p => DesktopResolutionPolicy.fixed(
            width: 1280,
            height: 720,
          ),
        _ResolutionChoice.wxga => DesktopResolutionPolicy.fixed(
            width: 1366,
            height: 768,
          ),
      };

      final userOverride = _usernameOverride.text.trim().isEmpty
          ? null
          : _usernameOverride.text.trim();
      final domainText =
          _domain.text.trim().isEmpty ? null : _domain.text.trim();

      final EndpointProtocolConfig protocol = switch (_tab) {
        _EndpointProtocolTab.rdp => EndpointProtocolConfig.rdp(
            port: int.parse(_port.text.trim()),
            domain: domainText,
            usernameOverride: userOverride,
            nlaRequired: _nlaRequired,
            clipboardSharing: _clipboardSharing,
            audioPlayback: _audioPlayback,
          ),
        _EndpointProtocolTab.vnc => EndpointProtocolConfig.vnc(
            port: int.parse(_port.text.trim()),
            usernameOverride: userOverride,
            viewOnly: _viewOnly,
            clipboardSharing: _clipboardSharing,
            colorDepth: _vncDepth,
          ),
        _EndpointProtocolTab.proxmox => EndpointProtocolConfig.proxmoxVnc(
            apiPort: int.parse(_port.text.trim()),
            node: _pveNode.text.trim(),
            guestKind: _pveGuestKind,
            vmid: int.parse(_pveVmid.text.trim()),
            viewOnly: _viewOnly,
          ),
        _EndpointProtocolTab.rustdesk => EndpointProtocolConfig.rustdesk(
            peerId:
                _rdPeerId.text.trim().isEmpty ? null : _rdPeerId.text.trim(),
            directPort: _rdDirectPort.text.trim().isEmpty
                ? null
                : int.parse(_rdDirectPort.text.trim()),
            preferEmbedded: _rdPreferEmbedded,
          ),
      };

      final bindHost = _tunnel == DesktopTunnelMode.viaSelfSsh &&
              _remoteBindHost.text.trim().isNotEmpty
          ? _remoteBindHost.text.trim()
          : null;

      final endpoint = HostEndpoint(
        label: _label.text.trim(),
        tunnel: _tunnel,
        remoteBindHost: bindHost,
        credential: cred,
        resolution: resolution,
        protocol: protocol,
      );
      final id = _allocateEndpointId();
      Navigator.pop(context, (id: id, endpoint: endpoint));
    } on Object catch (error) {
      setState(() => _triedSave = true);
      messenger.showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final vault = ref.watch(vaultControllerProvider).data;
    final identities =
        vault == null ? const <IdentityProfile>[] : vaultIdentities(vault);

    return Form(
      key: _formKey,
      autovalidateMode: _triedSave
          ? AutovalidateMode.always
          : AutovalidateMode.onUserInteraction,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: ChoiceSegments<_EndpointProtocolTab>(
                    key: const ValueKey('endpoint-protocol-segments'),
                    selected: _tab,
                    onTap: _switchProtocol,
                    segments: const [
                      ChoiceSegment(
                        _EndpointProtocolTab.rdp,
                        'RDP',
                        key: ValueKey('endpoint-tab-rdp'),
                      ),
                      ChoiceSegment(
                        _EndpointProtocolTab.vnc,
                        'VNC',
                        key: ValueKey('endpoint-tab-vnc'),
                      ),
                      ChoiceSegment(
                        _EndpointProtocolTab.proxmox,
                        'PVE',
                        key: ValueKey('endpoint-tab-proxmox'),
                      ),
                      ChoiceSegment(
                        _EndpointProtocolTab.rustdesk,
                        'RustDesk',
                        key: ValueKey('endpoint-tab-rustdesk'),
                      ),
                    ],
                  ),
                ),
                const HintButton(
                  title: '协议与许可证边界',
                  message:
                      'RDP、VNC 与 Proxmox VE 控制台由内置纯 Rust 引擎直接承载；RustDesk 支持外部客户端或独立伴生插件 APK 隔离承载。端点配置仅保存引用，不含明文密码。',
                ),
              ],
            ),
            const FormGap(),
            ShunTextFormField(
              key: const ValueKey('endpoint-label-field'),
              controller: _label,
              label: '端点名称',
              validator: _validateRequired,
            ),
            if (_tab == _EndpointProtocolTab.rdp) ...[
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-port-field'),
                controller: _port,
                keyboardType: TextInputType.number,
                label: 'RDP 端口',
                validator: _validatePort,
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-username-field'),
                controller: _usernameOverride,
                label: '覆盖用户名（可选）',
                hintText: '留空复用主机用户',
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-domain-field'),
                controller: _domain,
                label: 'Windows 域（可选）',
              ),
            ] else if (_tab == _EndpointProtocolTab.vnc) ...[
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-port-field'),
                controller: _port,
                keyboardType: TextInputType.number,
                label: 'VNC 端口',
                validator: _validatePort,
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-username-field'),
                controller: _usernameOverride,
                label: '覆盖用户名（可选）',
              ),
            ] else if (_tab == _EndpointProtocolTab.proxmox) ...[
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-port-field'),
                controller: _port,
                keyboardType: TextInputType.number,
                label: 'Proxmox API 端口',
                validator: _validatePort,
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-pve-node-field'),
                controller: _pveNode,
                label: '节点名（Node）',
                validator: _validateRequired,
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-pve-vmid-field'),
                controller: _pveVmid,
                keyboardType: TextInputType.number,
                label: '虚拟机 ID（VMID）',
                validator: _validatePositiveInt,
              ),
            ] else ...[
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-rd-port-field'),
                controller: _rdDirectPort,
                keyboardType: TextInputType.number,
                label: '隧道直连端口（可选）',
                hintText: '21118',
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? null : _validatePort(v),
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-rd-peer-field'),
                controller: _rdPeerId,
                label: 'RustDesk ID（可选）',
                hintText: '中继模式必填',
              ),
            ],
            if (_tunnel == DesktopTunnelMode.viaSelfSsh) ...[
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('endpoint-bind-host-field'),
                controller: _remoteBindHost,
                label: '远端回环地址',
                hintText: '127.0.0.1',
              ),
            ],
            ShunSection(
              title: '隧道与凭据',
              hint:
                  '「沿用主机路由」适用于目标机未开 sshd、由跳板机或代理直拨目标端口；「经自身 SSH」先登录目标机 sshd 再转发回环端口；失败绝不降级直连。',
              children: [
                ShunOptionsRow<DesktopTunnelMode>(
                  key: const ValueKey('endpoint-tunnel-mode'),
                  title: '隧道路由',
                  value: _tunnel,
                  options: const [
                    (DesktopTunnelMode.inheritRoute, '沿用主机路由'),
                    (DesktopTunnelMode.viaSelfSsh, '经自身 SSH'),
                    (DesktopTunnelMode.direct, '直连'),
                  ],
                  onChanged: (next) => setState(() => _tunnel = next),
                ),
                ShunOptionsRow<EndpointCredentialMode>(
                  key: const ValueKey('endpoint-credential-mode'),
                  title: '凭据来源',
                  value: _credMode,
                  options: [
                    (EndpointCredentialMode.inheritHost, '复用主机凭据'),
                    if (identities.isNotEmpty)
                      (EndpointCredentialMode.direct, '指定凭据条目'),
                    (EndpointCredentialMode.prompt, '每次连接询问'),
                  ],
                  onChanged: (next) => setState(() {
                    _credMode = next;
                    if (next == EndpointCredentialMode.direct &&
                        _directCredentialId == null &&
                        identities.isNotEmpty) {
                      _directCredentialId = identities.first.id;
                    }
                  }),
                ),
                if (_credMode == EndpointCredentialMode.direct &&
                    identities.isNotEmpty)
                  ShunOptionsRow<String>(
                    key: const ValueKey('endpoint-credential-picker'),
                    title: '选择凭据',
                    value: _directCredentialId,
                    dataLabels: true,
                    options: [
                      for (final id in identities) (id.id, id.label),
                    ],
                    onChanged: (next) =>
                        setState(() => _directCredentialId = next),
                  ),
                ShunOptionsRow<_ResolutionChoice>(
                  key: const ValueKey('endpoint-resolution-mode'),
                  title: '画面分辨率',
                  value: _resChoice,
                  options: const [
                    (_ResolutionChoice.dynamicFit, '自适应视口'),
                    (_ResolutionChoice.fhd1080p, '1920 × 1080'),
                    (_ResolutionChoice.wxga, '1366 × 768'),
                    (_ResolutionChoice.hd720p, '1280 × 720'),
                  ],
                  onChanged: (next) => setState(() => _resChoice = next),
                ),
              ],
            ),
            ShunSection(
              title: '协议选项',
              children: [
                if (_tab == _EndpointProtocolTab.rdp) ...[
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-rdp-nla'),
                    title: '强制 NLA 认证',
                    hint: '开启后若服务器企图降级至旧版无 NLA 的 RDP 握手将立即阻断连接。',
                    value: _nlaRequired,
                    onChanged: (v) => setState(() => _nlaRequired = v),
                  ),
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-clipboard-switch'),
                    title: '允许剪贴板收发',
                    hint: '默认关闭；开启后也仅在你点击工具栏「剪贴板」时传输文本，绝不后台静默读取。',
                    value: _clipboardSharing,
                    onChanged: (v) => setState(() => _clipboardSharing = v),
                  ),
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-rdp-audio'),
                    title: '远端音频播放',
                    value: _audioPlayback,
                    onChanged: (v) => setState(() => _audioPlayback = v),
                  ),
                ] else if (_tab == _EndpointProtocolTab.vnc) ...[
                  ShunOptionsRow<VncColorDepth>(
                    key: const ValueKey('endpoint-vnc-depth'),
                    title: '色彩深度',
                    value: _vncDepth,
                    options: const [
                      (VncColorDepth.trueColor24, '24 位真彩'),
                      (VncColorDepth.highColor16, '16 位增强色'),
                      (VncColorDepth.lowColor8, '8 位省流'),
                    ],
                    onChanged: (v) => setState(() => _vncDepth = v),
                  ),
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-view-only'),
                    title: '仅观看模式',
                    value: _viewOnly,
                    onChanged: (v) => setState(() => _viewOnly = v),
                  ),
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-clipboard-switch'),
                    title: '允许剪贴板收发',
                    value: _clipboardSharing,
                    onChanged: (v) => setState(() => _clipboardSharing = v),
                  ),
                ] else if (_tab == _EndpointProtocolTab.proxmox) ...[
                  ShunOptionsRow<ProxmoxGuestKind>(
                    key: const ValueKey('endpoint-pve-kind'),
                    title: '实例类型',
                    value: _pveGuestKind,
                    options: const [
                      (ProxmoxGuestKind.qemu, 'QEMU 虚拟机'),
                      (ProxmoxGuestKind.lxc, 'LXC 容器'),
                    ],
                    onChanged: (v) => setState(() => _pveGuestKind = v),
                  ),
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-view-only'),
                    title: '仅观看模式',
                    value: _viewOnly,
                    onChanged: (v) => setState(() => _viewOnly = v),
                  ),
                ] else ...[
                  ShunSwitchRow(
                    key: const ValueKey('endpoint-rd-embedded'),
                    title: '优先内嵌伴生插件',
                    hint: '需安装并批准独立发布的 shun.rustdesk.surface 伴生插件包。',
                    value: _rdPreferEmbedded,
                    onChanged: (v) => setState(() => _rdPreferEmbedded = v),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                ShunButton(
                  key: const ValueKey('endpoint-editor-cancel'),
                  kind: ShunButtonKind.text,
                  label: '取消',
                  onPressed: () => Navigator.pop(context),
                ),
                const SizedBox(width: 8),
                ShunButton(
                  key: const ValueKey('endpoint-editor-save'),
                  label: '保存端点',
                  onPressed: _save,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
