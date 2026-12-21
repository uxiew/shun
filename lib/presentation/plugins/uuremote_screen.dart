import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:plugin_api/plugin_api.dart';

import '../../application/plugins/plugin_registry.dart';
import '../../application/plugins/uuremote.dart';
import '../../infrastructure/plugins/uuremote_adapter.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../tailscale/catalog_text.dart';
import '../ui/hint.dart';
import 'remote_entry_widgets.dart';

// UU 远程（X06）的界面。规则都在 application/uuremote.dart；这里只负责说清楚：
// 远控在 UU 远程里进行，本 App 只发起、只显示 UU 报告的结果；全屏 UU 不回报，所以永远不说「已连接」。

// 原来常驻在两页顶上，现在收进标题栏的 ⓘ（docs/dev/ui-text.md）；完整说明在使用手册。
const _limits = '远控画面、账号和网络都在 UU 远程里，本 App 只负责发起和记录 UU 报告的结果。'
    'UU 只能控制 Windows 和 macOS 电脑，不能控制 Linux、安卓或电视。';

/// 挂在首页外面：App 一启动就开始接 UU 的回调（冷启动带进来的也不漏），
/// 绑定回来时在任何页面弹确认框，忽略了一条回调时给个提示。
class UuRemoteListener extends ConsumerStatefulWidget {
  const UuRemoteListener({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<UuRemoteListener> createState() => _UuRemoteListenerState();
}

class _UuRemoteListenerState extends ConsumerState<UuRemoteListener> {
  var _asking = false;

  @override
  Widget build(BuildContext context) {
    ref.listen<UuRemoteState>(uuRemoteProvider, (previous, next) {
      if (next.offer != null && previous?.offer != next.offer && !_asking) {
        unawaited(_confirm(next.offer!));
      }
      final notice = next.notice;
      if (notice != null && notice != previous?.notice) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: LText(notice)));
        ref.read(uuRemoteProvider.notifier).clearNotice();
      }
    });
    return widget.child;
  }

  Future<void> _confirm(UuBindOffer offer) async {
    _asking = true;
    try {
      final host = ref
          .read(uuRemoteProvider)
          .entries
          .where((h) => h.id == offer.hostId)
          .firstOrNull;
      final controller = ref.read(uuRemoteProvider.notifier);
      final ok = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const LText('UU 远程返回了一台设备'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              catalogLine('要保存到连接：', host?.label ?? offer.hostId),
              const SizedBox(height: 8),
              const LText('UU 只给了一个加密的设备标识，本 App 看不到设备名。保存后要从这条连接手动发起远控。'),
              const SizedBox(height: 8),
              const LText(
                '如果你没有刚在 UU 里选过设备，点「不要」：这条回调可能不是你发起的。',
              ),
            ],
          ),
          actions: [
            ShunButton(
              kind: ShunButtonKind.text,
              key: const ValueKey('uu-offer-discard'),
              onPressed: () => Navigator.pop(context, false),
              label: '不要',
            ),
            ShunButton(
              key: const ValueKey('uu-offer-confirm'),
              onPressed: () => Navigator.pop(context, true),
              label: '关联',
            ),
          ],
        ),
      );
      if (ok == true) {
        try {
          await controller.confirmOffer(expected: offer);
          _snack('已关联 UU 远程。');
        } on Object catch (e) {
          _snack('$e');
        }
      } else {
        controller.discardOffer(expected: offer);
      }
    } finally {
      _asking = false;
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: LText(text)));
  }
}

/// 一台主机的 UU 远程：绑定、全屏/小窗远控、最近一次结果。
class UuRemoteHostScreen extends ConsumerStatefulWidget {
  const UuRemoteHostScreen({super.key, required this.hostId});
  final String hostId;

  @override
  ConsumerState<UuRemoteHostScreen> createState() => _UuRemoteHostScreenState();
}

class _UuRemoteHostScreenState extends ConsumerState<UuRemoteHostScreen> {
  var _busy = false;
  late final AppLifecycleListener _lifecycle;

