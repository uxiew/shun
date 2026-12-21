import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../ui/empty_state.dart';

Color managementFill(BuildContext context) => prism.SurfaceContext(context)
    .raisedSurfaceLevel
    .colorOf(prism.Theme.of(context).colorScheme);

/// 服务器面板顶部横向滚动胶囊标签栏（R91）：替代 Material TabBar，既能点选又与下方 PageView 横滑联动。
class ManagementTabStrip extends StatelessWidget {
  const ManagementTabStrip({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            for (var i = 0; i < labels.length; i++)
              Padding(
                padding: EdgeInsets.only(right: i == labels.length - 1 ? 0 : 6),
                child: ShunFilterChip(
                  label: labels[i],
                  selected: i == selectedIndex,
                  onPressed: () => onSelected(i),
                ),
              ),
          ],
        ),
      );
}

/// 管理子页顶部异常/状态提示条（R91）：替代生硬的 MaterialBanner。
class ManagementNoticeBanner extends StatelessWidget {
  const ManagementNoticeBanner({
    super.key,
    required this.message,
    required this.onRetry,
  });

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: managementFill(context),
          shape: prism.AppShape.md,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
          child: Row(
            children: [
              Icon(Icons.info_outline, size: 18, color: colors.error),
              const SizedBox(width: 10),
              Expanded(
                child: LText(
                  message,
                  style: prism.AppTextStyle.subheadline
                      .of(context)
                      .copyWith(color: colors.onSurface),
                ),
              ),
              ShunButton(
                kind: ShunButtonKind.text,
                onPressed: onRetry,
                label: '重试',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ManagementEmptyState extends StatelessWidget {
  const ManagementEmptyState(
      {super.key, required this.icon, required this.title, this.action});
  final IconData icon;
  final String title;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
        child: SingleChildScrollView(
          child: EmptyState(icon: icon, title: title, action: action),
        ),
      );
}
