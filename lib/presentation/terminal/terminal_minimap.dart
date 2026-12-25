import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';

@immutable
class TerminalMinimapLine {
  const TerminalMinimapLine({
    required this.indent,
    required this.length,
    this.isAlert = false,
    this.isPrompt = false,
  });

  /// 归一化行首缩进比例 [0.0, 0.75]。
  final double indent;

  /// 归一化非空文本长度比例 [0.0, 1.0]。
  final double length;

  /// 含常见错误/告警字样时用警示色点亮该行缩略条。
  final bool isAlert;

  /// 含常见 shell 提示符前缀时用主色标记命令锚点。
  final bool isPrompt;
}

@immutable
class TerminalMinimapSnapshot {
  const TerminalMinimapSnapshot({
    required this.lines,
    required this.totalRows,
    required this.visibleRows,
    required this.viewportTopRow,
    required this.isAlternateScreen,
  });

  static const empty = TerminalMinimapSnapshot(
    lines: <TerminalMinimapLine>[],
    totalRows: 24,
    visibleRows: 24,
    viewportTopRow: 0,
    isAlternateScreen: false,
  );

  final List<TerminalMinimapLine> lines;
  final int totalRows;
  final int visibleRows;
  final int viewportTopRow;
  final bool isAlternateScreen;

  bool get canScroll => !isAlternateScreen && totalRows > visibleRows;
}

final _alertPattern = RegExp(
  r'\b(?:error|fatal|failed|exception|panic|denied)\b',
  caseSensitive: false,
);
final _promptPattern = RegExp(r'^(?:\S+@\S+[^$#%]*[$#%]|[$#%❯➜]\s+\S)');

TerminalMinimapSnapshot buildTerminalMinimapSnapshot({
  required List<String> sampleTexts,
  required int totalRows,
  required int visibleRows,
  required int viewportTopRow,
  required bool isAlternateScreen,
  int referenceColumns = 80,
}) {
  final cols = math.max(20, referenceColumns);
  final safeVisible = math.max(1, visibleRows);
  final safeTotal = math.max(safeVisible, totalRows);
  final maxOffset = math.max(0, safeTotal - safeVisible);
  final safeOffset = viewportTopRow.clamp(0, maxOffset);

  final lines = <TerminalMinimapLine>[];
  for (final raw in sampleTexts) {
    final trimmedRight = raw.trimRight();
    if (trimmedRight.isEmpty) {
      lines.add(const TerminalMinimapLine(indent: 0, length: 0));
      continue;
    }
    var leadingSpaces = 0;
    for (var i = 0; i < trimmedRight.length; i++) {
      final code = trimmedRight.codeUnitAt(i);
      if (code == 0x20) {
        leadingSpaces++;
      } else if (code == 0x09) {
        leadingSpaces += 2;
      } else {
        break;
      }
    }
    final content = trimmedRight.trimLeft();
    final indent = (leadingSpaces / cols).clamp(0.0, 0.72);
    final length = (content.runes.length / cols).clamp(0.08, 1.0 - indent);
    lines.add(TerminalMinimapLine(
      indent: indent,
      length: length,
      isAlert: _alertPattern.hasMatch(content),
      isPrompt: _promptPattern.hasMatch(content),
    ));
  }

  return TerminalMinimapSnapshot(
    lines: List<TerminalMinimapLine>.unmodifiable(lines),
    totalRows: safeTotal,
    visibleRows: safeVisible,
    viewportTopRow: safeOffset,
    isAlternateScreen: isAlternateScreen,
  );
}

/// R50 终端右侧可选小地图：
/// 展示缓冲区文本密度、提示符/错误锚点以及当前视口在回滚历史中的位置；
/// 主屏有回滚历史时支持点按或上下拖动快速跳转，不抢终端输入焦点；触控区不小于 48×48dp（UX02）。
class TerminalMinimap extends StatelessWidget {
  const TerminalMinimap({
    super.key,
    required this.snapshot,
    this.onJumpToFraction,
  });

  final TerminalMinimapSnapshot snapshot;

  /// 传入 [0.0, 1.0] 的归一化滚动进度（0 为最顶历史，1 为最底最新屏）。
  final ValueChanged<double>? onJumpToFraction;

