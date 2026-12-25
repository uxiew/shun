import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../../application/connection/port_forward_controller.dart';
import '../../application/connection/session_controller.dart';
import '../../application/vault/vault_controller.dart';
import '../../domain/connection/connection_route.dart';
import '../../domain/models/host.dart';
import '../../domain/vault/host_identity.dart';
import '../../domain/vault/vault_secrets.dart';
import '../../domain/vault/host_summary.dart';
import '../../domain/web/intranet_service_bookmark.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/storage/service_bookmark_store.dart';
import '../../infrastructure/web/tunneled_intranet_client.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../ui/empty_state.dart';
import '../ui/form_gap.dart';
import 'intranet_inspector_screen.dart';

Future<void> showHostServicesSheet(
  BuildContext context, {
  required HostProfile host,
  ActiveTerminalSession? session,
  Future<ActiveTerminalSession?> Function(HostProfile host)? onConnectSession,
  TunneledIntranetClient Function(ServiceBookmarkStore store)?
      inspectorClientBuilder,
}) =>
    showShunSheet<void>(
      context: context,
      expanded: true,
      builder: (_) => HostServicesSheet(
        host: host,
        session: session,
        onConnectSession: onConnectSession,
        inspectorClientBuilder: inspectorClientBuilder,
      ),
    );

/// 主机服务书签面板（R52）：
/// - 书签仅保存在本机安全存储，不进入导出或云同步；
/// - 打开面板不自动绑定任何本地端口；
/// - 「受控内网检视」走当前 SSH 隧道（零 TCP 监听端口）；
/// - 「外部浏览器」先如实说明无法继承 App 内路由，仅在用户显式确认后才开启本机 `127.0.0.1` 回环转发并说明同机访问边界。
class HostServicesSheet extends ConsumerStatefulWidget {
  const HostServicesSheet({
    super.key,
    required this.host,
    this.session,
    this.onConnectSession,
    this.inspectorClientBuilder,
  });

  final HostProfile host;
  final ActiveTerminalSession? session;
  final Future<ActiveTerminalSession?> Function(HostProfile host)?
      onConnectSession;
  final TunneledIntranetClient Function(ServiceBookmarkStore store)?
      inspectorClientBuilder;

  @override
  ConsumerState<HostServicesSheet> createState() => _HostServicesSheetState();
}

class _HostServicesSheetState extends ConsumerState<HostServicesSheet> {
  static const _uuid = Uuid();
  List<HostServiceBookmark> _bookmarks = const [];
  bool _loading = true;
  String? _loadError;

