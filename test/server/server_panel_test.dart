import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/presentation/server/management_style.dart';
import 'package:shun/presentation/server/process_manager_panel.dart';
import 'package:shun/presentation/server/server_overview_panel.dart';
import 'package:shun/presentation/server/server_panel_sheet.dart';
import 'package:shun/presentation/server/service_manager_panel.dart';
import 'package:shun/presentation/server/tmux_manager_panel.dart';

import '../support/prism_test_host.dart';

void main() {
  ActiveTerminalSession tab() => ActiveTerminalSession(
        id: 'tab',
        host: HostProfile({
          'id': 'host',
          'label': 'nas',
          'hostname': 'example.invalid',
          'username': 'demo',
        }),
        terminal: GhosttyTerminalAdapter(),
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
      )..connected = false;

  Future<void> open(WidgetTester tester, {int initialTabIndex = 0}) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => null,
    );
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    final strategy = tester.binding.schedulingStrategy;
    tester.binding.schedulingStrategy =
        ({required int priority, required SchedulerBinding scheduler}) => true;
    addTearDown(() => tester.binding.schedulingStrategy = strategy);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
      ],
      child: MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: Scaffold(
          body: ServerPanelSheet(
            session: tab(),
            initialTabIndex: initialTabIndex,
            snippets: const [],
            onOpenTerminal: (_, __) async {},
            onOpenSftp: (_) {},
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  List<String> tabTitles(WidgetTester tester) => [
        for (final chip in tester.widgetList<prism.Chip>(
          find.descendant(
            of: find.byKey(const ValueKey('server-panel-tabs')),
            matching: find.byType(prism.Chip),
          ),
        ))
          chip.label,
      ];

  Future<void> settlePage(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('tab 按所有者说的顺序排，打开在概览', (tester) async {
    await open(tester);
    expect(tabTitles(tester), ['概览', '进程', 'tmux', 'Docker', '服务', 'Caddy']);
    expect(find.byType(ServerOverviewPanel), findsOneWidget);
    final strip = find.byKey(const ValueKey('server-panel-tabs'));
    expect(tester.widget<ManagementTabStrip>(strip).labels,
        ['概览', '进程', 'tmux', 'Docker', '服务', 'Caddy']);
    final scroll = tester.widget<SingleChildScrollView>(
      find.descendant(
        of: strip,
        matching: find.byType(SingleChildScrollView),
      ),
    );
    expect(scroll.scrollDirection, Axis.horizontal,
        reason: 'tab 多了 tab 条自己能横向滑');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('管理 tmux 从第三页打开，不显示概览刷新键', (tester) async {
    await open(tester, initialTabIndex: 2);
    await settlePage(tester);
    expect(find.byType(TmuxManagerPanel), findsOneWidget);
    expect(find.byKey(const ValueKey('server-panel-refresh')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('点 tab 能切，左右滑也能切；刷新键只在概览上', (tester) async {
    await open(tester);
    final refresh = find.byKey(const ValueKey('server-panel-refresh'));
    expect(refresh, findsOneWidget);

    await tester.tap(find.text('tmux'));
    await settlePage(tester);
    expect(find.byType(TmuxManagerPanel), findsOneWidget);
    expect(refresh, findsNothing);

    final pages = find.byKey(const ValueKey('server-panel-pages'));
    final size = tester.getSize(pages);
    for (var i = 0; i < 2; i++) {
      await tester.drag(pages, Offset(-size.width * .8, 0));
      await settlePage(tester);
    }
    expect(find.byType(ServiceManagerPanel), findsOneWidget);

    for (var i = 0; i < 4; i++) {
      await tester.drag(pages, Offset(size.width * .8, 0));
      await settlePage(tester);
    }
    expect(find.byType(ServerOverviewPanel), findsOneWidget);
    expect(refresh, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('断开时：概览不变灰，管理页整页点不动', (tester) async {
    await open(tester);
    expect(find.text('读取不到系统信息'), findsOneWidget, reason: '不再读了就别写正在读');
    expect(find.text('正在读取系统信息…'), findsNothing);
    expect(
      tester
          .widgetList<AbsorbPointer>(find.ancestor(
            of: find.byType(ServerOverviewPanel),
            matching: find.byType(AbsorbPointer),
          ))
          .where((pointer) => pointer.absorbing),
      isEmpty,
    );
    await tester.tap(find.text('进程'));
    await settlePage(tester);
    final absorb = tester.widget<AbsorbPointer>(
      find
          .ancestor(
            of: find.byType(ProcessManagerPanel),
            matching: find.byType(AbsorbPointer),
          )
          .first,
    );
    expect(absorb.absorbing, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  for (final name in ['进程', 'tmux', 'Docker', '服务', 'Caddy']) {
    testWidgets('R91 断开时「$name」页：写明断开、变淡、点不动', (tester) async {
      await open(tester);
      await tester.ensureVisible(find.text(name));
      await settlePage(tester);
      await tester.tap(find.text(name));
      await settlePage(tester);
      expect(find.byKey(const ValueKey('system-management-disconnected')),
          findsOneWidget);
      expect(
        find.byWidgetPredicate(
            (widget) => widget is Opacity && widget.opacity == .4),
        findsWidgets,
      );
      expect(
        tester
            .widgetList<AbsorbPointer>(find.byType(AbsorbPointer))
            .where((pointer) => pointer.absorbing),
        isNotEmpty,
      );
      expect(find.byType(Card), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final name in ['进程', 'tmux', 'Docker', '服务', 'Caddy']) {
    testWidgets('断开后才打开「$name」页：不一直转', (tester) async {
      await open(tester);
      await tester.tap(find.text(name));
      await settlePage(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.byWidgetPredicate(
          (widget) => widget is ProgressIndicator && widget.value == null,
        ),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}
