import 'package:flutter/widgets.dart';

import '../ui/controls.dart';

class ManagementFilterChip extends StatelessWidget {
  const ManagementFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) => ShunFilterChip(
        label: label,
        selected: selected,
        onPressed: onSelected,
      );
}