  String get _hostId => sourceHostIdOf(widget.host);

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final list =
          await ref.read(serviceBookmarkStoreProvider).listForHost(_hostId);
      if (!mounted) return;
      setState(() {
        _bookmarks = list;
        _loading = false;
      });
    } on Object catch (err) {
      if (!mounted) return;
      setState(() {
        _loadError = '$err';
        _loading = false;
      });
    }
  }

  ActiveTerminalSession? _activeSshSession() {
    final explicit = widget.session;
    if (explicit != null && explicit.connected && explicit.isSsh) {
      return explicit;
    }
    final sessions = ref.watch(sessionControllerProvider).sessions;
    for (final s in sessions) {
      if (s.connected && s.isSsh && sourceHostIdOf(s.host) == _hostId) {
        return s;
      }
    }
    return null;
  }

  RoutePlan? _resolveRoutePlan() {
    final vault = ref.read(vaultControllerProvider).data;
    if (vault == null) return null;
    final currentHost = vault.hosts.firstWhere(
      (h) => h.id == _hostId,
      orElse: () => widget.host,
    );
    return hostRouteStatus(
      currentHost,
      hosts: vault.hosts,
      proxyProfiles: vault.proxyProfiles,
      keys: vault.keys,
      identities: vaultIdentityMaps(vault),
    ).plan;
  }

  Future<ActiveTerminalSession?> _ensureSshSession() async {
    final existing = _activeSshSession();
    if (existing != null) return existing;
    final connectFn = widget.onConnectSession;
    if (connectFn == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: LText('请先连接这台 SSH 主机')),
        );
      }
      return null;
    }
    final connected = await connectFn(widget.host);
    if (!mounted || connected == null) return null;
    if (!connected.connected || !connected.isSsh) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: LText('这台主机的 SSH 标签刚刚断开了，先重新连接。')),
      );
      return null;
    }
    return connected;
  }

  Future<void> _openInspector(HostServiceBookmark bookmark) async {
    ActiveTerminalSession? session;
    if (widget.inspectorClientBuilder == null) {
      session = await _ensureSshSession();
      if (!mounted || session == null) return;
    }
    await pushShunPage<void>(
      context,
      (_) => IntranetInspectorScreen(
        host: widget.host,
        initialUrl: bookmark.url,
        bookmarkLabel: bookmark.label,
        session: session,
        clientBuilder: widget.inspectorClientBuilder,
      ),
    );
  }

  ActivePortForward? _runningForwardFor(
    HostServiceBookmark bookmark,
    ActiveTerminalSession? session,
    List<ActivePortForward> forwards,
  ) {
    if (session == null || session.sshClient == null) return null;
    for (final f in forwards) {
      if (f.running &&
          f.kind == ForwardKind.local &&
          identical(f.client, session.sshClient) &&
          f.remoteHost?.toLowerCase() == bookmark.url.host &&
          f.remotePort == bookmark.url.port) {
        return f;
      }
    }
    return null;
  }

  Future<void> _showExternalBrowserBoundaryDialog(
    HostServiceBookmark bookmark,
  ) async {
    final rootMessenger = ScaffoldMessenger.of(context);
    final policy = evaluateExternalBrowserPolicy(
      url: bookmark.url,
      routePlan: _resolveRoutePlan(),
    );
    await showShunDialog<void>(
      context: context,
      builder: (dialogContext) => Consumer(
        builder: (context, ref, _) {
          final session = _activeSshSession();
          final forwards = ref.watch(portForwardControllerProvider);
          final running = _runningForwardFor(bookmark, session, forwards);
          final localUrl = running == null
              ? null
              : '${bookmark.url.scheme}'
                  '://127.0.0.1:${running.localPort}${bookmark.url.pathWithQuery}';

          return ShunAlertDialog(
            title: '外部浏览器与本地转发',
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LText(policy.routeReason),
                const SizedBox(height: 10),
                LText(policy.sameDeviceBoundaryNotice),
                if (policy.httpsHostMismatchHint case final httpsHint?) ...[
                  const SizedBox(height: 10),
                  LText(httpsHint),
                ],
                if (localUrl != null) ...[
                  const SizedBox(height: 12),
                  SelectableText(
                    localUrl,
                    key: const ValueKey('r52-active-local-forward-url'),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              ShunButton(
                kind: ShunButtonKind.text,
                label: '关闭',
                onPressed: () => Navigator.pop(dialogContext),
              ),
              if (running != null) ...[
                ShunButton(
                  key: const ValueKey('r52-stop-local-forward'),
                  kind: ShunButtonKind.text,
                  danger: true,
                  label: '停止转发',
                  onPressed: () async {
                    await ref
                        .read(portForwardControllerProvider.notifier)
                        .stop(running.id);
                  },
                ),
                ShunButton(
                  key: const ValueKey('r52-copy-local-forward'),
                  kind: ShunButtonKind.text,
                  label: '复制本地地址',
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: localUrl!));
                    if (!dialogContext.mounted) return;
                    Navigator.pop(dialogContext);
                    rootMessenger.showSnackBar(
                      const SnackBar(content: LText('已复制本地转发地址')),
                    );
                  },
                ),
                ShunButton(
                  key: const ValueKey('r52-launch-local-browser'),
                  kind: ShunButtonKind.text,
                  label: '在浏览器中打开',
                  onPressed: () async {
                    final uri = Uri.parse(localUrl!);
                    await launchUrl(uri, mode: LaunchMode.externalApplication);
                  },
                ),
              ] else
                ShunButton(
                  key: const ValueKey('r52-enable-local-forward'),
                  kind: ShunButtonKind.text,
                  label: '开启本地转发',
                  onPressed: () async {
                    final active = await _ensureSshSession();
                    if (active == null || !dialogContext.mounted) return;
                    try {
                      await ref
                          .read(portForwardControllerProvider.notifier)
                          .startLocal(
                            session: active,
                            localPort: bookmark.preferredLocalPort,
                            remoteHost: bookmark.url.host,
                            remotePort: bookmark.url.port,
                          );
                    } on Object catch (err) {
                      if (!dialogContext.mounted) return;
                      rootMessenger.showSnackBar(
                        SnackBar(content: LText('本地转发启动失败：$err')),
                      );
                    }
                  },
                ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _editBookmark([HostServiceBookmark? existing]) async {
    final saved = await showShunFormSheet<HostServiceBookmark>(
      context: context,
      expanded: true,
      builder: (_) => _ServiceBookmarkEditor(
        hostId: _hostId,
        existing: existing,
        newId: _uuid.v4(),
      ),
    );
    if (saved == null || !mounted) return;
    await ref.read(serviceBookmarkStoreProvider).saveBookmark(saved);
    await _reload();
  }

  Future<void> _deleteBookmark(HostServiceBookmark bookmark) async {
    final confirmed = await showShunDialog<bool>(
      context: context,
      builder: (dialogContext) => ShunAlertDialog(
        destructive: true,
        title: '删除服务书签？',
        content: Text(bookmark.label),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            label: '取消',
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          ShunButton(
            key: const ValueKey('r52-confirm-delete-bookmark'),
            kind: ShunButtonKind.text,
            label: '删除',
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref
        .read(serviceBookmarkStoreProvider)
        .deleteBookmark(_hostId, bookmark.id);
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final activeSession = _activeSshSession();
    final forwards = ref.watch(portForwardControllerProvider);

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ShunSection(
            title: '内网服务书签',
            hint:
                '书签地址与站点自签证书指纹仅加密保存在这部手机，不进入保险库导出、云同步或诊断日志。打开面板不会自动开启本地端口。',
            children: [
              ShunListRow(
                key: const ValueKey('r52-add-service-bookmark'),
                leading: const Icon(Icons.add_link),
                title: '添加服务书签',
                subtitle: '仅本机保存',
                onTap: () => _editBookmark(),
              ),
            ],
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_loadError != null)
            ShunSection(
              children: [
                ShunSectionItem(child: SelectableText(_loadError!)),
              ],
            )
          else if (_bookmarks.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: EmptyState(
                icon: Icons.bookmarks_outlined,
                title: '还没有服务书签',
              ),
            )
          else
            ShunSection(
              title: '已保存的服务',
              children: [
                for (final bookmark in _bookmarks)
                  _buildBookmarkItem(
                    bookmark,
                    _runningForwardFor(bookmark, activeSession, forwards),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildBookmarkItem(
    HostServiceBookmark bookmark,
    ActivePortForward? runningForward,
  ) {
    return ShunSectionItem(
      key: ValueKey('r52-bookmark-${bookmark.id}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                bookmark.url.isSecure ? Icons.lock_outline : Icons.http,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  bookmark.label,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              if (runningForward != null)
                ShunPill('127.0.0.1:${runningForward.localPort}'),
              IconButton(
                key: ValueKey('r52-edit-bookmark-${bookmark.id}'),
                tooltip: localizedOf(context, '编辑'),
                icon: const Icon(Icons.edit_outlined, size: 19),
                onPressed: () => _editBookmark(bookmark),
              ),
              IconButton(
                key: ValueKey('r52-delete-bookmark-${bookmark.id}'),
                tooltip: localizedOf(context, '删除'),
                icon: const Icon(Icons.delete_outline, size: 19),
                onPressed: () => _deleteBookmark(bookmark),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            bookmark.url.displayUrl,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ShunButton(
                key: ValueKey('r52-inspect-bookmark-${bookmark.id}'),
                label: '受控内网检视',
                icon: Icons.travel_explore_outlined,
                onPressed: () => _openInspector(bookmark),
              ),
              ShunButton(
                key: ValueKey('r52-external-bookmark-${bookmark.id}'),
                kind: ShunButtonKind.tonal,
                label: '外部浏览器',
                icon: Icons.open_in_new,
                onPressed: () => _showExternalBrowserBoundaryDialog(bookmark),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ServiceBookmarkEditor extends StatefulWidget {
  const _ServiceBookmarkEditor({
    required this.hostId,
    required this.existing,
    required this.newId,
  });

  final String hostId;
  final HostServiceBookmark? existing;
  final String newId;

  @override
  State<_ServiceBookmarkEditor> createState() => _ServiceBookmarkEditorState();
}

class _ServiceBookmarkEditorState extends State<_ServiceBookmarkEditor> {
  late final TextEditingController _labelCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _localPortCtrl;
  String? _labelError;
  String? _urlError;
  String? _portError;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _labelCtrl = TextEditingController(text: existing?.label ?? '');
    _urlCtrl = TextEditingController(
      text: existing?.url.displayUrl ?? ('http' '://127.0.0.1:8080/'),
    );
    _localPortCtrl = TextEditingController(
      text: '${existing?.preferredLocalPort ?? 0}',
    );
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    _urlCtrl.dispose();
    _localPortCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final labelErr = HostServiceBookmark.validateLabel(_labelCtrl.text);
    final urlCheck = IntranetServiceUrl.tryParse(_urlCtrl.text);
    final portText = _localPortCtrl.text.trim();
    final parsedPort = portText.isEmpty ? 0 : int.tryParse(portText);
    final portErr = parsedPort == null
        ? '本地转发端口须为 0（自动）或 1–65535'
        : HostServiceBookmark.validatePreferredLocalPort(parsedPort);

    setState(() {
      _labelError = labelErr;
      _urlError = urlCheck.error;
      _portError = portErr;
    });

    if (labelErr != null || urlCheck.url == null || portErr != null) {
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    Navigator.pop(
      context,
      HostServiceBookmark(
        id: widget.existing?.id ?? widget.newId,
        hostId: widget.hostId,
        label: _labelCtrl.text.trim(),
        url: urlCheck.url!,
        preferredLocalPort: parsedPort!,
        createdAtMs: widget.existing?.createdAtMs ?? now,
        updatedAtMs: now,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ShunSheetBar(
            title: LText(widget.existing == null ? '添加服务书签' : '编辑服务书签'),
            actions: [
              ShunButton(
                key: const ValueKey('r52-save-service-bookmark'),
                label: '保存',
                onPressed: _save,
              ),
            ],
          ),
          const SizedBox(height: 8),
          ShunTextField(
            key: const ValueKey('r52-bookmark-label-field'),
            controller: _labelCtrl,
            label: '书签名称',
            hintText: '例如 Grafana',
            errorText: _labelError,
          ),
          const FormGap(),
          ShunTextField(
            key: const ValueKey('r52-bookmark-url-field'),
            controller: _urlCtrl,
            label: '服务地址',
            helperText: '仅支持 http 或 https',
            keyboardType: TextInputType.url,
            errorText: _urlError,
          ),
          const FormGap(),
          ShunTextField(
            key: const ValueKey('r52-bookmark-local-port-field'),
            controller: _localPortCtrl,
            label: '本地转发端口',
            helperText: '0 为自动分配端口',
            keyboardType: TextInputType.number,
            errorText: _portError,
          ),
        ],
      ),
    );
  }
}
