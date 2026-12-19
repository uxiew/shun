import 'dart:io';
import '../../infrastructure/ssh/remote_archive.dart';
import '../../infrastructure/ssh/file_selection.dart';
import '../../infrastructure/ssh/zip_selection.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shun/presentation/localization/localized_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:share_plus/share_plus.dart';

import '../../application/session_controller.dart';
import '../../application/home_navigation.dart';
import '../../application/vault_controller.dart';
import '../../domain/models/host.dart';
import '../widgets/connect_host.dart';
import '../widgets/choice_segments.dart';
import '../../application/settings_controller.dart';
import '../../infrastructure/ssh/android_document_tree_service.dart';
import '../../infrastructure/ssh/sftp_service.dart';
import '../../infrastructure/ssh/ssh_lease.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/storage/picked_files.dart';
import '../ui/components.dart';
import '../widgets/custom_background.dart';
import '../widgets/empty_state.dart';
import '../widgets/sftp_editor.dart';
import '../widgets/sftp_permissions_dialog.dart';
import '../widgets/sftp_transfer_dialogs.dart';

part 'sftp_screen_pane.dart';

class SftpScreen extends ConsumerStatefulWidget {
  const SftpScreen({super.key, this.localService});

  final Future<MountableFileTransferService>? localService;

  @override
  ConsumerState<SftpScreen> createState() => _SftpScreenState();
}

/// 文件页按标签缓存的 SFTP 服务（每个服务记着自己打开的 SFTP 客户端）。
///
/// 文件页在底部导航的 IndexedStack 里一直活着，这张表也一直在。关掉的标签必须从表里删掉：
/// 服务拿着会话，会话拿着它的终端、SSH 客户端，不删就一个都回收不了
/// （R20 资源测试：开关 500 次标签，强制 GC 后 504 个会话全活着，引用链就停在这张表上；原版 Netcatty 就这样）。
@visibleForTesting
class SftpServiceCache {
  final _services = <String, SftpService>{};

  Iterable<String> get sessionIds => _services.keys;

  /// [session] 的服务。断线恢复后标签换了一个新的会话对象，旧服务的 SFTP 客户端属于旧连接，换一个新的。
  SftpService serviceFor(ActiveTerminalSession session) {
    final existing = _services[session.id];
    if (existing != null && identical(existing.session, session)) {
      return existing;
    }
    return _services[session.id] = SftpService(session);
  }

  /// 只留还开着的标签（[open] 是全部标签，连着、断着的都算：暂时断线的标签恢复后还要用）。
  void retainOnly(Iterable<ActiveTerminalSession> open) {
    final ids = {for (final session in open) session.id};
    _services.removeWhere((id, _) => !ids.contains(id));
  }
}

class _SftpScreenState extends ConsumerState<SftpScreen> {
  late final Future<MountableFileTransferService> _localService;
  final _remoteServices = SftpServiceCache();
  var _leftKey = GlobalKey<_SftpPaneState>();
  var _rightKey = GlobalKey<_SftpPaneState>();
  String? _leftSourceId;
  String? _rightSourceId = 'local';
  SftpNavigationRequest? _scheduledNavigation;
  _TransferProgressSnapshot? _transfer;
  TransferCancellationToken? _transferCancellation;
  bool? _paneOverride;
  String? _lastRemote;
  final _clipboard = ValueNotifier<FileSelection?>(null);

  /// 上一帧两栏各用的来源：服务器断线、换代时这一栏会自己换来源或回到根目录，得告诉用户为什么。
  FileTransferService? _shownLeft;
  FileTransferService? _shownRight;

  @override
  void dispose() {
    _transferCancellation?.cancel();
    _clipboard.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _localService = widget.localService ??
        (Platform.isAndroid
            ? AndroidDocumentTreeTransferService.create()
            : LocalFileTransferService.create());
  }