  void _jumpAt(BuildContext context, Offset localPosition) {
    final callback = onJumpToFraction;
    if (callback == null || !snapshot.canScroll) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || box.size.height <= 0) return;
    final trackHeight = box.size.height;
    final thumbFraction =
        (snapshot.visibleRows / snapshot.totalRows).clamp(0.08, 1.0);
    final usable = trackHeight * (1.0 - thumbFraction);
    final fraction = usable <= 1.0
        ? (localPosition.dy / trackHeight).clamp(0.0, 1.0)
        : ((localPosition.dy - trackHeight * thumbFraction * 0.5) / usable)
            .clamp(0.0, 1.0);
    callback(fraction);
  }

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final interactive = onJumpToFraction != null && snapshot.canScroll;
    final visual = Align(
      alignment: AlignmentDirectional.centerEnd,
      child: Container(
        width: 22,
        margin: const EdgeInsetsDirectional.only(end: 2),
        decoration: BoxDecoration(
          color: colors.surface.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: colors.outline.withValues(alpha: 0.24),
            width: 0.75,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(5.5),
          child: CustomPaint(
            key: const ValueKey('terminal-minimap-canvas'),
            size: Size.infinite,
            painter: _TerminalMinimapPainter(
              snapshot: snapshot,
              normalColor: colors.onSurfaceVariant.withValues(alpha: 0.52),
              promptColor: colors.primary.withValues(alpha: 0.85),
              alertColor: colors.error.withValues(alpha: 0.88),
              viewportFill: colors.primary.withValues(alpha: 0.18),
              viewportBorder: colors.primary.withValues(alpha: 0.72),
            ),
          ),
        ),
      ),
    );

    if (!interactive) {
      return ExcludeSemantics(
        child: IgnorePointer(
          key: const ValueKey('terminal-minimap'),
          child: SizedBox(width: 26, child: visual),
        ),
      );
    }

    return Semantics(
      container: true,
      slider: true,
      label: localizedOf(context, '终端小地图'),
      child: GestureDetector(
        key: const ValueKey('terminal-minimap'),
        behavior: HitTestBehavior.translucent,
        onTapDown: (details) => _jumpAt(context, details.localPosition),
        onVerticalDragStart: (details) =>
            _jumpAt(context, details.localPosition),
        onVerticalDragUpdate: (details) =>
            _jumpAt(context, details.localPosition),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: kMinInteractiveDimension,
            minHeight: kMinInteractiveDimension,
          ),
          child: SizedBox(width: kMinInteractiveDimension, child: visual),
        ),
      ),
    );
  }
}

class _TerminalMinimapPainter extends CustomPainter {
  const _TerminalMinimapPainter({
    required this.snapshot,
    required this.normalColor,
    required this.promptColor,
    required this.alertColor,
    required this.viewportFill,
    required this.viewportBorder,
  });

  final TerminalMinimapSnapshot snapshot;
  final Color normalColor;
  final Color promptColor;
  final Color alertColor;
  final Color viewportFill;
  final Color viewportBorder;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 2 || size.height <= 4) return;

    final padX = 2.5;
    final padY = 3.0;
    final innerW = math.max(1.0, size.width - padX * 2);
    final innerH = math.max(1.0, size.height - padY * 2);

    final lines = snapshot.lines;
    if (lines.isNotEmpty) {
      final total = math.max(snapshot.totalRows, lines.length);
      // 采样来自缓冲区尾部 tailRows：若缓冲区总行数大于采样数，按尾部比例对齐底部。
      final startRow = math.max(0, total - lines.length);
      final paint = Paint()..style = PaintingStyle.fill;
      final barHeight = (innerH / math.max(total, 24)).clamp(1.0, 2.4);
      var lastPaintedBottom = -1.0;

      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.length <= 0) continue;
        final rowIndex = startRow + i;
        final y = padY + (rowIndex / total) * innerH;
        // 高密度时隔像素合并，避免几百条 1px 线挤成死黑块。
        if (y < lastPaintedBottom + 0.4 && !line.isAlert && !line.isPrompt) {
          continue;
        }
        paint.color = line.isAlert
            ? alertColor
            : line.isPrompt
                ? promptColor
                : normalColor;
        final x = padX + line.indent * innerW;
        final w = (line.length * innerW).clamp(2.0, innerW - line.indent * innerW);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x, y, w, barHeight),
            const Radius.circular(0.8),
          ),
          paint,
        );
        lastPaintedBottom = y + barHeight;
      }
    }

    // 绘制当前可见窗口在整段缓冲区中的高亮视口框。
    final totalRows = math.max(1, snapshot.totalRows);
    final thumbFraction =
        (snapshot.visibleRows / totalRows).clamp(0.08, 1.0);
    final maxScrollRows = math.max(0, totalRows - snapshot.visibleRows);
    final scrollProgress = maxScrollRows == 0
        ? 1.0
        : (snapshot.viewportTopRow / maxScrollRows).clamp(0.0, 1.0);
    final thumbHeight = math.max(12.0, innerH * thumbFraction);
    final thumbTop = padY + (innerH - thumbHeight) * scrollProgress;
    final viewportRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(1.0, thumbTop, size.width - 2.0, thumbHeight),
      const Radius.circular(3.5),
    );
    canvas.drawRRect(
      viewportRect,
      Paint()
        ..style = PaintingStyle.fill
        ..color = viewportFill,
    );
    canvas.drawRRect(
      viewportRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = viewportBorder,
    );
  }

  @override
  bool shouldRepaint(covariant _TerminalMinimapPainter oldDelegate) =>
      oldDelegate.snapshot != snapshot ||
      oldDelegate.normalColor != normalColor ||
      oldDelegate.promptColor != promptColor ||
      oldDelegate.alertColor != alertColor ||
      oldDelegate.viewportFill != viewportFill ||
      oldDelegate.viewportBorder != viewportBorder;
}
