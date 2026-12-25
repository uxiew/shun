import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/connection/session_controller.dart';
import '../../domain/models/host.dart';
import '../../domain/vault/host_identity.dart';
import '../../domain/web/intranet_service_bookmark.dart';
import '../../infrastructure/ssh/ssh_lease.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/storage/service_bookmark_store.dart';
import '../../infrastructure/web/tunneled_intranet_client.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';

/// 受控只读内网网页检视页（R52）：
/// - 100% 走所属 SSH 会话租约（或注入的受控隧道），零本机 DNS、零 Direct 请求、零 TCP 监听端口；
/// - 零 JavaScript 执行、零终端/保险库特权桥；
/// - 自签 TLS 证书按站点 Origin 单独确认并固定 SHA-256 指纹；
/// - 所属会话关闭或页面退出时立即销毁全部活跃流与内存 Cookie。
class IntranetInspectorScreen extends ConsumerStatefulWidget {
  const IntranetInspectorScreen({
    super.key,
    required this.host,
    required this.initialUrl,
    this.bookmarkLabel,
    this.session,
    this.clientBuilder,
  });

  final HostProfile host;
  final IntranetServiceUrl initialUrl;
  final String? bookmarkLabel;
  final ActiveTerminalSession? session;
  final TunneledIntranetClient Function(ServiceBookmarkStore store)?
      clientBuilder;

  @override
  ConsumerState<IntranetInspectorScreen> createState() =>
      _IntranetInspectorScreenState();
}