  @override
  Widget build(BuildContext context) {
    final dualPane = _paneOverride ?? MediaQuery.sizeOf(context).width >= 600;
    final transparentHeader =
        hasGlobalCustomBackground(ref.watch(settingsControllerProvider));
    final open = ref.watch(sessionControllerProvider).sessions;
    final sessions = open
        .where((session) => session.isSsh && session.connected)
        .toList(growable: false);
    final navigationRequest = ref.watch(sftpNavigationRequestProvider);
    _remoteServices.retainOnly(open);
    final services = {
      for (final session in sessions)
        session.id: _remoteServices.serviceFor(session),
    };
    return FutureBuilder<MountableFileTransferService>(
      future: _localService,
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const SafeArea(
            child: Center(child: CircularProgressIndicator()),
          );
        }
        final sources = <FileTransferService>[
          for (final session in sessions) services[session.id]!,
          snapshot.data!,
        ];
        final sourceIds = sources.map((source) => source.id).toSet();
        final active = ref.watch(sessionControllerProvider).active;
        final preferred =
            active != null && sourceIds.contains('ssh:${active.id}')
                ? 'ssh:${active.id}'
                : sources.first.id;
        if (!sourceIds.contains(_leftSourceId)) _leftSourceId = preferred;
        if (!sourceIds.contains(_rightSourceId)) _rightSourceId = 'local';
        _scheduleNavigation(navigationRequest, sourceIds);
        final left = sources.firstWhere((source) => source.id == _leftSourceId);
        final right =
            sources.firstWhere((source) => source.id == _rightSourceId);
        _noticeLostSource(_shownLeft, left, sourceIds);
        if (dualPane) _noticeLostSource(_shownRight, right, sourceIds);
        _shownLeft = left;
        _shownRight = right;
        return SafeArea(
          child: Column(
            children: [
              Material(
                key: const ValueKey('sftp-title-bar'),
                color: transparentHeader
                    ? Colors.transparent
                    : Theme.of(context).scaffoldBackgroundColor,
                child: Column(
                  children: [
                    ShunPageHeader(
                      title: localizedOf(context, 'SFTP文件管理'),
                      actions: [
                        ShunBarButton(
                          key: const ValueKey('sftp-pane-mode-toggle'),
                          tooltip: localized(
                            dualPane ? '切换为单栏模式' : '切换为双栏模式',
                          ),
                          onPressed: _transfer == null
                              ? () => setState(() => _paneOverride = !dualPane)
                              : null,
                          icon: dualPane
                              ? Icons.view_column_outlined
                              : Icons.view_stream_outlined,
                        ),
                      ],
                    ),
                    if (sessions.isEmpty)
                      ShunButton(
                          key: const ValueKey('sftp-connect'),
                          label: '连接主机并打开文件',
                          icon: Icons.dns_outlined,
                          kind: ShunButtonKind.tonal,
                          onPressed: _transfer == null ? _connectHost : null),
                    if (_transfer != null)
                      _TransferProgressView(
                        progress: _transfer!,
                        onCancel: _transferCancellation?.cancel,
                      ),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: KeyedSubtree(
                          key: const ValueKey('sftp-left-pane'),
                          child: _SftpPane(
                            key: _leftKey,
                            label: dualPane ? '左侧' : '当前',
                            service: left,
                            single: !dualPane,
                            lastRemote: _lastRemote,
                            onConnect: _connectHost,
                            sources: sources,
                            clipboard: _clipboard,
                            sharedTransferBusy: _transfer != null,
                            onPaste: _paste,
                            onSourceChanged: (id) => _changeSource(true, id),
                            onPhoneMountChanged: _phoneMountChanged,
                            onOpenInTerminal: left.isLocal
                                ? null
                                : (path) => _openInTerminal(left, path),
                            onCopyToOther: dualPane
                                ? (entry) =>
                                    _copy(entry, _leftKey, _rightKey, '右侧')
                                : null,
                          ),
                        ),
                      ),
                      if (dualPane) ...[
                        const SizedBox(width: 4),
                        Expanded(
                          child: KeyedSubtree(
                            key: const ValueKey('sftp-right-pane'),
                            child: _SftpPane(
                              key: _rightKey,
                              label: '右侧',
                              service: right,
                              onConnect: _connectHost,
                              sources: sources,
                              clipboard: _clipboard,
                              sharedTransferBusy: _transfer != null,
                              onPaste: _paste,
                              onSourceChanged: (id) => _changeSource(false, id),
                              onPhoneMountChanged: _phoneMountChanged,
                              onOpenInTerminal: right.isLocal
                                  ? null
                                  : (path) => _openInTerminal(right, path),
                              onCopyToOther: (entry) =>
                                  _copy(entry, _rightKey, _leftKey, '左侧'),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _connectHost() async {
    final vault = await ref.read(vaultControllerProvider.notifier).ready();
    if (!mounted) return;
    final hosts =
        vault.hosts.where((h) => !h.hidden && h.protocol == HostProtocol.ssh);
    final host = await showModalBottomSheet<HostProfile>(
      context: context,
      useSafeArea: true,
      builder: (context) => SafeArea(
          child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          ShunSection(title: '连接主机并打开文件', children: [
            if (hosts.isEmpty)
              ShunListRow(
                  title: '添加连接',
                  leading: const Icon(Icons.add),
                  onTap: () {
                    Navigator.pop(context);
                    ref.read(homeTabProvider.notifier).state = 0;
                  }),
            for (final host in hosts)
              ShunListRow(
                  key: ValueKey('sftp-connect-${host.id}'),
                  title: host.label,
                  localizeTitle: false,
                  subtitle: host.hostname,
                  leading: const Icon(Icons.dns_outlined),
                  onTap: () => Navigator.pop(context, host)),
          ])
        ],
      )),
    );
    if (!mounted || host == null) return;
    final session = await connectHostFromList(context, host);
    if (!mounted || session == null || !session.isSsh) return;
    ref.read(sftpNavigationRequestProvider.notifier).state =
        SftpNavigationRequest(sessionId: session.id);
    ref.read(homeTabProvider.notifier).state = 2;
  }

  void _scheduleNavigation(
    SftpNavigationRequest? request,
    Set<String> sourceIds,
  ) {
    if (request == null || identical(_scheduledNavigation, request)) return;
    final sourceId = 'ssh:${request.sessionId}';
    if (!sourceIds.contains(sourceId)) {
      _scheduledNavigation = request;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(sftpNavigationRequestProvider.notifier).state = null;
        _scheduledNavigation = null;
        _message(request.filePath == null
            ? '打不开这台主机的文件：对应的 SSH 会话已断开'
            : '无法打开 Compose 配置：对应的 SSH 会话已断开');
      });
      return;
    }
    if (_leftSourceId != sourceId) {
      _leftSourceId = sourceId;
      _leftKey = GlobalKey<_SftpPaneState>();
    }
    _scheduledNavigation = request;
    final targetKey = _leftKey;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final pane = targetKey.currentState;
      if (pane == null) {
        _scheduledNavigation = null;
        setState(() {});
        return;
      }
      if (request.filePath case final filePath?) {
        await pane.openRemoteFileLocation(filePath);
      }
      if (!mounted) return;
      ref.read(sftpNavigationRequestProvider.notifier).state = null;
      _scheduledNavigation = null;
    });
  }

  /// 这一栏原来的服务器不是用户自己换掉的：连接断了（来源没了），或者标签恢复成了新连接（同一个来源、
  /// 另一个服务对象）。两种都说一句，不然用户只看到目录快闪了一下。用户自己关的标签不提。
  void _noticeLostSource(
    FileTransferService? before,
    FileTransferService now,
    Set<String> sourceIds,
  ) {
    if (before is! SftpService || identical(before, now)) return;
    if (before.session.closedByUser) return;
    final String message;
    if (now.id == before.id) {
      message = '${before.displayName} 换成了新连接，这一栏从根目录重新打开。旧连接上没做完的操作不会搬到新连接上。';
    } else if (!sourceIds.contains(before.id)) {
      message = '${before.displayName} 的 SSH 连接断开了，这一栏换成了别的来源。重新连接后可以再选回来。';
    } else {
      return; // 用户自己换的来源
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _message(message));
  }

  void _changeSource(bool left, String id) {
    setState(() {
      if (left) {
        if (_leftSourceId?.startsWith('ssh:') == true) {
          _lastRemote = _leftSourceId;
        }
        _leftSourceId = id;
        _leftKey = GlobalKey<_SftpPaneState>();
      } else {
        _rightSourceId = id;
        _rightKey = GlobalKey<_SftpPaneState>();
      }
    });
  }

  void _phoneMountChanged() {
    setState(() {});
    _leftKey.currentState?.resetAfterPhoneMount();
    _rightKey.currentState?.resetAfterPhoneMount();
  }

  void _openInTerminal(FileTransferService service, String path) {
    if (service is! SftpService) return;
    final controller = ref.read(sessionControllerProvider.notifier);
    final sessions = ref.read(sessionControllerProvider).sessions;
    final index = sessions.indexWhere(
      (session) => session.id == service.session.id,
    );
    if (index < 0 || !service.session.connected) {
      _message('无法打开终端：对应的 SSH 会话已断开');
      return;
    }
    final command = sftpTerminalCdCommand(path);
    if (command == null) {
      _message('目录名里有控制字符，不能在终端中打开');
      return;
    }
    try {
      // 按粘贴发，不按打字发：远端开着 bracketed paste 时整条只算一次输入。先发再切标签，
      // 目标换了连接（断线恢复成新 shell）时 pasteInto 抛错，用户留在 SFTP 里看得到为什么。
      controller.pasteInto(service.session, command, enter: true);
      controller.activate(index);
      ref.read(homeTabProvider.notifier).state = 1;
    } catch (error) {
      _message('无法在终端中打开目录：$error');
    }
  }

  Future<void> _copy(
    RemoteEntry entry,
    GlobalKey<_SftpPaneState> sourceKey,
    GlobalKey<_SftpPaneState> targetKey,
    String targetLabel,
  ) async {
    final source = sourceKey.currentState;
    final target = targetKey.currentState;
    if (source == null || target == null || _transfer != null) return;
    await _paste(
        FileSelection(source.service, [entry]), target.service, target.path,
        resumePhoneCopy: true);
  }

  Future<void> _paste(
      FileSelection selection, FileTransferService target, String path,
      {bool resumePhoneCopy = false}) async {
    if (_transfer != null) return;
    if (selection.move) {
      final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
              title: const LText('移动所选文件？'),
              content: Column(mainAxisSize: MainAxisSize.min, children: [
                Text(
                    '${selection.source.displayName} → ${target.displayName}\n${target.displayPath(path)}'),
                const LText('传输并校验成功后删除源文件'),
              ]),
              actions: _confirmActions(context, '移动')));
      if (confirmed != true || !mounted) return;
    }
    if (_transfer != null) return;
    var allowServerDirect = false;
    if (crossesServers(selection.source, target)) {
      final choice = await showDialog<TransferRoute>(
          context: context,
          builder: (context) => AlertDialog(
                title: const LText('在两台服务器之间怎么传？'),
                content: const SingleChildScrollView(
                  child: LText('手机中转：分别按两台服务器各自的连接路线，经手机收发，走手机流量。\n'
                      '服务器直传：让源服务器直接连接目标服务器，不经过手机，也不走你为目标设置的代理或跳板；'
                      '目标的身份由源服务器自己的 known_hosts 核对，需要源服务器能用密钥登录目标。'),
                ),
                actions: [
                  ShunButton(
                    key: const ValueKey('sftp-dialog-cancel'),
                    kind: ShunButtonKind.text,
                    label: '取消',
                    onPressed: () => Navigator.pop(context),
                  ),
                  ShunButton(
                    key: const ValueKey('sftp-route-server-direct'),
                    kind: ShunButtonKind.text,
                    label: '服务器直传',
                    onPressed: () =>
                        Navigator.pop(context, TransferRoute.serverDirect),
                  ),
                  ShunButton(
                    key: const ValueKey('sftp-route-phone-relay'),
                    label: '手机中转',
                    onPressed: () =>
                        Navigator.pop(context, TransferRoute.phoneRelay),
                  ),
                ],
              ));
      if (choice == null || !mounted) return;
      allowServerDirect = choice == TransferRoute.serverDirect;
    }
    // 「传到另一栏」单个文件经手机中转时才可能续传；续不续由用户定（临时文件只按名字认）。
    var resume = false;
    final single =
        selection.entries.length == 1 ? selection.entries.single : null;
    if (resumePhoneCopy &&
        !selection.move &&
        !allowServerDirect &&
        single != null &&
        !single.isDirectory &&
        !sameTransferStorage(selection.source, target)) {
      try {
        final choice = await askResumeDialog(
            context,
            target,
            copyPartialPath(target, path, single.name),
            single.name,
            single.size);
        if (choice == null || !mounted) return;
        resume = choice;
      } catch (error) {
        _message('$error');
        return;
      }
    }
    if (_transfer != null) return;
    final token = TransferCancellationToken();
    _transferCancellation = token;
    final tracker = _TransferProgressTracker(
        title: '${selection.entries.length} → ${target.displayName}',
        totalBytes: null,
        onChanged: (value) {
          if (mounted) setState(() => _transfer = value);
        })
      ..start(preparing: true);
    final remaining = selection.entries.toList();
    selection.source.activeOperations++;
    target.activeOperations++;
    try {
      tracker.setStatus('正在检查服务器传输条件…');
      final plan = await prepareTransferRoute(selection, target, token,
          targetDirectory: path, allowServerDirect: allowServerDirect);
      if (!mounted) return;
      if (plan.relayReason != null) {
        final accepted = await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
                  title: const LText('改用手机中转？'),
                  content: SingleChildScrollView(
                      child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const LText(
                          '服务器直传不可用。直传需要服务器之间可达，并已配置密钥认证和可信主机指纹。手机中转会使用手机流量。'),
                      const SizedBox(height: 12),
                      Text(plan.relayReason!,
                          style: Theme.of(context).textTheme.bodySmall),
                    ],
                  )),
                  actions: _confirmActions(context, '使用手机中转'),
                ));
        if (accepted != true || !mounted) return;
      }
      token.throwIfCancelled();
      if (plan.route == TransferRoute.phoneRelay) {
        tracker.setStatus('正在计算文件大小…');
        var total = 0;
        for (final entry in selection.entries) {
          total += await calculateTransferSize(selection.source, entry,
              cancellationToken: token);
        }
        tracker.setTotalBytes(total);
        tracker.setStatus('通过手机传输中…');
      }
      await transferSelection(selection, target, path,
          route: plan.route,
          resumePhoneCopy: resume,
          cancellationToken: token,
          onStatus: tracker.setStatus,
          onProgress: tracker.update, onCompleted: (entry) {
        remaining.remove(entry);
        tracker.setStatus(
            '已完成 ${selection.entries.length - remaining.length}/${selection.entries.length}');
        if (mounted &&
            identical(_clipboard.value, selection) &&
            selection.move &&
            remaining.isEmpty) {
          _clipboard.value = null;
        }
      });
      tracker.finish();
      _message('批量操作完成');
    } on TransferCancelledException {
      _message('已取消：正在传的那一项没有放到目标位置，已经传完的保留。');
    } catch (e) {
      _message('批量操作未完成：$e');
    } finally {
      selection.source.activeOperations--;
      target.activeOperations--;
      if (mounted) {
        if (selection.move &&
            remaining.isNotEmpty &&
            identical(_clipboard.value, selection)) {
          _clipboard.value =
              FileSelection(selection.source, remaining, move: true);
        }
        _transferCancellation = null;
        setState(() => _transfer = null);
        await _leftKey.currentState?.refresh();
        await _rightKey.currentState?.refresh();
      }
    }
  }

  void _message(String value) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: LText(value)));
    }
  }
}
