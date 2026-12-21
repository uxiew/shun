import 'package:flutter/material.dart';
import 'package:prism_ui/icons/icons.dart' as glyphs;
import 'package:prism_ui/prism_ui.dart' as prism;

import '../ui/components.dart';

/// 管理页里的一张卡（R91）：Prism 分组卡片的底色和圆角，替掉 Material 的 Card。
/// 用 [ShunSectionItem] 画，不用 Prism 的 Card：那个不管能不能点都是一个按钮节点，
/// 读屏会多出一个「不可用的按钮」。里面的展开头、行、图标按钮照旧各自成节点。
class ManagementCard extends StatelessWidget {
  const ManagementCard({
    super.key,
    required this.child,
    this.margin = const EdgeInsets.all(4),
    this.padding = EdgeInsets.zero,
  });

  final Widget child;
  final EdgeInsetsGeometry margin;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Padding(
        padding: margin,
        child: prism.ItemPositionProvider(
          position: prism.ItemPosition.startAndEnd,
          child: ShunSectionItem(
            padding: padding,
            child: Builder(
              builder: (context) => Material(
                type: MaterialType.transparency,
                child: IconButtonTheme(
                  data: IconButtonThemeData(
                    style: ShunBarButton.styleOf(context),
                  ),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      );
}

/// 管理卡片内的可展开头与折叠详情（R91）：替代 Material ExpansionTile。
/// 展开点击区与右侧独立操作按钮（[trailing]）并排分离，互不抢手势与读屏焦点。
class ManagementExpandableTile extends StatefulWidget {
  const ManagementExpandableTile({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    required this.children,
    this.childrenPadding = const EdgeInsets.fromLTRB(14, 0, 14, 12),
    this.onExpansionChanged,
  });

  final Widget? leading;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final List<Widget> children;
  final EdgeInsetsGeometry childrenPadding;
  final ValueChanged<bool>? onExpansionChanged;

  @override
  State<ManagementExpandableTile> createState() =>
      _ManagementExpandableTileState();
}

class _ManagementExpandableTileState extends State<ManagementExpandableTile> {
  var _expanded = false;

  void _toggle() {
    final next = !_expanded;
    setState(() => _expanded = next);
    widget.onExpansionChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                expanded: _expanded,
                child: InkWell(
                  borderRadius: prism.AppRadius.md,
                  onTap: _toggle,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                    child: Row(
                      children: [
                        if (widget.leading != null) ...[
                          widget.leading!,
                          const SizedBox(width: 12),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              DefaultTextStyle.merge(
                                style: prism.AppTextStyle.body
                                    .of(context)
                                    .copyWith(
                                      color: colors.onSurface,
                                      fontWeight: FontWeight.w500,
                                    ),
                                child: widget.title,
                              ),
                              if (widget.subtitle != null) ...[
                                const SizedBox(height: 2),
                                DefaultTextStyle.merge(
                                  style: prism.AppTextStyle.subheadline
                                      .of(context)
                                      .copyWith(
                                        color: colors.onSurfaceVariant,
                                      ),
                                  child: widget.subtitle!,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        ExcludeSemantics(
                          child: AnimatedRotation(
                            turns: _expanded ? 0.5 : 0.0,
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeOutCubic,
                            child: glyphs.GlyphIcon(
                              glyphs.Glyphs.chevronDown,
                              size: 18,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (widget.trailing != null)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: widget.trailing!,
              ),
          ],
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: _expanded
              ? Padding(
                  padding: widget.childrenPadding,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: widget.children,
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

/// 管理卡片内的紧凑信息行（R91）：用 Prism 的 [prism.ListRow] 替代 Material [ListTile]，
/// 不再触发嵌套分组卡片背景。
class ManagementDetailRow extends StatelessWidget {
  const ManagementDetailRow({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.contentPadding = const EdgeInsets.symmetric(vertical: 6),
  });

  final Widget? leading;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry contentPadding;

  @override
  Widget build(BuildContext context) {
    final row = Padding(
      padding: contentPadding,
      child: prism.ListRow(
        minHeight: 40,
        leading: leading,
        title: title,
        subtitle: subtitle,
        trailing: trailing,
      ),
    );
    if (onTap == null) return row;
    return InkWell(
      borderRadius: prism.AppRadius.sm,
      onTap: onTap,
      child: row,
    );
  }
}
