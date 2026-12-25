import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:plugin_api/plugin_api.dart';

import '../../application/plugins/plugin_discovery.dart';
import '../../application/plugins/plugin_registry.dart';
import '../../application/plugins/plugin_sessions.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../ui/empty_state.dart';
import '../ui/hint.dart';
import 'plugin_session_test_screen.dart';

String pluginStatusLabel(PluginStatus status) => switch (status) {
      PluginStatus.ready => '可用',
      PluginStatus.needsApproval => '待批准',
      PluginStatus.rejected => '已拒绝',
      PluginStatus.incompatible => '不兼容',
      PluginStatus.disabled => '已停用',
      PluginStatus.missing => '已卸载',
    };

/// 状态牌旁边要不要写原因。状态牌已经说清楚的不再写一遍（首次安装的「待批准」、「已停用」、「已卸载」）；
/// 写的是看状态牌猜不到的：为什么被拒、为什么不兼容、批准过的插件为什么又要批准。
String? pluginReasonWorthShowing(PluginEntry entry) => switch (entry.status) {
      PluginStatus.rejected || PluginStatus.incompatible => entry.reason,
      PluginStatus.needsApproval when entry.hasApproval => entry.reason,
      _ => null,
    };

String _deploymentLabel(Deployment deployment) => switch (deployment) {
      Deployment.bundled => '随 App 提供',
      Deployment.androidService => '独立安装的 App',
      Deployment.externalApp => '外部 App',
    };

String _capabilityLabel(Capability capability) => switch (capability) {
      Capability.deviceCatalog => '设备目录',
      Capability.terminalSession => '终端会话',
      Capability.remoteDesktopExternal => '打开外部远控 App',
      Capability.remoteDesktopSurface => '内嵌远控画面',
      Capability.route => '连接路线',
    };

String _routeLabel(RouteSupport route) => switch (route) {
      RouteSupport.systemDefault => '直连（系统网络）',
      RouteSupport.socks5Connect => 'SOCKS5 代理',
      RouteSupport.proxyJump => '跳板机',
      RouteSupport.socks5ProxyJump => '代理 + 跳板机',
      RouteSupport.providerManaged => '由插件自己管网络',
      RouteSupport.hostTunnel => '由宿主托管隧道',
    };

String _permissionLabel(Permission permission) => switch (permission) {
      Permission.ownSessionEphemeralSecret => '本会话的临时凭据',
      Permission.ownSessionInputOutput => '本会话的输入输出',
      Permission.userInitiatedExternalLaunch => '由你点击后打开外部 App',
      Permission.ownProviderState => '插件自己的状态',
      Permission.deviceCatalogRead => '读设备目录',
    };

/// 译名后面跟协议里的原名：和插件作者的文档、描述符对得上。
String _named(String label, String wire) =>
    '${localized(label)}${_paren(wire)}';

/// 中文界面用全角括号，英文界面用半角加空格。
String _paren(Object? value) =>
    ShunLocalizations.isEnglish ? ' ($value)' : '（$value）';

/// 一个插件的全部信息和操作（X04）：来源、证书、版本、能力、路线、权限，
/// 批准 / 连接测试 / 停用 / 启用 / 撤销，以及插件自己的设置页入口。
///
/// 页面始终按注册表此刻的状态画：插件包在这期间被更新、换签或卸载，系统广播触发重新核验，
/// 这里随之变化；之前的连接测试结果作废，不沿用（PLG11）。
class PluginDetailScreen extends ConsumerStatefulWidget {
  const PluginDetailScreen({super.key, required this.packageName});

  final String packageName;

  @override
  ConsumerState<PluginDetailScreen> createState() => _PluginDetailScreenState();
}

class _PluginDetailScreenState extends ConsumerState<PluginDetailScreen> {
  PluginDiscovery? _discovery;
  String? _result;

  /// 做连接测试时这个包的样子。包变了（更新、换签）测试结果就不再作数。
  String? _testedAs;

  /// 测完以后包被覆盖安装过、发现流程断开了那条连接。同版本号重装时 [_testedAs] 对不出差别，要靠这个。
  var _resetSinceTest = false;
  StreamSubscription<String>? _resetWatch;

  /// 连接测试时原来没连着、是这页开的连接。沿用别人的（比如 Mosh 标签在用的）不算：那条不归这页断。
  var _opened = false;
  var _busy = false;
  late final PluginSessionManager _sessions;

