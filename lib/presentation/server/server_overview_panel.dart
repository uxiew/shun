import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shun/presentation/localization/localized_widgets.dart';

import '../../domain/models/container_overview.dart';
import '../../domain/models/server_stats.dart';
import '../../domain/models/system_management.dart' show DockerContainerState;
import '../../infrastructure/ssh/container_overview_service.dart';
import '../../infrastructure/ssh/server_monitor_service.dart';
import '../../infrastructure/ssh/ssh_lease.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../ui/components.dart';
import 'management_card.dart';
import 'management_style.dart';
import 'server_network_chart.dart';
import 'server_resource_chart.dart';

/// 性能监控面板的「概览」页（R68 + R53）：CPU/内存/磁盘/运行时间、资源趋势、网络吞吐、负载与只读容器概览。
class ServerOverviewPanel extends StatefulWidget {
  const ServerOverviewPanel({
    super.key,
    required this.session,
    this.containerService,
  });

  final ActiveTerminalSession session;
  final ContainerOverviewService? containerService;

  @override
  State<ServerOverviewPanel> createState() => _ServerOverviewPanelState();
}

class _ServerOverviewPanelState extends State<ServerOverviewPanel> {
  late SessionMonitor monitor;
  late final ContainerOverviewService _containers =
      widget.containerService ?? ContainerOverviewService();
  final expanded = <String>{};
  bool _probingContainers = false;
  Object? _containerError;
  int _probeToken = 0;

  ServerStats? get stats => monitor.stats;
  Object? get error => monitor.error;

  @override
  void initState() {
    super.initState();
    monitor = widget.session.monitor ??= SessionMonitor(widget.session);
    monitor.addListener(_updated);
    monitor.start();
    if (_canProbeContainers && monitor.containerOverview == null) {
      unawaited(_refreshContainers());
    }
  }

  @override
  void dispose() {
    _probeToken++;
    monitor.removeListener(_updated);
    super.dispose();
  }

  bool get _canProbeContainers =>
      widget.session.connected &&
      !monitor.stopped &&
      (widget.session.isSsh || widget.containerService != null);

  void _updated() {
    if (mounted) setState(() {});
  }

  Future<void> _poll() {
    if (_canProbeContainers) {
      unawaited(_refreshContainers());
    }
    return monitor.refresh();
  }

  Future<void> _refreshContainers() async {
    if (_probingContainers || !_canProbeContainers) return;
    final token = ++_probeToken;
    setState(() {
      _probingContainers = true;
      _containerError = null;
    });
    try {
      final overview = await _containers.probe(widget.session);
      if (!mounted || token != _probeToken || !widget.session.connected) return;
      setState(() {
        monitor.containerOverview = overview;
        _containerError = null;
      });
    } on ConnectionGone {
      // 会话在探测途中已断开，不伪报正常、不再重试。
    } catch (err) {
      if (!mounted || token != _probeToken) return;
      setState(() => _containerError = err);
    } finally {
      if (mounted && token == _probeToken) {
        setState(() => _probingContainers = false);
      }
    }
  }

  /// 连接断了时顶上那一句。有旧数据就写明是几点读的，免得被当成现在的。
  String _offlineText(ServerStats? value) {
    if (value == null) {
      return localized('连接已断开，读不到数据。重新连接后再从新连接打开。');
    }
    final note = localized('连接已断开，下面是断开前读到的数据。重新连接后再从新连接打开。');
    final at = value.sampledAt;
    return at == null
        ? note
        : '$note (${at.toLocal().toString().substring(11, 19)})';
  }

  void _toggle(String key) => setState(() {
        if (!expanded.remove(key)) expanded.add(key);
      });