class _IntranetInspectorScreenState
    extends ConsumerState<IntranetInspectorScreen> {
  TunneledIntranetClient? _client;
  late IntranetServiceUrl _currentTarget;
  final List<IntranetServiceUrl> _history = <IntranetServiceUrl>[];
  IntranetHttpResponse? _response;
  Object? _error;
  bool _loading = true;
  bool _probingWs = false;
  bool _sessionDisconnected = false;
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    _currentTarget = widget.initialUrl;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _initClientAndLoad();
      }
    });
  }

  void _initClientAndLoad() {
    final store = ref.read(serviceBookmarkStoreProvider);
    try {
      if (widget.clientBuilder != null) {
        _client = widget.clientBuilder!(store);
      } else {
        final session = _resolveActiveSession();
        if (session == null) {
          setState(() {
            _loading = false;
            _sessionDisconnected = true;
            _error = const IntranetProtocolException('请先连接这台 SSH 主机');
          });
          return;
        }
        final lease = SshLease.of(session);
        lease.lost.then((_) {
          if (!mounted) return;
          setState(() {
            _sessionDisconnected = true;
          });
        });
        _client = TunneledIntranetClient.fromSshLease(lease, store: store);
      }
    } on Object catch (err) {
      setState(() {
        _loading = false;
        _sessionDisconnected = err is ConnectionGone;
        _error = err;
      });
      return;
    }
    unawaited(_loadUrl(_currentTarget, pushHistory: false));
  }

  ActiveTerminalSession? _resolveActiveSession() {
    final explicit = widget.session;
    if (explicit != null && explicit.connected && explicit.isSsh) {
      return explicit;
    }
    final targetHostId = sourceHostIdOf(widget.host);
    final sessions = ref.read(sessionControllerProvider).sessions;
    for (final s in sessions) {
      if (s.connected && s.isSsh && sourceHostIdOf(s.host) == targetHostId) {
        return s;
      }
    }
    return null;
  }

  @override
  void dispose() {
    final client = _client;
    _client = null;
    if (client != null) {
      unawaited(client.close());
    }
    super.dispose();
  }

  Future<void> _loadUrl(
    IntranetServiceUrl target, {
    required bool pushHistory,
    IntranetServiceUrl? referer,
  }) async {
    final client = _client;
    if (client == null || client.isClosed) {
      setState(() {
        _loading = false;
        _sessionDisconnected = true;
        _error = ConnectionGone(widget.host.label);
      });
      return;
    }

    final gen = ++_loadGeneration;
    if (pushHistory) {
      _history.add(_currentTarget);
    }
    setState(() {
      _currentTarget = target;
      _loading = true;
      _error = null;
    });

    try {
      final res = referer == null
          ? await client.fetch(
              target,
              onUntrustedCertificate: _confirmUntrustedCertificate,
            )
          : await client.fetchSubresource(
              refererUrl: referer,
              rawReference: target.displayUrl,
              onUntrustedCertificate: _confirmUntrustedCertificate,
            );
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _response = res;
        _currentTarget = res.finalUrl;
        _loading = false;
        _error = null;
      });
    } on Object catch (err) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loading = false;
        if (err is ConnectionGone) {
          _sessionDisconnected = true;
        }
        _error = err;
      });
    }
  }

  Future<bool> _confirmUntrustedCertificate(
    TlsCertificateChallenge challenge,
  ) async {
    if (!mounted) return false;
    final approved = await showShunDialog<bool>(
      context: context,
      builder: (dialogContext) => ShunAlertDialog(
        title: '核对自签证书指纹',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LText(
              '该内网 HTTPS 站点的证书未通过系统根证书校验。不做全局忽略；核对无误后仅对当前站点与端口生效。',
            ),
            const SizedBox(height: 12),
            Text(challenge.origin),
            if (challenge.subject.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(challenge.subject),
            ],
            const SizedBox(height: 8),
            SelectableText(
              challenge.formattedFingerprint,
              key: const ValueKey('r52-cert-fingerprint'),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ],
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            label: '拒绝',
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          ShunButton(
            key: const ValueKey('r52-approve-cert-pin'),
            kind: ShunButtonKind.text,
            label: '信任此站点指纹',
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    return approved ?? false;
  }

  Future<void> _resetChangedPin(TlsCertificateChangedException err) async {
    final confirmed = await showShunDialog<bool>(
      context: context,
      builder: (dialogContext) => ShunAlertDialog(
        destructive: true,
        title: '移除旧的站点证书指纹？',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LText(
              '服务端证书已变化，可能重签了自签证书，也可能遭遇中间人替换。确认正常更换后再移除旧指纹并重新核对。',
            ),
            const SizedBox(height: 10),
            SelectableText(
              formatSha256Colon(err.actualSha256Hex),
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ],
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            label: '取消',
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          ShunButton(
            key: const ValueKey('r52-confirm-remove-old-pin'),
            kind: ShunButtonKind.text,
            label: '移除旧指纹',
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref
        .read(serviceBookmarkStoreProvider)
        .removePinnedCertificate(err.origin);
    if (!mounted) return;
    unawaited(_loadUrl(_currentTarget, pushHistory: false));
  }

  Future<void> _probeWebSocket(IntranetServiceUrl wsUrl) async {
    final client = _client;
    if (client == null || client.isClosed || _probingWs) return;
    setState(() => _probingWs = true);
    try {
      final ws = await client.connectWebSocket(
        wsUrl,
        onUntrustedCertificate: _confirmUntrustedCertificate,
      );
      await ws.close();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: LText('WebSocket 隧道握手成功')),
      );
    } on Object catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: LText('WebSocket 握手失败：$err')),
      );
    } finally {
      if (mounted) {
        setState(() => _probingWs = false);
      }
    }
  }

  String _tlsStatusLabel(IntranetTlsStatus status) => switch (status) {
        IntranetTlsStatus.systemTrusted => 'TLS 已通过系统校验',
        IntranetTlsStatus.pinnedSelfSigned => '已固定站点自签指纹',
        IntranetTlsStatus.plaintextHttp => '明文 HTTP（经 SSH）',
      };

  @override
  Widget build(BuildContext context) {
    final resp = _response;
    return ShunSubPage(
      title: LText(widget.bookmarkLabel ?? '受控内网检视'),
      actions: [
        if (_history.isNotEmpty)
          ShunBarButton(
            key: const ValueKey('r52-inspector-back-hop'),
            icon: Icons.undo,
            tooltip: localizedOf(context, '上一页'),
            onPressed: _loading
                ? null
                : () {
                    final prev = _history.removeLast();
                    unawaited(_loadUrl(prev, pushHistory: false));
                  },
          ),
        ShunBarButton(
          key: const ValueKey('r52-inspector-refresh'),
          icon: Icons.refresh,
          tooltip: localizedOf(context, '刷新'),
          onPressed: (_loading || _sessionDisconnected)
              ? null
              : () => unawaited(_loadUrl(_currentTarget, pushHistory: false)),
        ),
      ],
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          if (_sessionDisconnected)
            ShunSection(
              children: const [
                ShunSectionItem(
                  key: ValueKey('r52-session-lost-banner'),
                  child: LText('所属 SSH 会话已断开，通道已关闭'),
                ),
              ],
            ),
          ShunSection(
            title: '连接与证书',
            hint:
                '地址、DNS、重定向、子资源与 WebSocket 全部经当前 SSH 会话转发；不执行脚本，不提供终端或保险库特权桥；代理或会话断开绝不直连。',
            children: [
              ShunSectionItem(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      _currentTarget.displayUrl,
                      key: const ValueKey('r52-current-url'),
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 13,
                      ),
                    ),
                    if (resp != null) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          ShunPill('HTTP ${resp.statusCode}'),
                          ShunPill(
                            localizedOf(context, _tlsStatusLabel(resp.tlsStatus)),
                          ),
                          if (resp.bodyTruncated)
                            ShunPill(localizedOf(context, '超出 512KB 已截断')),
                        ],
                      ),
                    ],
                    if (resp?.peerCertSha256Hex case final certHex?) ...[
                      const SizedBox(height: 8),
                      SelectableText(
                        formatSha256Colon(certHex),
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (resp != null)
                for (final hop in resp.redirectChain)
                  ShunListRow(
                    title: '${hop.statusCode} → ${hop.to.displayUrl}',
                    localizeTitle: false,
                    subtitle: hop.strippedAuth
                        ? '跨站已剥离认证头'
                        : (hop.crossOrigin ? '跨站重定向' : '同站重定向'),
                  ),
            ],
          ),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 32),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error case final err?)
            ShunSection(
              title: '状态',
              children: [
                ShunSectionItem(
                  key: const ValueKey('r52-inspector-error'),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const LText('请求未完成'),
                      const SizedBox(height: 8),
                      SelectableText('$err'),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        children: [
                          if (err is TlsCertificateChangedException)
                            ShunButton(
                              key: const ValueKey('r52-reset-changed-pin'),
                              kind: ShunButtonKind.tonal,
                              label: '移除旧指纹',
                              onPressed: () => _resetChangedPin(err),
                            ),
                          if (!_sessionDisconnected)
                            ShunButton(
                              key: const ValueKey('r52-retry-fetch'),
                              kind: ShunButtonKind.tonal,
                              label: '重试',
                              onPressed: () => unawaited(
                                _loadUrl(_currentTarget, pushHistory: false),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            )
          else if (resp != null) ...[
            ShunSection(
              title: resp.inspected.isJson ? 'JSON 响应' : '只读内容',
              hint: '仅提取纯文本、标题与结构化 JSON，不自动加载外部图片、样式或脚本。',
              children: [
                if (resp.inspected.title != null)
                  ShunListRow(
                    title: resp.inspected.title!,
                    localizeTitle: false,
                    subtitle: '页面标题',
                  ),
                ShunSectionItem(
                  key: const ValueKey('r52-inspector-body'),
                  child: resp.inspected.summaryText.isEmpty
                      ? const LText('响应体为空')
                      : SelectableText(
                          resp.inspected.summaryText,
                          style: resp.inspected.isJson
                              ? const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12.5,
                                )
                              : null,
                        ),
                ),
              ],
            ),
            if (resp.inspected.resources.isNotEmpty)
              ShunSection(
                title: '链接与子资源',
                hint:
                    '点按链接或子资源仍走当前 SSH 隧道；file、intent、javascript 等外部或脚本动作已直接拦截。',
                children: [
                  for (var i = 0; i < resp.inspected.resources.length; i++)
                    _buildResourceRow(resp, resp.inspected.resources[i], i),
                ],
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildResourceRow(
    IntranetHttpResponse resp,
    ExtractedPageResource item,
    int index,
  ) {
    switch (item.kind) {
      case ExtractedResourceKind.blocked:
        return ShunListRow(
          key: ValueKey('r52-resource-blocked-$index'),
          leading: const Icon(Icons.block),
          title: item.rawHref,
          localizeTitle: false,
          subtitle: '已拦截外部协议',
          enabled: false,
          danger: true,
        );
      case ExtractedResourceKind.websocket:
        final wsUrl = item.resolvedUrl!;
        return ShunListRow(
          key: ValueKey('r52-resource-ws-$index'),
          leading: const Icon(Icons.cable_outlined),
          title: wsUrl.displayUrl,
          localizeTitle: false,
          subtitle: '核验 WebSocket',
          enabled: !_probingWs && !_sessionDisconnected,
          onTap: () => unawaited(_probeWebSocket(wsUrl)),
        );
      case ExtractedResourceKind.subresource:
      case ExtractedResourceKind.link:
        final url = item.resolvedUrl!;
        return ShunListRow(
          key: ValueKey('r52-resource-link-$index'),
          leading: Icon(
            item.kind == ExtractedResourceKind.subresource
                ? Icons.extension_outlined
                : Icons.link,
          ),
          title: item.label,
          localizeTitle: false,
          subtitle: item.kind == ExtractedResourceKind.subresource
              ? '经隧道查看资源'
              : '经隧道打开链接',
          details: Text(
            url.displayUrl,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
          ),
          chevron: true,
          enabled: !_sessionDisconnected,
          onTap: () => unawaited(
            _loadUrl(url, pushHistory: true, referer: resp.finalUrl),
          ),
        );
    }
  }
}
