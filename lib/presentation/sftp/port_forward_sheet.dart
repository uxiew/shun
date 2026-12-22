import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/icons/icons.dart' as glyphs;
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/localization/localized_widgets.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../application/connection/port_forward_controller.dart';
import '../../application/connection/session_controller.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../ui/choice_segments.dart';
import '../ui/components.dart';
import '../ui/form_gap.dart';

class PortForwardSheet extends ConsumerStatefulWidget {
  const PortForwardSheet({super.key, required this.session});
  final ActiveTerminalSession session;

  static bool canStartOn(ActiveTerminalSession session) =>
      session.connected && session.sshClient?.isClosed == false;

  @override
  ConsumerState<PortForwardSheet> createState() => _PortForwardSheetState();
}

class _PortForwardSheetState extends ConsumerState<PortForwardSheet> {
  final localPort = TextEditingController(text: '8080');
  final remoteHost = TextEditingController(text: '127.0.0.1');
  final remotePort = TextEditingController(text: '80');
  // 绑定用户选中的连接对象。标签恢复时即使 id 不变，也不能把转发暗中改挂到新连接。
  late ActiveTerminalSession _target = widget.session;
  var kind = ForwardKind.local;
  var busy = false;
  String? startError;

  @override
  void dispose() {
    localPort.dispose();
    remoteHost.dispose();
    remotePort.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final forwards = ref.watch(portForwardControllerProvider);
    // 标签断线、恢复成新连接时会话列表会变：跟着重画，面板开着时断了也能马上变成不可用。
    final sessions = ref.watch(sessionControllerProvider).sessions;
    final targets = sessions.where(PortForwardSheet.canStartOn);
    final live = targets.contains(_target);
    final canChoose = targets.any((s) => s != _target);
    final running = forwards.where((item) => item.running).toList();
    final stopped = forwards.where((item) => !item.running).toList();
    return Padding(
      key: const ValueKey('port-forward-sheet'),
      padding: EdgeInsets.fromLTRB(
        16,
        18,
        16,
        MediaQuery.viewInsetsOf(context).bottom + 18,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Semantics(
                  header: true,
                  child: LText('端口转发',
                      style: prism.AppTextStyle.title2
                          .of(context, emphasized: true)),
                ),
                if (canChoose)
                  Semantics(
                    button: true,
                    label: localizedOf(context, '新建转发的目标主机'),
                    child: InkWell(
                      key: const ValueKey('port-forward-target'),
                      onTap: busy ? null : _chooseTarget,
                      customBorder: prism.AppShape.full,
                      child: ConstrainedBox(
                        constraints:
                            const BoxConstraints(minHeight: 48, minWidth: 48),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          Flexible(
                              child: ShunPill(_targetName(_target, sessions))),
                          const SizedBox(width: 4),
                          ExcludeSemantics(
                            child: glyphs.GlyphIcon(
                              glyphs.Glyphs.picker,
                              size: 16,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ]),
                      ),
                    ),
                  )
                else
                  ShunPill(_target.host.label),
              ],
            ),
            if (!live) ...[
              const SizedBox(height: 10),
              LText(
                key: const ValueKey('port-forward-disconnected'),
                canChoose ? '连接已断开，请切换目标主机' : '连接已断开，开不了新转发。重新连接后再从新连接打开。',
                style: TextStyle(color: colors.error),
              ),
            ],
            const SizedBox(height: 12),
            ChoiceSegments<ForwardKind>(
              segments: const [
                ChoiceSegment(ForwardKind.local, '本地转发',
                    key: ValueKey('port-forward-local')),
                ChoiceSegment(ForwardKind.dynamic, 'SOCKS5',
                    key: ValueKey('port-forward-dynamic')),
              ],
              selected: kind,
              onTap: (value) => setState(() => kind = value),
            ),
            const SizedBox(height: 16),
            ShunTextField(
              key: const ValueKey('port-forward-local-port'),
              controller: localPort,
              keyboardType: TextInputType.number,
              label: '本地端口（0 为自动）',
            ),
            if (kind == ForwardKind.local) ...[
              const FormGap(),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 2,
                    child: ShunTextField(
                      key: const ValueKey('port-forward-remote-host'),
                      controller: remoteHost,
                      label: '远端主机',
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ShunTextField(
                      key: const ValueKey('port-forward-remote-port'),
                      controller: remotePort,
                      keyboardType: TextInputType.number,
                      label: '端口',
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            if (startError != null) ...[
              Semantics(
                liveRegion: true,
                child:
                    LText(startError!, style: TextStyle(color: colors.error)),
              ),
              const SizedBox(height: 8),
            ],
            SizedBox(
              width: double.infinity,
              child: ShunButton(
                key: const ValueKey('port-forward-start'),
                onPressed: live ? _start : null,
                busy: busy,
                icon: Icons.play_arrow,
                label: '启动',
              ),
            ),
            if (running.isNotEmpty)
              ShunSection(
                title: '运行中',
                children: [for (final item in running) _row(item, live: live)],
              ),
            if (stopped.isNotEmpty)
              ShunSection(
                title: '已停止',
                children: [for (final item in stopped) _row(item, live: live)],
              ),
          ],
        ),
      ),
    );
  }

  String _targetName(
      ActiveTerminalSession target, List<ActiveTerminalSession> sessions) {
    final index = sessions.indexOf(target);
    return index < 0
        ? target.host.label
        : '${target.host.label} · #${index + 1}';
  }

  Future<void> _chooseTarget() async {
    final selected = await showShunSheet<ActiveTerminalSession>(
      context: context,
      title: '新建转发的目标主机',
      builder: (sheet) => Consumer(builder: (context, ref, _) {
        final sessions = ref.watch(sessionControllerProvider).sessions;
        final targets = sessions.where(PortForwardSheet.canStartOn);
        return ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          children: [
            ShunSection(children: [
              if (targets.isEmpty)
                const ShunSectionItem(child: LText('没有已连接的 SSH 标签')),
              for (final session in targets)
                ShunListRow(
                  key: ValueKey('port-forward-target-${session.id}'),
                  title: _targetName(session, sessions),
                  localizeTitle: false,
                  subtitle:
                      '${session.host.username}@${session.host.hostname}:${session.host.port}',
                  selected: session == _target,
                  onTap: () => Navigator.pop(sheet, session),
                ),
            ]),
          ],
        );
      }),
    );
    if (!mounted || selected == null || busy) return;
    setState(() {
      _target = selected;
      startError = null;
    });
  }

  Widget _row(ActivePortForward item, {required bool live}) {
    final colors = prism.Theme.of(context).colorScheme;
    final running = item.running;
    final subtitle = [
      if (item.hostLabel != null) item.hostLabel!,
      if (item.endedReason != null) localized(item.endedReason!),
    ].join(' · ');
    // 只有行尾能操作；无动作的卡片不能是一个「不可用的按钮」。
    return ShunSectionItem(
      key: ValueKey(
          'port-forward-${running ? 'running' : 'stopped'}-${item.id}'),
      padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
      child: Row(children: [
        Icon(
          running ? Icons.swap_horiz : Icons.link_off,
          color: running ? colors.success : colors.onSurfaceVariant,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LText(item.describe()),
              if (subtitle.isNotEmpty)
                LText(
                  subtitle,
                  style: prism.AppTextStyle.footnote
                      .of(context)
                      .copyWith(color: colors.onSurfaceVariant),
                ),
            ],
          ),
        ),
        if (running) ...[
          ShunBarButton(
            key: ValueKey('port-forward-copy-${item.id}'),
            tooltip: localized('复制地址'),
            icon: Icons.copy_outlined,
            onPressed: () => _copyEndpoint(item),
          ),
          if (item.kind == ForwardKind.local)
            ShunBarButton(
              key: ValueKey('port-forward-open-${item.id}'),
              tooltip: localized('用浏览器打开'),
              icon: Icons.open_in_browser_outlined,
              onPressed: () => _openInBrowser(item),
            ),
        ] else if (live)
          ShunBarButton(
            key: ValueKey('port-forward-restart-${item.id}'),
            tooltip: localized('重新启动'),
            icon: Icons.refresh,
            onPressed: busy ? null : () => _restart(item),
          ),
        ShunBarButton(
          key: ValueKey(
              'port-forward-${running ? 'stop' : 'remove'}-${item.id}'),
          tooltip: localized(running ? '停止' : '从列表里去掉'),
          icon: running ? Icons.stop_circle_outlined : Icons.clear,
          onPressed: () =>
              ref.read(portForwardControllerProvider.notifier).stop(item.id),
        ),
      ]),
    );
  }

  Future<void> _copyEndpoint(ActivePortForward item) async {
    await Clipboard.setData(ClipboardData(text: '127.0.0.1:${item.localPort}'));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: LText('已复制')));
    }
  }

  Future<void> _openInBrowser(ActivePortForward item) async {
    var launched = false;
    try {
      launched = await launchUrl(
        Uri.http('127.0.0.1:${item.localPort}', '/'),
        mode: LaunchMode.externalApplication,
      );
    } on Object {
      launched = false;
    }
    if (!launched && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: LText('无法打开链接')));
    }
  }

  Future<void> _restart(ActivePortForward item) async {
    if (busy) return;
    final target = _target;
    if (!ref.read(sessionControllerProvider).sessions.contains(target) ||
        !PortForwardSheet.canStartOn(target)) {
      setState(() {});
      return;
    }
    setState(() {
      busy = true;
      startError = null;
    });
    String? failure;
    try {
      final controller = ref.read(portForwardControllerProvider.notifier);
      if (item.kind == ForwardKind.local) {
        await controller.startLocal(
          session: target,
          localPort: item.localPort,
          remoteHost: item.remoteHost ?? '127.0.0.1',
          remotePort: item.remotePort ?? 80,
        );
      } else {
        await controller.startDynamic(
          session: target,
          localPort: item.localPort,
        );
      }
      await controller.stop(item.id);
    } catch (error) {
      failure = '$error';
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      startError = failure;
    });
  }

  Future<void> _start() async {
    if (busy) return;
    final target = _target;
    if (!ref.read(sessionControllerProvider).sessions.contains(target) ||
        !PortForwardSheet.canStartOn(target)) {
      setState(() {});
      return;
    }
    setState(() {
      busy = true;
      startError = null;
    });
    String? failure;
    try {
      final controller = ref.read(portForwardControllerProvider.notifier);
      if (kind == ForwardKind.local) {
        await controller.startLocal(
          session: target,
          localPort: int.tryParse(localPort.text) ?? 0,
          remoteHost: remoteHost.text.trim(),
          remotePort: int.tryParse(remotePort.text) ?? 80,
        );
      } else {
        await controller.startDynamic(
          session: target,
          localPort: int.tryParse(localPort.text) ?? 0,
        );
      }
    } catch (error) {
      failure = '$error';
    }
    if (!mounted) return;
    setState(() {
      busy = false;
      startError = failure;
    });
  }
}