  UuRemoteController get _uu => ref.read(uuRemoteProvider.notifier);

  @override
  void initState() {
    super.initState();
    unawaited(_uu.refreshApp().catchError((Object _) {}));
    // 用户多半是看了这页的提示，去装/更新 UU 或卸载别的 App 再回来：回来时重查，不用他退出重进。
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(_uu.refreshApp().catchError((Object _) {})),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } on UuRouteNeedsConfirmation {
      rethrow;
    } on Object catch (e) {
      final unavailable = localized('UU 远程调用现在不可用：');
      _snack(e is PluginUnavailable ? '$unavailable$e' : '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _launch(UuWindow window) async {
    try {
      await _run(() => _uu.launch(widget.hostId, window));
    } on UuRouteNeedsConfirmation {
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const LText('UU 远程不走这台主机的代理或跳板'),
          content: const LText(
            '这台主机的 SSH 经代理或跳板连接。UU 远程用它自己的网络和账号，不会经过这些设置。'
            '如果你要求远控也必须走同一条路线，UU 做不到，请取消。',
          ),
          actions: [
            ShunButton(
              kind: ShunButtonKind.text,
              onPressed: () => Navigator.pop(context, false),
              label: '取消',
            ),
            ShunButton(
              key: const ValueKey('uu-route-accept'),
              onPressed: () => Navigator.pop(context, true),
              label: '用 UU 自己的网络继续',
            ),
          ],
        ),
      );
      if (go == true) {
        await _run(() => _uu.launch(
              widget.hostId,
              window,
              acceptProviderManagedNetwork: true,
            ));
      }
    }
  }

  Future<void> _delete(UuBinding binding) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const LText('删除这条 UU 绑定？'),
        content: const LText('只删本 App 里的这条绑定，UU 远程里的设备不受影响。'),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context, false),
            label: '取消',
          ),
          ShunButton(
            onPressed: () => Navigator.pop(context, true),
            label: '删除',
          ),
        ],
      ),
    );
    if (ok == true) await _run(() => _uu.deleteBinding(binding.id));
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: LText(text)));
  }

  @override
  Widget build(BuildContext context) {
    final uu = ref.watch(uuRemoteProvider);
    final host = uu.entries.where((e) => e.id == widget.hostId).firstOrNull;
    final small = Theme.of(context).textTheme.bodySmall;
    final binding = uu.bindingOf(widget.hostId);
    final pending = uu.pending;
    final waitingHere = pending != null && pending.hostId == widget.hostId;
    final waitingElsewhere = pending != null && !waitingHere;
    final ready = uu.app is UuReady;
    final canSend = ready && !_busy && pending == null;
    // 绑定和小窗要靠回调地址收结果；地址被别的 App 也声明了就不发（全屏不带回调，照常）。
    final canSendWithCallback = canSend && uu.callbackRivals.isEmpty;
    final attempt = uu.attempts[widget.hostId];
    return Scaffold(
      appBar: ShunAppBar(
          title: Text(host == null
              ? localized('UU 远程')
              : '${localized('UU 远程')} · ${host.label}'),
          actions: [
            const HintButton(title: 'UU 远程', message: _limits),
            if (host != null)
              RemoteEntryActions(
                  entry: host,
                  rename: (label) => _uu.renameEntry(host.id, label),
                  delete: () => _uu.deleteEntry(host.id))
          ]),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          UuAppStatusCard(app: uu.app),
          UuCallbackRivalsNote(rivals: uu.callbackRivals),
          const SizedBox(height: 12),
          if (host == null)
            const LText('这条远控连接已删除。')
          else
            ShunSection(children: [
              ShunSectionItem(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const HintTitle(
                      '绑定',
                      hint:
                          '点「在 UU 里选设备」，UU 列出你账号下的 Windows/macOS 电脑，选一台再回来确认。UU 不把设备名告诉第三方 App，所以绑定后只显示绑定时间。',
                    ),
                    if (binding == null)
                      LText('还没绑定', style: small)
                    else if (binding.valid)
                      catalogLine('已绑定，时间：', catalogTime(binding.createdAt),
                          style: small)
                    else
                      LText(
                        'UU 报告这条绑定已失效，要重新绑定',
                        key: const ValueKey('uu-binding-invalid'),
                        style: small,
                      ),
                    if (host.routeWarning != RequestedRoute.systemDefault)
                      LText(
                        'UU 不走这台主机的代理或跳板，用它自己的网络',
                        key: const ValueKey('uu-route-note'),
                        style: small,
                      ),
                    if (waitingElsewhere)
                      LText('另一台主机的 UU 请求还在等回报，先到那里结束等待。', style: small),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (binding != null && binding.valid) ...[
                          ShunButton(
                            key: const ValueKey('uu-launch-fullscreen'),
                            onPressed: canSend
                                ? () => _launch(UuWindow.fullscreen)
                                : null,
                            icon: Icons.fullscreen,
                            label: '全屏远控',
                          ),
                          ShunButton(
                            kind: ShunButtonKind.tonal,
                            key: const ValueKey('uu-launch-pip'),
                            onPressed: canSendWithCallback
                                ? () => _launch(UuWindow.pip)
                                : null,
                            icon: Icons.picture_in_picture_alt_outlined,
                            label: '小窗远控',
                          ),
                        ],
                        ShunButton(
                          kind: binding == null || !binding.valid
                              ? ShunButtonKind.filled
                              : ShunButtonKind.tonal,
                          key: const ValueKey('uu-bind'),
                          onPressed: canSendWithCallback
                              ? () => _run(() => _uu.startBind(widget.hostId))
                              : null,
                          icon: Icons.link,
                          label: binding == null ? '在 UU 里选设备' : '重新绑定',
                        ),
                        if (binding != null)
                          ShunButton(
                            kind: ShunButtonKind.text,
                            key: const ValueKey('uu-delete'),
                            onPressed: _busy ? null : () => _delete(binding),
                            label: '删除绑定',
                          ),
                      ],
                    ),
                  ],
                ),
              )
            ]),
          if (attempt != null || waitingHere)
            ShunSection(children: [
              ShunSectionItem(
                key: const ValueKey('uu-attempt'),
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const LText('最近一次'),
                    const SizedBox(height: 4),
                    if (attempt != null)
                      Text(
                        uuAttemptText(attempt, waiting: waitingHere),
                        key: const ValueKey('uu-attempt-text'),
                      ),
                    if (waitingHere) ...[
                      catalogLine('最多等到：', catalogTime(pending.expiresAt),
                          style: small),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: ShunButton(
                          kind: ShunButtonKind.text,
                          key: const ValueKey('uu-end-waiting'),
                          onPressed: () => _run(_uu.endWaiting),
                          label: '结束等待',
                        ),
                      ),
                    ],
                    if (!waitingHere &&
                        attempt?.code == UuReasons.pipUnsupported &&
                        binding != null &&
                        binding.valid)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: ShunButton(
                          kind: ShunButtonKind.text,
                          key: const ValueKey('uu-retry-fullscreen'),
                          onPressed: canSend
                              ? () => _launch(UuWindow.fullscreen)
                              : null,
                          label: '改用全屏',
                        ),
                      ),
                  ],
                ),
              ),
            ]),
        ],
      ),
    );
  }
}

