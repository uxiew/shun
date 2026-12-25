import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../../domain/models/server_stats.dart';
import '../localization/localized_widgets.dart';

/// R53：主机 CPU 与内存近 3 分钟趋势曲线（基于本代连接真实采样时间戳，不插值、不跨代拼接）。
///
/// 按住横滑时冻结当前时间轴快照，松手后恢复实时刷新；连接断开后变淡并标出「断开前的数据」。
class ServerResourceChart extends StatefulWidget {
  const ServerResourceChart({
    super.key,
    required this.samples,
    this.stale = false,
  });

  final List<ServerStats> samples;
  final bool stale;

  @override
  State<ServerResourceChart> createState() => _ServerResourceChartState();
}

class _ServerResourceChartState extends State<ServerResourceChart> {
  int? _pointer;
  double? _fraction;
  List<ServerStats>? _heldSamples;

  void _finish() => setState(() {
        _pointer = null;
        _fraction = null;
        _heldSamples = null;
      });

  @override
  Widget build(BuildContext context) {
    final timeline = _ResourceTimeline(_heldSamples ?? widget.samples);
    final colors = Theme.of(context).colorScheme;
    if (timeline.samples.isEmpty) {
      return const SizedBox(
        height: 140,
        child: Center(child: LText('暂无详细数据')),
      );
    }
    final selected = _fraction == null ? null : timeline.nearest(_fraction!);
    final dim = widget.stale ? .45 : 1.0;
    final cpuColor = colors.primary.withValues(alpha: dim);
    final memColor = colors.tertiary.withValues(alpha: dim);

    final plot = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            void position(Offset point) {
              if (width > 0) _fraction = (point.dx / width).clamp(0, 1);
            }

            final tooltipWidth = math.min(184.0, width);
            final pointX =
                selected == null ? 0.0 : timeline.x(selected) * width;
            final tooltipLeft =
                (pointX > width / 2 ? pointX - tooltipWidth - 8 : pointX + 8)
                    .clamp(0.0, math.max(0.0, width - tooltipWidth))
                    .toDouble();
            return Listener(
              key: const ValueKey('resource-chart-touch-area'),
              behavior: HitTestBehavior.opaque,
              onPointerDown: (event) {
                if (_pointer != null) return;
                setState(() {
                  _pointer = event.pointer;
                  _heldSamples = List.of(widget.samples);
                  position(event.localPosition);
                });
              },
              onPointerMove: (event) {
                if (event.pointer == _pointer) {
                  setState(() => position(event.localPosition));
                }
              },
              onPointerUp: (event) {
                if (event.pointer == _pointer) _finish();
              },
              onPointerCancel: (event) {
                if (event.pointer == _pointer) _finish();
              },
              child: GestureDetector(
                onHorizontalDragStart: (_) {},
                onHorizontalDragUpdate: (_) {},
                child: SizedBox(
                  height: 140,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: _ResourcePlot(
                            timeline,
                            selected,
                            cpuColor,
                            memColor,
                            colors.onSurfaceVariant,
                            colors.outlineVariant,
                          ),
                        ),
                      ),
                      if (selected != null)
                        Positioned(
                          left: tooltipLeft,
                          top: 4,
                          width: tooltipWidth,
                          child: IgnorePointer(
                            child: Material(
                              key: const ValueKey('resource-chart-tooltip'),
                              color: colors.inverseSurface,
                              shape: prism.AppShape.sm,
                              child: Padding(
                                padding: const EdgeInsets.all(8),
                                child: DefaultTextStyle(
                                  style: TextStyle(
                                    color: colors.onInverseSurface,
                                    fontSize: 12,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        _formatTime(selected.sampledAt!),
                                        key: const ValueKey(
                                          'resource-selected-time',
                                        ),
                                      ),
                                      const SizedBox(height: 3),
                                      _reading(
                                        'CPU',
                                        selected.cpuPercent,
                                        const ValueKey('resource-selected-cpu'),
                                      ),
                                      _reading(
                                        '内存',
                                        selected.memoryPercent,
                                        const ValueKey(
                                          'resource-selected-memory',
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 4),
        Row(
          key: const ValueKey('resource-time-axis'),
          children: [
            for (var i = 0; i < 3; i++)
              Expanded(
                child: Align(
                  alignment: i == 0
                      ? Alignment.centerLeft
                      : i == 2
                          ? Alignment.centerRight
                          : Alignment.center,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      _formatTime(
                        timeline.start.add(Duration(seconds: i * 90)),
                      ),
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 16,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _legend('CPU', cpuColor, const ValueKey('resource-legend-cpu')),
            _legend('内存', memColor, const ValueKey('resource-legend-memory')),
            if (widget.stale)
              LText(
                '断开前的数据',
                key: const ValueKey('resource-chart-stale'),
                style: TextStyle(fontSize: 11, color: colors.error),
              ),
          ],
        ),
      ],
    );

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: ShapeDecoration(
        color: prism.SurfaceContext(context)
            .raisedSurfaceLevel
            .colorOf(prism.Theme.of(context).colorScheme),
        shape: prism.AppShape.md,
      ),
      child: plot,
    );
  }

  Widget _legend(String label, Color color, Key key) => Row(
        key: key,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 14,
            height: 3,
            decoration: BoxDecoration(
              color: color,
              borderRadius: prism.AppRadius.full,
            ),
          ),
          const SizedBox(width: 6),
          LText(label),
        ],
      );

  Widget _reading(String label, double percent, Key key) => FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            LText(label),
            const SizedBox(width: 8),
            Text('${percent.clamp(0, 100).toStringAsFixed(1)}%', key: key),
          ],
        ),
      );
}

class _ResourceTimeline {
  _ResourceTimeline(List<ServerStats> source) {
    final dated = source.where((s) => s.sampledAt != null).toList();
    end = dated.isEmpty
        ? DateTime.fromMillisecondsSinceEpoch(0)
        : dated.last.sampledAt!;
    start = end.subtract(const Duration(minutes: 3));
    samples = dated
        .where(
          (s) => !s.sampledAt!.isBefore(start) && !s.sampledAt!.isAfter(end),
        )
        .toList()
      ..sort((a, b) => a.sampledAt!.compareTo(b.sampledAt!));
  }

