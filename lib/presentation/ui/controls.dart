import 'package:flutter/widgets.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../localization/localized_widgets.dart';
import 'components.dart' show ShunListRow;

class ShunPopupMenuButton extends StatelessWidget {
  const ShunPopupMenuButton(
      {super.key,
      required this.targetBuilder,
      required this.items,
      this.menuKey,
      this.maxVisibleItems});
  final Widget Function(VoidCallback open) targetBuilder;
  final List<prism.PopupMenuItem> items;
  final Key? menuKey;
  final int? maxVisibleItems;
  @override
  Widget build(BuildContext context) => prism.PopupAnchor(
        targetBuilder: targetBuilder,
        popupBuilder: (_) => prism.PopupMenu(
            key: menuKey, items: items, maxVisibleItems: maxVisibleItems),
      );
}

class ShunCheckbox extends StatelessWidget {
  const ShunCheckbox({super.key, required this.value, required this.onChanged});
  final bool value;
  final ValueChanged<bool>? onChanged;
  @override
  Widget build(BuildContext context) => prism.Checkbox(
      value: value,
      onChanged:
          onChanged == null ? null : (next) => onChanged!(next ?? false));
}

class ShunCheckRow extends StatelessWidget {
  const ShunCheckRow(
      {super.key,
      required this.title,
      required this.value,
      required this.onChanged,
      this.subtitle});
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  @override
  Widget build(BuildContext context) => ShunListRow(
        title: title,
        subtitle: subtitle,
        enabled: onChanged != null,
        onTap: () => onChanged?.call(!value),
        details: Semantics(checked: value, child: const SizedBox.shrink()),
        trailing: ExcludeSemantics(
            child: ShunCheckbox(value: value, onChanged: onChanged)),
      );
}

class ShunFilterChip extends StatelessWidget {
  const ShunFilterChip(
      {super.key,
      required this.label,
      required this.selected,
      required this.onPressed});
  final String label;
  final bool selected;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => prism.Chip(
      label: localizedOf(context, label),
      selected: selected,
      onPressed: onPressed);
}