/// 设置里的总览：手机上的 UU 远程能不能用、证书核对，以及全部绑定（包括主机已被删掉的）。
class UuRemoteSettingsScreen extends ConsumerStatefulWidget {
  const UuRemoteSettingsScreen({super.key});

  @override
  ConsumerState<UuRemoteSettingsScreen> createState() =>
      _UuRemoteSettingsScreenState();
}

class _UuRemoteSettingsScreenState
    extends ConsumerState<UuRemoteSettingsScreen> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    final uu = ref.read(uuRemoteProvider.notifier);
    unawaited(uu.refreshApp().catchError((Object _) {}));
    _lifecycle = AppLifecycleListener(
      onResume: () => unawaited(uu.refreshApp().catchError((Object _) {})),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final uu = ref.watch(uuRemoteProvider);
    final hosts = uu.entries;
    return Scaffold(
      appBar: ShunAppBar(
        title: const LText('UU 远程'),
        actions: [
          // 逐句本地化再拼：拼好的整段在英文表里查不到。
          HintButton(
            title: 'UU 远程',
            message: [
              localized(_limits),
              localized('在首页添加连接时选择 UU 远程，无需 SSH 地址和用户名。'),
            ].join('\n\n'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          UuAppStatusCard(app: uu.app),
          UuCallbackRivalsNote(rivals: uu.callbackRivals),
          if (hosts.isNotEmpty)
            ShunSection(children: [
              for (final entry in hosts)
                RemoteEntryTile(
                  entry: entry,
                  provider: 'UU 远程',
                  onOpen: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => UuRemoteHostScreen(hostId: entry.id),
                    ),
                  ),
                ),
            ]),
          const SizedBox(height: 12),
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => ref.read(uuRemoteProvider.notifier).retryLoad(),
            label: '重新读取本机远控记录',
          ),
        ],
      ),
    );
  }
}