  @override
  Widget build(BuildContext context) {
    final value = stats;
    // 连接断了（采样器随之停下）：不再刷新，写明下面是断开前的数。恢复出来的新连接要从新连接重新打开。
    final live = widget.session.connected && !monitor.stopped;
    return CustomScrollView(
      slivers: [
        if (!live)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                key: const ValueKey('monitor-disconnected'),
                _offlineText(value),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ),
        if (value == null && error == null && live)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: CircularProgressIndicator()),
          )
        else if (value == null && !live)
          const SliverToBoxAdapter(child: SizedBox.shrink())
        else if (value == null)
          SliverFillRemaining(
            hasScrollBody: false,
            child: ManagementEmptyState(
              icon: Icons.monitor_heart_outlined,
              title: '无法读取性能数据\n$error',
              action: ShunButton(
                  kind: ShunButtonKind.filled,
                  onPressed: live ? _poll : null,
                  label: '重试'),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
            sliver: SliverList.list(
              children: [
                GridView.count(
                  crossAxisCount:
                      MediaQuery.sizeOf(context).width > 620 ? 4 : 2,
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 1.55,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  children: [
                    _GaugeCard(
                      icon: Icons.speed,
                      onTap: () => _toggle('cpu'),
                      label: 'CPU',
                      percent: value.cpuPercent,
                      detail: '${value.system.cores} 核',
                    ),
                    _GaugeCard(
                      icon: Icons.memory,
                      onTap: () => _toggle('memory'),
                      label: '内存',
                      percent: value.memoryPercent,
                      detail:
                          '${_bytes(value.memoryUsedBytes)} / ${_bytes(value.memoryTotalBytes)}',
                    ),
                    _GaugeCard(
                      icon: Icons.storage_outlined,
                      onTap: () => _toggle('disk'),
                      label: '根分区',
                      percent: value.diskPercent,
                      detail:
                          '${_bytes(value.diskUsedBytes)} / ${_bytes(value.diskTotalBytes)}',
                    ),
                    _GaugeCard(
                      icon: Icons.schedule,
                      label: '运行时间',
                      percent: 0,
                      detail: _uptime(value.uptimeSeconds),
                      showProgress: false,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _animatedDetail(
                    'cpu',
                    _detailCard('CPU', [
                      LText(value.cpuModel.isEmpty ? '暂无详细数据' : value.cpuModel),
                      LText(
                          '${value.cpuArchitecture} · ${value.system.cores} cores · ${value.cpuMHz} MHz'),
                      for (final core in value.corePercents.entries)
                        _usage('CPU ${core.key}', core.value,
                            '${core.value.toStringAsFixed(1)}%'),
                    ])),
                _animatedDetail(
                    'memory',
                    _detailCard('内存与 Swap', [
                      _usage('内存', value.memoryPercent,
                          '${_bytes(value.memoryUsedBytes)} / ${_bytes(value.memoryTotalBytes)}'),
                      LText('可用：${_bytes(value.memoryAvailableBytes)}'),
                      LText('空闲：${_bytes(value.memoryFreeBytes)}'),
                      LText('缓存：${_bytes(value.memoryCacheBytes)}'),
                      _usage(
                          'Swap',
                          value.swapTotalBytes <= 0
                              ? 0
                              : value.swapUsedBytes /
                                  value.swapTotalBytes *
                                  100,
                          '${_bytes(value.swapUsedBytes)} / ${_bytes(value.swapTotalBytes)}'),
                    ])),
                _animatedDetail(
                    'disk',
                    _detailCard('分区与磁盘', [
                      if (value.disks.isEmpty) const LText('暂无详细数据'),
                      for (final disk in value.disks)
                        _usage('${disk.device} → ${disk.mount}', disk.percent,
                            '${_bytes(disk.usedBytes)} / ${_bytes(disk.totalBytes)}'),
                    ])),
                ManagementCard(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const LText(
                          'CPU 与内存趋势',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        ServerResourceChart(
                          samples: List.of(monitor.history),
                          stale: !live,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                ManagementCard(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const LText(
                          '网络吞吐',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: _Metric(
                                icon: Icons.south,
                                label: '接收',
                                value:
                                    '${_bytes(value.networkRxBytesPerSecond.round())}/s',
                                total: value.networkRxBytesTotal,
                              ),
                            ),
                            Expanded(
                              child: _Metric(
                                icon: Icons.north,
                                label: '发送',
                                value:
                                    '${_bytes(value.networkTxBytesPerSecond.round())}/s',
                                total: value.networkTxBytesTotal,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        LText(
                            '当前 TCP 连接数：${value.connectionCount?.toString() ?? '—'}'),
                        const SizedBox(height: 8),
                        ServerNetworkChart(
                          samples: List.of(monitor.history),
                          stale: !live,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                ManagementCard(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: ManagementDetailRow(
                    contentPadding: const EdgeInsets.symmetric(vertical: 10),
                    leading: const Icon(Icons.timeline),
                    title: const LText('系统负载（1 / 5 / 15 分钟）'),
                    subtitle: LText(value.loadAverage
                        .map((item) => item.toStringAsFixed(2))
                        .join('  /  ')),
                    trailing: error == null
                        ? Icon(Icons.circle,
                            color: Theme.of(context).colorScheme.primary,
                            size: 10)
                        : Tooltip(
                            message: '$error',
                            child: const Icon(Icons.warning_amber),
                          ),
                  ),
                ),
                const SizedBox(height: 10),
                _buildContainerOverviewCard(context, live: live),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildContainerOverviewCard(
    BuildContext context, {
    required bool live,
  }) {
    final overview = monitor.containerOverview;
    final colors = Theme.of(context).colorScheme;
    final present = overview?.presentRuntimes ?? const [];
    final containers = overview?.accessibleContainers ?? const [];

    return ManagementCard(
      key: const ValueKey('container-overview-card'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: LText(
                    '容器只读概览',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                if (!live && overview != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: LText(
                      '断开前的数据',
                      key: const ValueKey('container-overview-stale'),
                      style: TextStyle(fontSize: 11, color: colors.error),
                    ),
                  ),
                ShunBarButton(
                  key: const ValueKey('container-overview-refresh'),
                  tooltip: localized('刷新容器概览'),
                  onPressed:
                      _canProbeContainers && !_probingContainers
                          ? _refreshContainers
                          : null,
                  icon: Icons.refresh,
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_probingContainers && overview == null)
              const LText('正在只读探测容器运行时…')
            else if (_containerError != null && overview == null)
              LText(
                '容器探测失败：$_containerError',
                style: TextStyle(color: colors.error),
              )
            else if (overview == null)
              LText(
                live ? '点右上角刷新只读探测容器运行时' : '连接断开前未探测容器运行时',
                style: Theme.of(context).textTheme.bodySmall,
              )
            else if (present.isEmpty)
              LText(
                '未检测到容器运行时',
                style: Theme.of(context).textTheme.bodySmall,
              )
            else ...[
              for (final report in present)
                ManagementDetailRow(
                  key: ValueKey('container-runtime-${report.kind.name}'),
                  contentPadding: const EdgeInsets.symmetric(vertical: 4),
                  leading: const Icon(Icons.view_in_ar_outlined, size: 18),
                  title: Text(
                    report.version.isEmpty
                        ? report.kind.displayName
                        : '${report.kind.displayName} · ${report.version}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: LText(_runtimeSubtitle(report)),
                  trailing: _runtimeBadgeIcon(colors, report),
                ),
              if (containers.isNotEmpty) ...[
                const Divider(height: 16),
                for (final item in containers.take(20))
                  ManagementDetailRow(
                    key: ValueKey(
                      'readonly-container-${item.runtime.name}-${item.id}',
                    ),
                    contentPadding: const EdgeInsets.symmetric(vertical: 4),
                    leading: Icon(
                      Icons.circle,
                      size: 10,
                      color: switch (item.state) {
                        DockerContainerState.running => colors.primary,
                        DockerContainerState.paused => colors.tertiary,
                        DockerContainerState.stopped => colors.outline,
                        DockerContainerState.unknown => colors.onSurfaceVariant,
                      },
                    ),
                    title: Text(
                      '${item.name} (${item.runtime.displayName})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      item.ports.isEmpty
                          ? '${item.image} · ${item.status}'
                          : '${item.image} · ${item.status} · ${item.ports}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  String _runtimeSubtitle(ContainerRuntimeReport report) =>
      switch (report.availability) {
        ContainerRuntimeAvailability.accessible => report.containers.isEmpty
            ? '无容器'
            : '运行 ${report.runningCount} · 暂停 ${report.pausedCount} · 停止 ${report.stoppedCount}',
        ContainerRuntimeAvailability.permissionDenied => '无权限（不用 sudo）',
        ContainerRuntimeAvailability.daemonStopped => '守护进程未运行',
        ContainerRuntimeAvailability.detectedOnly => '仅声明已安装',
        ContainerRuntimeAvailability.failed => '探测失败',
        ContainerRuntimeAvailability.missing => '未安装',
      };

  Widget _runtimeBadgeIcon(ColorScheme colors, ContainerRuntimeReport report) =>
      switch (report.availability) {
        ContainerRuntimeAvailability.accessible => Icon(
            Icons.check_circle_outline,
            size: 16,
            color: colors.primary,
          ),
        ContainerRuntimeAvailability.detectedOnly => Icon(
            Icons.info_outline,
            size: 16,
            color: colors.onSurfaceVariant,
          ),
        ContainerRuntimeAvailability.permissionDenied ||
        ContainerRuntimeAvailability.daemonStopped =>
          Tooltip(
            message: report.problem ?? '',
            child: Icon(
              Icons.lock_outline,
              size: 16,
              color: colors.tertiary,
            ),
          ),
        _ => Tooltip(
            message: report.problem ?? '',
            child: Icon(
              Icons.warning_amber_rounded,
              size: 16,
              color: colors.error,
            ),
          ),
      };

  Widget _animatedDetail(String id, Widget child) =>
      TweenAnimationBuilder<double>(
        key: ValueKey('monitor-$id-details'),
        tween: Tween(begin: 0, end: expanded.contains(id) ? 1 : 0),
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 240),
        curve: Curves.easeInOutCubic,
        builder: (context, factor, _) => ClipRect(
            child: Align(
                alignment: Alignment.topCenter,
                heightFactor: factor,
                child: IgnorePointer(
                    ignoring: !expanded.contains(id),
                    child: Opacity(
                        opacity: factor,
                        child:
                            factor == 0 ? const SizedBox.shrink() : child)))),
      );
}

class _GaugeCard extends StatelessWidget {
  const _GaugeCard({
    required this.icon,
    required this.label,
    required this.percent,
    required this.detail,
    this.showProgress = true,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final double percent;
  final String detail;
  final bool showProgress;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
      onTap: onTap,
      child: ManagementCard(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, size: 18),
                  const SizedBox(width: 6),
                  LText(label,
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  const Spacer(),
                  if (showProgress)
                    LText('${percent.clamp(0, 100).toStringAsFixed(1)}%'),
                ],
              ),
              const Spacer(),
              LText(
                detail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (showProgress) ...[
                const SizedBox(height: 7),
                LinearProgressIndicator(value: percent.clamp(0, 100) / 100),
              ],
            ],
          ),
        ),
      ));
}

Widget _detailCard(String title, List<Widget> children) => ManagementCard(
    child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          LText(title, style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          ...children
        ])));

Widget _usage(String label, double percent, String detail) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      LText(label),
      LText(detail),
      const SizedBox(height: 4),
      LinearProgressIndicator(value: percent.clamp(0, 100) / 100)
    ]));

class _Metric extends StatelessWidget {
  const _Metric(
      {required this.icon,
      required this.label,
      required this.value,
      this.total});

  final IconData icon;
  final String label;
  final String value;
  final int? total;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Icon(icon, size: 20, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 9),
          Expanded(
              child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LText(label, style: Theme.of(context).textTheme.bodySmall),
              FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(value,
                      style: const TextStyle(fontWeight: FontWeight.w600))),
              FittedBox(
                  fit: BoxFit.scaleDown,
                  child: LText(
                      '累计：${total == null ? '—' : formatTrafficBytes(total!)}',
                      style: Theme.of(context).textTheme.bodySmall)),
            ],
          )),
        ],
      );
}

String _bytes(int value) {
  if (value < 1024) return '$value B';
  if (value < 1024 * 1024) return '${(value / 1024).toStringAsFixed(1)} KB';
  if (value < 1024 * 1024 * 1024) {
    return '${(value / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(value / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
}

String _uptime(int seconds) {
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) return '$days 天 $hours 小时';
  return '$hours 小时 $minutes 分钟';
}
