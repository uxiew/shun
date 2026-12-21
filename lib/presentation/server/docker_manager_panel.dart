import 'package:flutter/material.dart';
import 'package:shun/presentation/localization/localized_widgets.dart';

import '../../domain/models/system_management.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/ssh/system_management_service.dart';
import '../ui/choice_segments.dart';
import '../ui/components.dart';
import 'docker_compose_panel.dart';
import 'docker_image_badge.dart';
import 'management_card.dart';
import 'management_filter_chip.dart';
import 'management_style.dart';
import 'sudo_prompt.dart';

enum _ContainerFilter { all, running, stopped, paused }

class DockerManagerPanel extends StatefulWidget {
  const DockerManagerPanel({
    super.key,
    required this.session,
    required this.service,
    required this.onOpenTerminal,
    required this.onOpenConfig,
  });

  final ActiveTerminalSession session;
  final SystemManagementService service;
  final Future<void> Function(String label, String command) onOpenTerminal;
  final ValueChanged<String> onOpenConfig;

  @override
  State<DockerManagerPanel> createState() => _DockerManagerPanelState();
}

class _DockerManagerPanelState extends State<DockerManagerPanel> {
  var _subTab = 0;
  final _containerSearch = TextEditingController();
  final _imageSearch = TextEditingController();
  List<DockerContainerInfo> _containers = const [];
  List<DockerImageInfo> _images = const [];
  _ContainerFilter _filter = _ContainerFilter.all;
  final _busy = <String>{};
  bool _loading = true;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _containerSearch.addListener(_rebuild);
    _imageSearch.addListener(_rebuild);
    _refresh();
  }

  @override
  void dispose() {
    _containerSearch
      ..removeListener(_rebuild)
      ..dispose();
    _imageSearch
      ..removeListener(_rebuild)
      ..dispose();
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    setState(() => _loading = true);
    try {
      final (containers, images) = await _withSudo(() async => (
            await widget.service.listDockerContainers(widget.session),
            await widget.service.listDockerImages(widget.session),
          ));
      if (!mounted) return;
      setState(() {
        _containers = containers;
        _images = images;
        _error = null;
      });
    } catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Docker 和 Compose 共用一份 sudo 同意（见 [SystemManagementService.setDockerSudoPassword]）。
  Future<T> _withSudo<T>(Future<T> Function() action) => runWithSudo(
        context,
        action,
        (password) =>
            widget.service.setDockerSudoPassword(widget.session, password),
      );

  List<DockerContainerInfo> get _visibleContainers {
    final query = _containerSearch.text.trim().toLowerCase();
    return _containers.where((container) {
      final stateMatches = switch (_filter) {
        _ContainerFilter.all => true,
        _ContainerFilter.running =>
          container.state == DockerContainerState.running,
        _ContainerFilter.stopped =>
          container.state == DockerContainerState.stopped,
        _ContainerFilter.paused =>
          container.state == DockerContainerState.paused,
      };
      if (!stateMatches) return false;
      if (query.isEmpty) return true;
      return container.name.toLowerCase().contains(query) ||
          container.image.toLowerCase().contains(query) ||
          container.id.toLowerCase().contains(query);
    }).toList(growable: false);
  }

  List<DockerImageInfo> get _visibleImages {
    final query = _imageSearch.text.trim().toLowerCase();
    if (query.isEmpty) return _images;
    return _images
        .where(
          (image) =>
              image.name.toLowerCase().contains(query) ||
              image.id.toLowerCase().contains(query) ||
              image.digest.toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  Future<void> _containerAction(
    DockerContainerInfo container,
    DockerContainerAction action,
  ) async {
    // 会中断服务的都先问：手机上误触很常见。启动、恢复不中断什么，不问。
    final confirmation = switch (action) {
      DockerContainerAction.kill => (
          title: '强制停止容器？',
          message: '${container.name} 将立即被 kill。',
          action: '强杀',
          destructive: true,
        ),
      DockerContainerAction.remove => (
          title: '删除容器？',
          message: '${container.name} 将被强制删除，此操作无法撤销。',
          action: '删除',
          destructive: true,
        ),
      DockerContainerAction.stop => (
          title: '停止容器？',
          message: '${container.name}\n里面的服务会停止。',
          action: '停止',
          destructive: true,
        ),
      DockerContainerAction.restart => (
          title: '重启容器？',
          message: '${container.name}\n会先停止再启动，期间服务中断。',
          action: '重启',
          destructive: false,
        ),
      DockerContainerAction.pause => (
          title: '暂停容器？',
          message: '${container.name}\n里面的进程全部冻结，恢复之前不响应。',
          action: '暂停',
          destructive: false,
        ),
      DockerContainerAction.start || DockerContainerAction.unpause => null,
    };
    if (confirmation != null) {
      final confirmed = await _confirm(
        confirmation.title,
        confirmation.message,
        confirmation.action,
        destructive: confirmation.destructive,
      );
      if (!confirmed) return;
    }
    await _runBusy(
      container.id,
      () => widget.service.dockerContainerAction(
        widget.session,
        container.id,
        action,
      ),
    );
  }

  Future<void> _removeImage(DockerImageInfo image) async {
    final confirmed = await _confirm(
      '删除镜像？',
      '${image.name}\n${image.shortId}',
      '删除',
      destructive: true,
    );
    if (!confirmed) return;
    await _runBusy(
      image.id,
      () => widget.service.removeDockerImage(widget.session, image.id),
    );
  }

  Future<void> _pullImage() async {
    final controller = TextEditingController();
    final reference = await showShunDialog<String>(
      context: context,
      builder: (context) => ShunAlertDialog(
        hasFields: true,
        title: '拉取镜像',
        content: ShunTextField(
          controller: controller,
          autofocus: true,
          label: '镜像',
          hintText: '例如 nginx:latest',
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context),
            label: '取消',
          ),
          ShunButton(
            kind: ShunButtonKind.filled,
            onPressed: () => Navigator.pop(context, controller.text),
            label: '拉取',
          ),
        ],
      ),
    );
    controller.dispose();
    if (reference == null || reference.trim().isEmpty) return;
    await _runBusy(
      'pull',
      () => widget.service.pullDockerImage(widget.session, reference),
    );
  }

  Future<void> _runBusy(
    String id,
    Future<void> Function() action,
  ) async {
    setState(() => _busy.add(id));
    try {
      await _withSudo(action);
      await _refresh();
    } on SudoDeclined {
      // 用户不要 sudo：什么都没做，不算失败。
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: LText('$error')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  Future<bool> _confirm(
    String title,
    String message,
    String action, {
    bool destructive = false,
  }) async =>
      await showShunDialog<bool>(
        context: context,
        builder: (context) => ShunAlertDialog(
          title: title,
          destructive: destructive,
          content: LText(message),
          actions: [
            ShunButton(
              kind: ShunButtonKind.text,
              onPressed: () => Navigator.pop(context, false),
              label: '取消',
            ),
            ShunButton(
              kind: ShunButtonKind.filled,
              onPressed: () => Navigator.pop(context, true),
              label: action,
            ),
          ],
        ),
      ) ??
      false;

  @override
  Widget build(BuildContext context) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 2),
            child: Row(
              children: [
                Expanded(
                  // 这一层用分段胶囊切换（R68 + R91）：只响应点按，不抢外层服务器面板的左右横滑。
                  child: ChoiceSegments<int>(
                    segments: [
                      ChoiceSegment(0, '容器 (${_containers.length})'),
                      ChoiceSegment(1, '镜像 (${_images.length})'),
                      const ChoiceSegment(2, 'Compose'),
                    ],
                    selected: _subTab,
                    onTap: (index) => setState(() => _subTab = index),
                  ),
                ),
                const SizedBox(width: 6),
                ShunBarButton(
                  tooltip: localized('刷新 Docker'),
                  onPressed: _loading ? null : _refresh,
                  icon: Icons.refresh,
                ),
              ],
            ),
          ),
          if (_loading) const LinearProgressIndicator(minHeight: 2),
          if (_error != null)
            ManagementNoticeBanner(
              message: 'Docker 读取失败：$_error',
              onRetry: _refresh,
            ),
          Expanded(
            child: switch (_subTab) {
              0 => _buildContainers(),
              1 => _buildImages(),
              _ => DockerComposePanel(
                  session: widget.session,
                  service: widget.service,
                  onOpenTerminal: widget.onOpenTerminal,
                  onOpenConfig: widget.onOpenConfig,
                ),
            },
          ),
        ],
      );

  Widget _buildContainers() {
    final values = _visibleContainers;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: ShunTextField(
            controller: _containerSearch,
            isDense: true,
            prefixIcon: const Icon(Icons.search),
            hintText: '搜索名称、镜像或容器 ID',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Wrap(
            spacing: 6,
            children: [
              _filterChip('全部', _ContainerFilter.all),
              _filterChip('运行中', _ContainerFilter.running),
              _filterChip('已停止', _ContainerFilter.stopped),
              _filterChip('已暂停', _ContainerFilter.paused),
            ],
          ),
        ),
        Expanded(
          child: values.isEmpty && !_loading
              ? const ManagementEmptyState(
                  icon: Icons.view_in_ar_outlined, title: '没有符合条件的容器')
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 2, 8, 20),
                  itemCount: values.length,
                  itemBuilder: (context, index) {
                    final container = values[index];
                    return _ContainerCard(
                      container: container,
                      busy: _busy.contains(container.id),
                      onAction: _containerAction,
                      onShell: () => widget.onOpenTerminal(
                        'Docker: ${container.name}',
                        widget.service.dockerShellCommand(
                          widget.session,
                          container.id,
                        ),
                      ),
                      onLogs: () => widget.onOpenTerminal(
                        'Logs: ${container.name}',
                        widget.service.dockerLogsCommand(
                          widget.session,
                          container.id,
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _filterChip(String label, _ContainerFilter value) =>
      ManagementFilterChip(
        label: label,
        selected: _filter == value,
        onSelected: () => setState(() => _filter = value),
      );

  Widget _buildImages() {
    final values = _visibleImages;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Row(
            children: [
              Expanded(
                child: ShunTextField(
                  controller: _imageSearch,
                  isDense: true,
                  prefixIcon: const Icon(Icons.search),
                  hintText: '搜索镜像名称、ID 或 digest',
                ),
              ),
              const SizedBox(width: 8),
              ShunButton(
                onPressed: _busy.contains('pull') ? null : _pullImage,
                icon: Icons.download,
                label: '拉取',
              ),
            ],
          ),
        ),
        Expanded(
          child: values.isEmpty && !_loading
              ? const ManagementEmptyState(
                  icon: Icons.layers_outlined, title: '没有符合条件的镜像')
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(8, 2, 8, 20),
                  itemCount: values.length,
                  itemBuilder: (context, index) {
                    final image = values[index];
                    return ManagementCard(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: ManagementDetailRow(
                        contentPadding:
                            const EdgeInsets.symmetric(vertical: 10),
                        leading: DockerImageBadge(imageName: image.name),
                        title: LText(
                          image.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: LText(
                          '${image.shortId} · ${image.size}\n${image.createdAt}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: _busy.contains(image.id)
                            ? const SizedBox.square(
                                dimension: 22,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : IconButton(
                                tooltip: localized('删除镜像'),
                                onPressed: () => _removeImage(image),
                                icon: const Icon(Icons.delete_outline),
                              ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _ContainerCard extends StatelessWidget {
  const _ContainerCard({
    required this.container,
    required this.busy,
    required this.onAction,
    required this.onShell,
    required this.onLogs,
  });

  final DockerContainerInfo container;
  final bool busy;
  final Future<void> Function(DockerContainerInfo, DockerContainerAction)
      onAction;
  final VoidCallback onShell;
  final VoidCallback onLogs;

  @override
  Widget build(BuildContext context) => ManagementCard(
        child: Column(
          children: [
            ManagementExpandableTile(
              leading: DockerImageBadge(imageName: container.image),
              title: LText(
                container.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: LText(
                '${container.image} · ${container.shortId}\n${container.status}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: busy
                  ? const SizedBox.square(
                      dimension: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : _StateDot(state: container.state),
              childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              children: [
                if (container.ports.isNotEmpty)
                  ManagementDetailRow(
                    leading: const Icon(Icons.lan_outlined),
                    title: const LText('端口'),
                    subtitle: LText(container.ports),
                  )
                else
                  const ManagementDetailRow(
                    leading: Icon(Icons.lan_outlined),
                    title: LText('没有公开端口'),
                  ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 2,
                children: [
                  if (container.state == DockerContainerState.stopped)
                    _actionButton(
                      '启动',
                      Icons.play_arrow,
                      DockerContainerAction.start,
                    ),
                  if (container.state == DockerContainerState.running) ...[
                    _actionButton(
                      '停止',
                      Icons.stop,
                      DockerContainerAction.stop,
                    ),
                    _actionButton(
                      '重启',
                      Icons.restart_alt,
                      DockerContainerAction.restart,
                    ),
                    _actionButton(
                      '暂停',
                      Icons.pause,
                      DockerContainerAction.pause,
                    ),
                  ],
                  if (container.state == DockerContainerState.paused) ...[
                    _actionButton(
                      '恢复',
                      Icons.play_arrow,
                      DockerContainerAction.unpause,
                    ),
                    _actionButton(
                      '停止',
                      Icons.stop,
                      DockerContainerAction.stop,
                    ),
                  ],
                  IconButton(
                    tooltip: localized('进入容器终端'),
                    onPressed:
                        busy || container.state == DockerContainerState.stopped
                            ? null
                            : onShell,
                    icon: const Icon(Icons.terminal),
                  ),
                  IconButton(
                    tooltip: localized('查看实时日志'),
                    onPressed: busy ? null : onLogs,
                    icon: const Icon(Icons.article_outlined),
                  ),
                  IconButton(
                    tooltip: localized('强杀'),
                    onPressed:
                        busy || container.state == DockerContainerState.stopped
                            ? null
                            : () => onAction(
                                  container,
                                  DockerContainerAction.kill,
                                ),
                    icon: const Icon(Icons.dangerous_outlined),
                  ),
                  IconButton(
                    tooltip: localized('删除'),
                    onPressed: busy
                        ? null
                        : () => onAction(
                              container,
                              DockerContainerAction.remove,
                            ),
                    icon: const Icon(Icons.delete_outline),
                  ),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _actionButton(
    String tooltip,
    IconData icon,
    DockerContainerAction action,
  ) =>
      IconButton(
        tooltip: tooltip,
        onPressed: busy ? null : () => onAction(container, action),
        icon: Icon(icon),
      );
}

class _StateDot extends StatelessWidget {
  const _StateDot({required this.state});

  final DockerContainerState state;

  @override
  Widget build(BuildContext context) {
    // 状态色跟主题走（R91）：深浅色下都有对比度，不再写死绿 / 灰。
    final scheme = Theme.of(context).colorScheme;
    final (label, color) = switch (state) {
      DockerContainerState.running => ('运行中', scheme.primary),
      DockerContainerState.paused => ('已暂停', scheme.tertiary),
      DockerContainerState.stopped => ('已停止', scheme.outline),
      DockerContainerState.unknown => ('未知', scheme.onSurfaceVariant),
    };
    return Tooltip(
      message: label,
      child: Icon(Icons.circle, size: 12, color: color),
    );
  }
}
