import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/server/management_filter_chip.dart';

import '../support/prism_test_host.dart';

void main() {
  testWidgets('选中的管理筛选标签仅使用颜色且不显示勾号', (tester) async {
    var tapped = false;

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: Scaffold(
          body: ManagementFilterChip(
            label: '全部',
            selected: true,
            onSelected: () => tapped = true,
          ),
        ),
      ),
    );

    final chip = tester.widget<prism.Chip>(find.byType(prism.Chip));
    expect(chip.selected, isTrue);
    expect(find.byIcon(Icons.check), findsNothing);

    await tester.tap(find.byType(prism.Chip));
    expect(tapped, isTrue);
  });
}