  @override
  void initState() {
    super.initState();
    _sessions = ref.read(pluginSessionManagerProvider);
    unawaited(ref.read(pluginDiscoveryProvider.future).then((discovery) {
      if (!mounted) return;
      setState(() => _discovery = discovery);
      _resetWatch = discovery.connectionResets.listen((package) {
        if (package != widget.packageName || !mounted) return;
        setState(() {
          _resetSinceTest = _testedAs != null;
          _opened = false;
        });
      });
    }));
  }

  /// 这个插件此刻还开着的会话（Mosh 标签、会话测试）。
  int _liveSessions() => _sessions.sessions
      .where((s) => s.packageName == widget.packageName)
      .length;

  @override
  void dispose() {
    unawaited(_resetWatch?.cancel());
    // 这页开的连接离开就断开，不在后台留着；但期间有会话用上了它（比如开了 Mosh 标签），就留给它们。
    if (_opened && _liveSessions() == 0) {
      unawaited(_discovery?.disconnect(widget.packageName));
    }
    super.dispose();
  }

  static String _fingerprint(PluginEntry entry) => [
        entry.status.name,
        entry.installedVersionCode,
        ...entry.signerDigests,
        entry.descriptor?.version,
      ].join('|');

  Future<void> _run(Future<void> Function(PluginDiscovery d) action) async {
    final discovery = _discovery;
    if (discovery == null || _busy) return;
    setState(() => _busy = true);
    try {
      await action(discovery);
    } on PluginApprovalRefused catch (e) {
      _message(e.message);
    } on Object catch (e) {
      _message('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 对用户这次点击的直接回应，马上显示：SnackBar 会排队，排在「检测到插件包更新」之类的提示后面，
  /// 用户点了批准却要等四秒才看到「没有批准」，中间会以为已经批准了。
  void _message(String value) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: LText(value)));
  }

