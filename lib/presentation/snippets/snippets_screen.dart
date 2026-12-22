import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../application/app/home_navigation.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../domain/terminal/terminal_paste.dart';
import '../terminal/terminal_paste_sheet.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/localization/localized_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../application/app/fork_features.dart';
import '../../application/app/settings_controller.dart';
import '../../application/connection/session_controller.dart';
import '../../application/vault/vault_controller.dart';
import '../../domain/models/host.dart';
import '../ui/components.dart';
import '../ui/empty_state.dart';
import '../ui/form_gap.dart';

class SnippetsScreen extends ConsumerStatefulWidget {
  const SnippetsScreen({super.key});

  @override
  ConsumerState<SnippetsScreen> createState() => _SnippetsScreenState();
}

class _SnippetsScreenState extends ConsumerState<SnippetsScreen> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final vault = ref.watch(vaultControllerProvider).data;
    final state = ref.watch(sessionControllerProvider);
    final live = state.sessions.where((s) => s.connected).toList();
    final target =
        state.active?.connected == true ? state.active : live.firstOrNull;
    final snippets = vault?.snippets ?? const <CommandSnippet>[];
    final query = _search.text.trim().toLowerCase();
    final visible = query.isEmpty
        ? snippets
        : snippets
            .where((snippet) =>
                snippet.label.toLowerCase().contains(query) ||
                snippet.command.toLowerCase().contains(query))
            .toList();
    final showSearch = snippets.length >= 4 || _search.text.isNotEmpty;
    return SafeArea(
      child: Scaffold(
        appBar: PreferredSize(
          preferredSize: const Size.fromHeight(ShunPageHeader.height),
          child: ShunPageHeader(
            title: localizedOf(context, '命令片段'),
            actions: [
              ShunBarButton(
                key: const ValueKey('snippet-add'),
                tooltip: localized('新建片段'),
                onPressed: () => _edit(context, ref),
                icon: Icons.add,
              ),
            ],
          ),
        ),
        // 编辑时键盘也会压缩背后的页面。目标条不能挤爆剩余高度，列表滚动时仍要看见发送目标。
        body: CustomScrollView(slivers: [
          PinnedHeaderSliver(
              child: ColoredBox(
                  color: prism.SurfaceLevel.page
                      .colorOf(prism.Theme.of(context).colorScheme),
                  child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ShunSection(children: [
                            if (target == null)
                              const ShunSectionItem(
                                  child: LText('当前无活动终端，点片段只复制命令'))
                            else if (live.length == 1)
                              ShunSectionItem(
                                  child: LText('发送到：${target.host.label}'))
                            else
                              ShunListRow(
                                  key: const ValueKey('snippet-target'),
                                  title: '发送到：${_name(target, state)}',
                                  leading: const Icon(Icons.terminal),
                                  chevron: true,
                                  onTap: () => _chooseTarget(
                                      context, ref, state, live, target)),
                          ]),
                          if (showSearch)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: prism.SearchField(
                                key: const ValueKey('snippet-search'),
                                controller: _search,
                                onChanged: (_) => setState(() {}),
                                hintText: localizedOf(context, '搜索命令片段'),
                                fill: prism.SurfaceContext(context)
                                    .raisedSurfaceLevel
                                    .colorOf(
                                        prism.Theme.of(context).colorScheme),
                              ),
                            ),
                        ],
                      )))),
          if (snippets.isEmpty)
            SliverFillRemaining(
                hasScrollBody: false,
                child: EmptyState(
                  icon: Icons.code,
                  title: '还没有命令片段',
                  action: ShunButton(
                    key: const ValueKey('snippet-empty-add'),
                    icon: Icons.add,
                    label: '新建片段',
                    onPressed: () => _edit(context, ref),
                  ),
                ))
          else if (visible.isEmpty)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: EmptyState(
                icon: Icons.search_off,
                title: '没有匹配的命令片段',
              ),
            )
          else
            SliverPadding(
              // 列表从浮动底栏底下滚过去，末尾留出它的高度。
              padding: EdgeInsets.fromLTRB(
                  16, 0, 16, 24 + prism.BottomInsetScope.of(context)),
              sliver: SliverToBoxAdapter(
                child: ShunSection(
                  children: [
                    for (final snippet in visible)
                      ShunListRow(
                        key: ValueKey('snippet-${snippet.id}'),
                        leading: const Icon(Icons.code),
                        title: snippet.label,
                        // 命令原样显示，不翻译；最多两行。不自动回车时标出胶囊。
                        details: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              snippet.command,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontFamily: 'monospace'),
                            ),
                            if (!snippet.autoRun) ...[
                              const SizedBox(height: 4),
                              ShunPill(localizedOf(context, '填入不回车')),
                            ],
                          ],
                        ),
                        onTap: () =>
                            _send(context, ref, snippet, target, state),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (target != null)
                              ShunBarButton(
                                key: ValueKey('snippet-copy-${snippet.id}'),
                                icon: Icons.copy_outlined,
                                tooltip: localizedOf(context, '复制命令'),
                                onPressed: () => _copyCommand(context, snippet),
                              ),
                            ShunPopupMenuButton(
                              key: ValueKey('snippet-actions-${snippet.id}'),
                              // 冻结版 Prism 的菜单项是数据而不是 Widget；保留每条片段自己的菜单定位点。
                              menuKey: ValueKey('delete-snippet-${snippet.id}'),
                              targetBuilder: (open) => ShunBarButton(
                                icon: Icons.more_horiz,
                                tooltip: localizedOf(context, '片段操作'),
                                onPressed: open,
                              ),
                              items: [
                                prism.PopupMenuItem(
                                    label: localizedOf(context, '编辑'),
                                    onPressed: () =>
                                        _edit(context, ref, snippet)),
                                prism.PopupMenuItem(
                                    label: localizedOf(context, '删除'),
                                    danger: true,
                                    onPressed: () =>
                                        _delete(context, ref, snippet)),
                              ],
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
        ]),
      ),
    );
  }

  Future<void> _copyCommand(
      BuildContext context, CommandSnippet snippet) async {
    await Clipboard.setData(ClipboardData(text: snippet.command));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: LText('已复制，没有发送')));
    }
  }

  // 同一台主机的两个 shell 也要能分清。
  String _name(ActiveTerminalSession session, SessionState state) =>
      '${session.host.label} · #${state.sessions.indexOf(session) + 1}';

  Future<void> _chooseTarget(
      BuildContext context,
      WidgetRef ref,
      SessionState state,
      List<ActiveTerminalSession> live,
      ActiveTerminalSession target) async {
    final picked = await showShunSheet<ActiveTerminalSession>(
        context: context,
        builder: (sheet) => SafeArea(
                child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(16),
                    children: [
                  ShunSection(children: [
                    for (final session in live)
                      ShunListRow(
                        key: ValueKey('snippet-target-${session.id}'),
                        title: _name(session, state),
                        localizeTitle: false,
                        selected: session == target,
                        onTap: () => Navigator.pop(sheet, session),
                      ),
                  ]),
                ])));
    if (!context.mounted || picked == null) return;
    _activate(context, ref, picked);
  }

  bool _activate(
      BuildContext context, WidgetRef ref, ActiveTerminalSession target) {
    final controller = ref.read(sessionControllerProvider.notifier);
    final problem = controller.targetProblem(target);
    if (problem != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: LText(TerminalTargetChangedException(problem).toString())));
      return false;
    }
    controller
        .activate(ref.read(sessionControllerProvider).sessions.indexOf(target));
    return true;
  }

  Future<void> _send(
      BuildContext context,
      WidgetRef ref,
      CommandSnippet snippet,
      ActiveTerminalSession? target,
      SessionState state) async {
    if (target == null) {
      await Clipboard.setData(ClipboardData(text: snippet.command));
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: LText('已复制，没有发送')));
      }
      return;
    }
    if (snippet.autoRun) {
      final confirmed = await showShunDialog<bool>(
          context: context,
          builder: (dialog) => ShunAlertDialog(
                title: '确认执行命令',
                content: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      LText('发送到：${_name(target, state)}'),
                      const SizedBox(height: 12),
                      Text(PasteReview.of(snippet.command).text,
                          style: const TextStyle(fontFamily: 'monospace')),
                    ]),
                actions: [
                  ShunButton(
                      label: '取消',
                      kind: ShunButtonKind.text,
                      onPressed: () => Navigator.pop(dialog, false)),
                  ShunButton(
                      key: const ValueKey('snippet-confirm-run'),
                      kind: ShunButtonKind.text,
                      label: '发送并执行',
                      onPressed: () => Navigator.pop(dialog, true)),
                ],
              ));
      if (!context.mounted || confirmed != true) return;
    }
    if (!_activate(context, ref, target)) return;
    ref.read(homeTabProvider.notifier).state = 1;
    await sendTerminalSnippet(context, ref, target, snippet.command,
        enter: snippet.autoRun);
  }

  Future<void> _edit(
    BuildContext context,
    WidgetRef ref, [
    CommandSnippet? snippet,
  ]) async {
    var label = snippet?.label ?? '';
    var command = snippet?.command ?? '';
    var autoRun = snippet?.autoRun ?? true;
    final result = await showShunFormSheet<CommandSnippet>(
      context: context,
      title: snippet == null ? '新建命令片段' : '编辑命令片段',
      builder: (context) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        child: Form(
            child: StatefulBuilder(
          builder: (context, setState) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ShunTextFormField(
                key: const ValueKey('snippet-label'),
                initialValue: snippet?.label,
                onChanged: (value) => label = value,
                autovalidateMode: AutovalidateMode.onUserInteractionIfError,
                validator: (value) => value == null || value.trim().isEmpty
                    ? localizedOf(context, '请填写名称')
                    : null,
                label: '名称',
              ),
              const FormGap(),
              ShunTextFormField(
                key: const ValueKey('snippet-command'),
                initialValue: snippet?.command,
                onChanged: (value) => command = value,
                autovalidateMode: AutovalidateMode.onUserInteractionIfError,
                validator: (value) => value == null || value.trim().isEmpty
                    ? localizedOf(context, '请填写命令')
                    : null,
                minLines: 4,
                maxLines: 10,
                style: const TextStyle(fontFamily: 'monospace'),
                label: '命令',
              ),
              ShunSection(children: [
                ShunSwitchRow(
                  key: const ValueKey('snippet-auto-run'),
                  title: '发送后立即执行',
                  value: autoRun,
                  onChanged: (value) => setState(() => autoRun = value),
                )
              ]),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: ShunButton(
                  key: const ValueKey('snippet-save'),
                  label: '保存',
                  onPressed: () {
                    if (!Form.of(context).validate()) return;
                    Navigator.pop(
                      context,
                      CommandSnippet({
                        ...?snippet?.data,
                        'id': snippet?.id ?? const Uuid().v4(),
                        'label': label.trim(),
                        'command': command,
                        'noAutoRun': !autoRun,
                        'kind': 'snippet',
                      }),
                    );
                  },
                ),
              ),
            ],
          ),
        )),
      ),
    );
    if (result == null || !context.mounted) return;
    await ref.read(vaultControllerProvider.notifier).upsertSnippet(result);
  }

  Future<void> _delete(
    BuildContext context,
    WidgetRef ref,
    CommandSnippet snippet,
  ) async {
    final confirmed = await showShunDialog<bool>(
          context: context,
          builder: (context) => ShunAlertDialog(
            title: '删除命令片段？', destructive: true,
            // 没开自动同步就不说「会传到其他设备」。
            content: LText(
              ref.read(forkFeaturesProvider).cloudSync &&
                      ref.read(settingsControllerProvider).autoSyncEnabled
                  ? '将删除“${snippet.label}”，此操作可通过云端备份传播到其他设备。'
                  : '将删除“${snippet.label}”，删了不能撤销。',
            ),
            actions: [
              ShunButton(
                kind: ShunButtonKind.text,
                onPressed: () => Navigator.pop(context, false),
                label: '取消',
              ),
              ShunButton(
                kind: ShunButtonKind.text,
                key: const ValueKey('confirm-delete-snippet'),
                onPressed: () => Navigator.pop(context, true),
                label: '删除',
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    final controller = ref.read(vaultControllerProvider.notifier);
    await controller.deleteSnippet(snippet.id);
  }
}