  late final DateTime end;
  late final DateTime start;
  late final List<ServerStats> samples;

  double x(ServerStats sample) =>
      (sample.sampledAt!.difference(start).inMilliseconds / 180000).clamp(0, 1);

  ServerStats nearest(double fraction) => samples.reduce(
        (a, b) => (x(a) - fraction).abs() <= (x(b) - fraction).abs() ? a : b,
      );
}

class _ResourcePlot extends CustomPainter {
  _ResourcePlot(
    this.timeline,
    this.selected,
    this.cpuColor,
    this.memColor,
    this.textColor,
    this.gridColor,
  );

  final _ResourceTimeline timeline;
  final ServerStats? selected;
  final Color cpuColor;
  final Color memColor;
  final Color textColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height < 24) return;
    final chart = Rect.fromLTRB(0, 4, size.width, size.height - 4);
    Offset point(ServerStats sample, bool cpu) {
      final pct = (cpu ? sample.cpuPercent : sample.memoryPercent).clamp(
        0.0,
        100.0,
      );
      return Offset(
        timeline.x(sample) * chart.width,
        chart.bottom - (pct / 100.0) * chart.height,
      );
    }

    for (var i = 0; i < 3; i++) {
      final y = chart.top + chart.height * i / 2;
      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y),
        Paint()..color = gridColor,
      );
      final x = chart.width * i / 2;
      canvas.drawLine(
        Offset(x, chart.top),
        Offset(x, chart.bottom),
        Paint()..color = gridColor,
      );
    }
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    if (selected != null) {
      final x = timeline.x(selected!) * chart.width;
      canvas.drawLine(
        Offset(x, chart.top),
        Offset(x, chart.bottom),
        Paint()
          ..color = textColor
          ..strokeWidth = 1,
      );
    }
    for (final cpu in [true, false]) {
      final path = Path();
      for (var i = 0; i < timeline.samples.length; i++) {
        final p = point(timeline.samples[i], cpu);
        if (i == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      final color = cpu ? cpuColor : memColor;
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      if (timeline.samples.length == 1 || selected != null) {
        canvas.drawCircle(
          point(selected ?? timeline.samples.single, cpu),
          3,
          Paint()..color = color,
        );
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ResourcePlot oldDelegate) => true;
}

String _formatTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}
