import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/ui/components.dart';

import '../support/prism_test_host.dart';

void main() {
  late BuildContext root;
  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: prismTestDelegates,
      builder: prismTestBuilder,
      home: Scaffold(body: Builder(builder: (context) {
        root = context;
        return const Text('root');
      })),
    ));
  }

  Finder key(String name) => find.byKey(ValueKey(name));

  testWidgets('表单弹窗保留焦点、错误、返回值和同一导航栈', (tester) async {
    await open(tester);
    final result = showShunDialog<String>(
        context: root,
        builder: (context) => ShunAlertDialog(
              title: '重命名',
              hasFields: true,
              content: const ShunTextField(
                  key: ValueKey('name'), label: '名称', errorText: '必填'),
              actions: [
                ShunButton(
                    label: '取消',
                    kind: ShunButtonKind.text,
                    onPressed: () => Navigator.pop(context)),
                ShunButton(
                    key: const ValueKey('done'),
                    label: '确定',
                    onPressed: () => Navigator.pop(context, 'ok')),
              ],
            ));
    await tester.pumpAndSettle();
    expect(Navigator.of(tester.element(key('name'))), same(Navigator.of(root)));
    expect(find.byType(prism.AlertActions), findsOneWidget);
    expect(
        find.descendant(
            of: key('done'), matching: find.byType(prism.TextButton)),
        findsOneWidget);
    expect(tester.getSize(key('done')).height, 48);
    expect(tester.getSize(key('done')).width,
        tester.getSize(find.byType(ShunButton).first).width);
    expect(find.text('必填'), findsOneWidget);
    await tester.enterText(key('name'), 'abc');
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue);
    await tester.tap(key('done'));
    await tester.pumpAndSettle();
    expect(await result, 'ok');
  });

  testWidgets('表单面板避让键盘，选择面板和页面不新建 Navigator', (tester) async {
    await open(tester);
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final navigator = Navigator.of(root);
    final result = showShunFormSheet<String>(
        context: root,
        title: '表单',
        builder: (context) => SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              ShunTextFormField(
                  key: const ValueKey('field'),
                  controller: controller,
                  label: '命令'),
              ShunButton(
                  key: const ValueKey('save'),
                  label: '保存',
                  onPressed: () => Navigator.pop(context, controller.text))
            ])));
    await tester.pumpAndSettle();
    expect(find.byType(prism.SheetDragHandle), findsOneWidget);
    expect(Navigator.of(tester.element(key('field'))), same(navigator));
    await tester.enterText(key('field'), 'echo');
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(key('save')).dy, lessThanOrEqualTo(460));
    await tester.tap(key('save'));
    await tester.pumpAndSettle();
    expect(await result, 'echo');
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    showShunSheet<void>(
        context: root,
        builder: (sheet) => ShunSection(children: [
              ShunFormRow(title: '名称', controller: controller),
              ShunCheckRow(
                  key: const ValueKey('pick'),
                  value: false,
                  title: '选中',
                  onChanged: (v) {
                    if (v) Navigator.pop(sheet);
                  }),
            ]));
    await tester.pumpAndSettle();
    expect(find.byType(prism.Checkbox), findsOneWidget);
    await tester.tap(key('pick'));
    await tester.pumpAndSettle();
    expect(navigator.canPop(), isFalse);
    pushShunPage<void>(
        root, (_) => const ShunSubPage(title: Text('页面'), body: Text('内容')));
    await tester.pumpAndSettle();
    final page = tester.element(find.text('内容'));
    expect(Navigator.of(page), same(navigator));
    expect(ModalRoute.of(page), isA<prism.CardPageRoute<void>>());
    expect(find.byType(prism.FloatingHeader), findsWidgets);
    await tester.tap(find.byTooltip('返回'));
    await tester.pumpAndSettle();
    expect(navigator.canPop(), isFalse);
  });
}