  @override
  Widget build(BuildContext context) {
    final entry = ref
        .watch(pluginRegistryProvider)
        .where((e) => e.packageName == widget.packageName)
        .firstOrNull;
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall;
    if (entry == null) {
      return Scaffold(
        appBar: ShunAppBar(title: Text(widget.packageName)),
        body: const EmptyState(
            icon: Icons.extension_off_outlined, title: '这个插件不在列表里了'),
      );
    }
    final d = entry.descriptor;
    final stale = _testedAs != null &&
        (_resetSinceTest || _testedAs != _fingerprint(entry));
    // 包变了之后发现流程已经断开了那条连接，这里不能再给「断开」，免得以为还连着。
    final connected = _opened && !stale;
    return Scaffold(
      appBar: ShunAppBar(title: Text(d?.displayName ?? widget.packageName)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              ShunPill(
                localizedOf(context, pluginStatusLabel(entry.status)),
                key: const ValueKey('plugin-status'),
                color: entry.status == PluginStatus.rejected ||
                        entry.status == PluginStatus.incompatible
                    ? theme.colorScheme.error
                    : null,
              ),
              const SizedBox(width: 8),
              if (pluginReasonWorthShowing(entry) case final reason?)
                Expanded(child: LText(reason, style: small)),
            ],
          ),
          if (_busy) const LinearProgressIndicator(),
          const SizedBox(height: 8),
          ShunSection(title: '这是谁', children: [
            ShunSectionItem(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (d != null) ...[
                    _line('来源：', localized(_deploymentLabel(d.deployment))),
                    _line('插件 ID：', d.pluginId),
                  ],
                  _line('包名：', widget.packageName),
                  if (d != null) _line('插件自称的版本：', d.version),
                  if (entry.installedVersionName != null ||
                      entry.installedVersionCode != null)
                    _line(
                      '安装包版本：',
                      '${entry.installedVersionName ?? '?'}${_paren(entry.installedVersionCode ?? '?')}',
                    ),
                  if (d != null)
                    _line('插件 API：', '${d.apiMajor}.${d.apiMinor}'),
                  if (d?.license != null) _line('许可证：', d!.license!),
                  if (d?.sourceUrl != null) _line('源码：', d!.sourceUrl!),
                  const SizedBox(height: 8),
                  const HintTitle('签名证书 SHA-256', hint: '和插件作者公布的核对，一致再批准。'),
                  SelectableText(
                    entry.signerDigests.isEmpty
                        ? '—'
                        : entry.signerDigests.join('\n'),
                    key: const ValueKey('plugin-signers'),
                    style: small,
                  ),
                  if (entry.androidDebugSigned)
                    LText('用 Android 调试证书签名：只有开发构建能用', style: small),
                ],
              ),
            ),
          ]),
          if (d != null)
            ShunSection(
              title: '它能做什么',
              hint: '插件拿不到保险库、私钥、密码或其他主机；它是独立的 App，有自己的系统权限，本 App 管不住它自己联网。',
              children: [
                ShunSectionItem(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _line(
                          '能力：',
                          d.capabilities
                              .map((c) => _named(_capabilityLabel(c), c.wire))
                              .join('、')),
                      _line(
                          '支持的连接路线：',
                          d.supportedRoutes
                              .map((r) => _named(_routeLabel(r), r.wire))
                              .join('、')),
                      _line(
                          '申请的权限：',
                          d.permissions
                              .map((p) => _named(_permissionLabel(p), p.wire))
                              .join('、')),
                    ],
                  ),
                ),
              ],
            ),
          ShunSection(
              title: '插件自己的设置页',
              hint: '设置由插件自己保存，本 App 看不到，也不替它管理。',
              children: [
                for (final item in _settings(entry, small))
                  ShunSectionItem(child: item)
              ]),
          ShunSection(title: '操作', children: [
            ShunSectionItem(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  if (stale)
                    LText('插件包刚变过，之前的连接测试结果已作废', style: small)
                  else if (_result != null)
                    LText(_result!, key: const ValueKey('plugin-check-result')),
                  if (entry.status == PluginStatus.ready &&
                      (entry.descriptor?.capabilities
                              .contains(Capability.terminalSession) ??
                          false) &&
                      PluginSessionTestScreen.whyNot(entry.descriptor) != null)
                    LText(PluginSessionTestScreen.whyNot(entry.descriptor)!,
                        key: const ValueKey('plugin-session-test-unavailable'),
                        style: small),
                  if (entry.status == PluginStatus.ready && _liveSessions() > 0)
                    LText('有会话在用这个插件（比如 Mosh 标签）：连接测试沿用那条连接，这页不给「断开」',
                        key: const ValueKey('plugin-live-sessions'),
                        style: small),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: _actions(entry, connected: connected),
                  ),
                ]))
          ]),
        ],
      ),
    );
  }

  List<Widget> _settings(PluginEntry entry, TextStyle? small) {
    if (entry.settingsActivity == null) {
      return [LText('没有', style: small)];
    }
    if (entry.status != PluginStatus.ready) {
      return [
        LText(
          entry.status == PluginStatus.disabled ? '启用后才能打开' : '插件可用后才能打开',
          style: small,
        ),
      ];
    }
    return [
      Align(
        alignment: Alignment.centerLeft,
        child: ShunButton(
          kind: ShunButtonKind.tonal,
          key: const ValueKey('plugin-open-settings'),
          onPressed: _busy ? null : () => _run((d) => d.openSettings(entry)),
          icon: Icons.open_in_new,
          label: '打开插件的设置页',
        ),
      ),
    ];
  }

  List<Widget> _actions(PluginEntry entry, {required bool connected}) {
    final ready = entry.status == PluginStatus.ready;
    return [
      if (entry.status == PluginStatus.needsApproval)
        ShunButton(
          key: const ValueKey('plugin-approve'),
          onPressed: _busy ? null : () => _approve(entry),
          label: '批准',
        ),
      if (ready)
        ShunButton(
          kind: ShunButtonKind.tonal,
          key: const ValueKey('plugin-check'),
          onPressed: _busy
              ? null
              : () => _run((d) async {
                    setState(() => _result = localized('正在连接…'));
                    final package = widget.packageName;
                    final sessions = _sessions;
                    final result = await d.check(entry);
                    if (!mounted) {
                      // 测到一半离开了这页：dispose 时还不知道这次新开了连接，没断开它，它会一直留在后台。
                      // 和 dispose 一个规矩：没有会话在用就断开（R26 审计）。
                      if (result.ok &&
                          !result.reused &&
                          !sessions.sessions
                              .any((s) => s.packageName == package)) {
                        unawaited(d.disconnect(package));
                      }
                      return;
                    }
                    setState(() {
                      _result = result.message;
                      _testedAs = _fingerprint(entry);
                      _resetSinceTest = false;
                      _opened = _opened || (result.ok && !result.reused);
                    });
                  }),
          label: '连接测试',
        ),
      // 会话测试（X12）：给插件作者核对终端会话的整个来回。要临时会话材料的插件（Mosh）不在这里开，原因写在下面。
      if (ready && PluginSessionTestScreen.whyNot(entry.descriptor) == null)
        ShunButton(
          kind: ShunButtonKind.tonal,
          key: const ValueKey('plugin-session-test'),
          onPressed: _busy
              ? null
              : () => pushShunPage<void>(
                    context,
                    (_) => PluginSessionTestScreen(
                        packageName: widget.packageName),
                  ),
          label: '会话测试',
        ),
      // 有会话在用这条连接时不给「断开」：断开会把它们（比如 Mosh 标签）一起关掉。
      if (connected && ready && _liveSessions() == 0)
        ShunButton(
          kind: ShunButtonKind.text,
          onPressed: _busy
              ? null
              : () => _run((d) async {
                    await d.disconnect(widget.packageName);
                    if (mounted) setState(() => _opened = false);
                  }),
          label: '断开',
        ),
      if (ready)
        ShunButton(
          kind: ShunButtonKind.tonal,
          key: const ValueKey('plugin-disable'),
          onPressed: _busy
              ? null
              : () => _run((d) async {
                    await d.disable(entry);
                    if (mounted) setState(() => _opened = false);
                    _message('已停用：它的会话已关闭，批准记录保留，重新启用不用再批准。');
                  }),
          label: '停用',
        ),
      if (entry.status == PluginStatus.disabled)
        ShunButton(
          key: const ValueKey('plugin-enable'),
          onPressed: _busy ? null : () => _run((d) => d.enable(entry)),
          label: '启用',
        ),
      // 换签被拒、已卸载时也要能撤销旧批准：作者正常换密钥后，用户得有路重新核对。
      if (entry.hasApproval || entry.status == PluginStatus.disabled)
        ShunButton(
          kind: ShunButtonKind.tonal,
          key: const ValueKey('plugin-revoke'),
          onPressed: _busy
              ? null
              : () => _run((d) async {
                    await d.revoke(entry);
                    if (mounted) setState(() => _opened = false);
                  }),
          label: '撤销批准',
        ),
    ];
  }

  Future<void> _approve(PluginEntry entry) async {
    final d = entry.descriptor!;
    final confirmed = await showShunDialog<bool>(
      context: context,
      builder: (context) => ShunAlertDialog(
        title: '批准这个插件？',
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              SelectableText(
                  '${d.displayName}\n${d.pluginId}\n${entry.packageName}'),
              const SizedBox(height: 8),
              const LText('签名证书 SHA-256（请与插件作者公布的核对）：'),
              SelectableText(entry.signerDigests.join('\n')),
              if (entry.androidDebugSigned)
                const LText('这是 Android 调试证书：每台开发机都有一张，任何人都能用它签名。'),
              const SizedBox(height: 8),
              _line(
                  '能力：',
                  d.capabilities
                      .map((c) => _named(_capabilityLabel(c), c.wire))
                      .join('、')),
              // 批准记录从 X11 起连权限一起绑：用户点批准时必须看得到自己批了哪些。
              _line(
                  '申请的权限：',
                  d.permissions
                      .map((p) => _named(_permissionLabel(p), p.wire))
                      .join('、')),
              const SizedBox(height: 8),
              const LText(
                '批准后它能收到自己会话里的数据，拿不到保险库、私钥、密码或其他主机。'
                '以后换了签名证书、申请新能力或新权限，会重新请你确认。',
              ),
            ],
          ),
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context, false),
            label: '取消',
          ),
          ShunButton(
            key: const ValueKey('plugin-approve-confirm'),
            onPressed: () => Navigator.pop(context, true),
            label: '批准',
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    // 传给 approve 的是确认框里给你看的那份：包在确认期间变了会被拒绝，不会批准一个你没核对过的版本。
    await _run((discovery) => discovery.approve(entry));
  }

  /// 「标签：值」。值是 ID、包名、版本这类原样显示的数据，长按可复制，方便和作者公布的核对。
  Widget _line(String label, String value) =>
      SelectableText('${localized(label)}$value');
}