/// 手机上的 UU 远程此刻能不能用，不能用就说为什么、该怎么办；证书要核对时在这里批准。
class UuAppStatusCard extends ConsumerWidget {
  const UuAppStatusCard({super.key, required this.app});
  final UuAppStatus? app;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final small = Theme.of(context).textTheme.bodySmall;
    final controller = ref.read(uuRemoteProvider.notifier);
    final app = this.app;
    // 带包名、版本号的句子拆成「标签：值」，标签按精确表翻，值原样显示——整句交给片段表翻会误伤别的文案。
    List<Widget> others(List<String> handlers) => [
          if (handlers.isNotEmpty) ...[
            catalogLine(
              '另有 App 也声明能打开 uuremote://：',
              handlers.join(', '),
              style: small,
            ),
            LText(
              '本 App 只把请求发给官方包名，不会发给它们。',
              key: const ValueKey('uu-other-handlers'),
              style: small,
            ),
          ],
        ];
    Future<void> approve(String signer) async {
      try {
        await controller.approveSigner(signer);
      } on Object catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: LText('$e')));
        }
      }
    }

    final children = <Widget>[
      ...switch (app) {
        null => [const LinearProgressIndicator()],
        UuPlatformUnsupported() => [const LText('UU 远程联动目前只支持 Android。')],
        UuNotInstalled(:final otherHandlers) => [
            catalogLine('没有装 UU 远程：', UuRemoteProtocol.package,
                key: const ValueKey('uu-not-installed')),
            catalogLine(
              '请从官方渠道（uuyc.163.com 或正规应用商店）安装，最低版本：',
              UuRemoteProtocol.minVersionText,
              style: small,
            ),
            ...others(otherHandlers),
          ],
        UuVersionTooOld(:final versionName) => [
            catalogLine('装着的 UU 远程版本太旧：', versionName ?? '?',
                key: const ValueKey('uu-too-old')),
            catalogLine(
              '跨 App 调用要求的最低版本，请先更新：',
              UuRemoteProtocol.minVersionText,
              style: small,
            ),
          ],
        UuSchemeNotHandled(:final versionName) => [
            catalogLine(
              '装着的 UU 远程不接受跨 App 请求，可能被停用了。版本：',
              versionName ?? '?',
            ),
          ],
        UuSignerUnsupported() => [const LText('这个 UU 远程由多张证书签名，暂不支持。')],
        UuSignerNeedsApproval(:final signer, :final versionName) => [
            catalogLine('版本：', versionName ?? '?', style: small),
            catalogLine('签名证书 SHA-256：', formatDigest(signer), style: small),
            const SizedBox(height: 4),
            const LText(
              '这张证书没核对过。确定是官方渠道（uuyc.163.com、应用商店）装的才批准。',
              key: ValueKey('uu-needs-approval'),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: ShunButton(
                key: const ValueKey('uu-approve'),
                onPressed: () => approve(signer),
                label: '批准这张证书',
              ),
            ),
          ],
        UuSignerChanged(:final approved, :final current) => [
            const LText(
              'UU 远程换了签名证书，可能是重装，也可能是冒牌。核对前不发请求。',
              key: ValueKey('uu-signer-changed'),
            ),
            catalogLine('批准时：', formatDigest(approved), style: small),
            catalogLine('现在：', formatDigest(current), style: small),
            Align(
              alignment: Alignment.centerLeft,
              child: ShunButton(
                kind: ShunButtonKind.tonal,
                key: const ValueKey('uu-approve'),
                onPressed: () => approve(current),
                label: '批准新证书',
              ),
            ),
          ],
        UuReady(:final versionName, :final official, :final otherHandlers) => [
            catalogLine('版本：', versionName ?? '?', style: small),
            LText(
              official ? '签名证书和从官方下载的一致。' : '签名证书是你批准过的那张（还没和官方 APK 核对）。',
              key: const ValueKey('uu-ready'),
              style: small,
            ),
            ...others(otherHandlers),
            if (!official)
              Align(
                alignment: Alignment.centerLeft,
                child: ShunButton(
                  kind: ShunButtonKind.text,
                  onPressed: controller.revokeApproval,
                  label: '撤销批准',
                ),
              ),
          ],
      },
    ];
    return ShunSection(title: '手机上的 UU 远程', children: [
      ShunSectionItem(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      )
    ]);
  }
}

/// 别的 App 也声明了本 App 的 UU 回调地址时的提醒（UUR06）。没有就不占地方。
class UuCallbackRivalsNote extends StatelessWidget {
  const UuCallbackRivalsNote({super.key, required this.rivals});
  final List<String> rivals;

  @override
  Widget build(BuildContext context) {
    if (rivals.isEmpty) return const SizedBox.shrink();
    return ShunSectionItem(
      key: const ValueKey('uu-callback-rivals'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          catalogLine('另有 App 也声明了本 App 的 UU 回调地址：', rivals.join(', ')),
          const SizedBox(height: 4),
          LText(
            'UU 的回报可能被它截走，绑定和小窗远控先不发。卸载它再回来。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// UU 绑定失败的错误码（官方 2.5）。
String uuBindErrorText(String code) => switch (code) {
      UuBindErrors.noDevice => '你的 UU 账号下没有可关联的 Windows/macOS 电脑',
      UuBindErrors.userCancel => '你在 UU 里取消了',
      UuBindErrors.timeout => 'UU 等你登录或加载设备列表超时',
      UuBindErrors.notLogined => 'UU 远程没有登录',
      UuBindErrors.superseded => '这次绑定被 UU 里更新的一次请求取代了',
      UuBindErrors.logout => '等待期间 UU 退出了登录',
      UuBindErrors.internalError => 'UU 远程内部出错',
      uuDiscardedByUser => '你没有保存这次绑定',
      uuCallbackContested => '另有 App 也声明了本 App 的 UU 回调地址，这次返回的设备不可信，没有采用',
      // 未知错误码、本 App 自己的拒收原因：原样显示，不猜含义。
      _ => code,
    };

/// UU 小窗远控的失败原因（官方 3.5）。未知的按连接失败显示，并带上原文。
String uuReasonText(String reason) => switch (reason) {
      UuReasons.busy => 'UU 正在远控别的设备，或在做不能同时进行的事',
      UuReasons.deviceOffline => '目标电脑离线',
      UuReasons.deviceNotFound => '设备不存在、已解绑，或换了 UU 账号：这条绑定已失效，要重新绑定',
      UuReasons.pipUnsupported => '这台手机现在不能用小窗，可以改用全屏',
      UuReasons.loginTimeout => 'UU 登录或首页初始化超时',
      UuReasons.networkUnavailable => '手机没有可用网络',
      UuReasons.notAllowed => '目标电脑没开「允许被控」，或平台不受支持',
      UuReasons.connectTimeout => '连接或等首帧超时',
      UuReasons.connectFailed => '连接失败',
      UuReasons.userCancel => '你取消了',
      UuReasons.invalidRequest => '请求参数不对',
      UuReasons.internalError => 'UU 远程内部出错',
      _ => '连接失败，UU 给的原因本 App 不认识：',
    };

/// 最近一次的结果，已经按当前语言翻好（界面直接用 Text 显示）。
///
/// 故意没有「已连接」：全屏 UU 不回报；小窗的成功只是 UU 那一刻的报告。
/// 时间、错误码原文和句子分开翻再拼：整句带插值交给片段表翻，短片段会误伤别处的文案。
String uuAttemptText(UuAttempt attempt, {required bool waiting}) {
  String t(String source) => localized(source);
  final bind = attempt.kind == UuCallbackKind.bind;
  final code = attempt.code ?? '';
  if (attempt.unconfirmed) {
    // 「10 分钟」是 uuPendingLifetime。
    if (code == uuWaitExpired) {
      return t(bind
          ? '等了 10 分钟 UU 没有回报，这次绑定结果未确认。可以重新发起。'
          : '等了 10 分钟 UU 没有回报，这次小窗结果未确认。可以重新发起。');
    }
    return t(bind
        ? '你结束了等待：这次绑定结果未确认，UU 之后的回报会被忽略。'
        : '你结束了等待：这次小窗结果未确认，UU 之后的回报会被忽略。');
  }
  // 带时间的一行：时间 · 句子（· 附加的原文）。句子单独按精确表翻。
  String line(String source, [String detail = '']) =>
      [catalogTime(attempt.at), t(source) + detail].join(' · ');
  // 不认识的原因后面带上原文：本 App 不猜它的意思。
  final reason = UuRemoteProtocol.controlReasons.contains(code)
      ? t(uuReasonText(code))
      : t(uuReasonText(code)) + code;
  final discarded = code == uuDiscardedByUser;
  final fullscreen = attempt.window == UuWindow.fullscreen;

  return switch ((bind, attempt.phase)) {
    (_, ExternalLaunchPhase.launchFailed) => t('没能打开 UU 远程：') + t(code),
    (true, ExternalLaunchPhase.launchedUnverified) => waiting
        // 官方文档说没登录时 UU 等 180 秒后回报 timeout；真实 UU 4.42.0 实测停在登录页、6 分钟没有任何回报，
        // 所以这里不承诺「最长 3 分钟」，直接告诉用户怎么脱身。
        ? t('已打开 UU 的设备授权页。它停在登录页就不会回报：点「结束等待」，登录好再来。')
        : line('已打开 UU 远程的设备授权页。'),
    (true, ExternalLaunchPhase.providerReportedSuccess) =>
      discarded ? line('UU 返回了一台设备，你没有保存。') : line('UU 返回了一台设备。'),
    (true, ExternalLaunchPhase.providerReportedFailure) =>
      line('绑定没成功：', t(uuBindErrorText(code))),
    (false, ExternalLaunchPhase.launchedUnverified) => fullscreen
        ? line('已交给 UU 远程。全屏模式 UU 不回报结果，连没连上请看 UU 远程。')
        : waiting
            ? line('已交给 UU 远程，等它回报小窗结果。UU 可能先弹窗让你确认，不会自动超时。')
            : line('已交给 UU 远程。'),
    (false, ExternalLaunchPhase.providerReportedSuccess) =>
      line('UU 报告小窗已就绪。这只是 UU 那一刻的报告，不代表现在还连着。'),
    (false, ExternalLaunchPhase.providerReportedFailure) =>
      line('UU 报告小窗远控失败：', reason),
    (_, ExternalLaunchPhase.launching) => t('正在打开 UU 远程…'),
  };
}
