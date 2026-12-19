import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shun/application/home_navigation.dart';
import 'package:shun/application/session_controller.dart';
import 'package:shun/application/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'support/test_terminal.dart';
import 'support/prism_test_host.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/presentation/screens/snippets_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Tabs extends SessionController {
  _Tabs(VaultController vault, Ref ref, List<ActiveTerminalSession> tabs)
      : super(SshService(), vault, ref) {
    state = SessionState(sessions: tabs);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('切换目标，填入后看终端，确认才运行，断线不改发其他标签', (tester) async {
    SharedPreferences.setMockInitialValues({
      'shun_vault_v1': jsonEncode({
        'hosts': [],
        'keys': [],
        'customGroups': [],
        'snippets': [
          {'id': 'a', 'label': 'Fill', 'command': 'pwd', 'noAutoRun': true},
          {'id': 'b', 'label': 'Run', 'command': 'ls'},
        ],
      })
    });
    final repository = await VaultRepository.open();
    final sent = <String>[];
    ActiveTerminalSession tab(String id) {
      final terminal = newTestTerminal()
        ..bind((bytes) => sent.add('$id:${utf8.decode(bytes)}'));
      addTearDown(terminal.dispose);
      return ActiveTerminalSession(
          id: id,
          host: HostProfile({'id': id, 'label': 'host'}),
          terminal: terminal,
          verifyHostKey: (_, __, ___) async => false,
          keyboardInteractive: null);
    }

    final second = tab('2');
    final tabs = [tab('1'), second];
    final container = ProviderContainer(overrides: [
      vaultRepositoryProvider.overrideWithValue(repository),
      sessionControllerProvider.overrideWith((ref) =>
          _Tabs(ref.read(vaultControllerProvider.notifier), ref, tabs)),
    ]);
    addTearDown(container.dispose);
    container.read(homeTabProvider.notifier).state = 3;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: SnippetsScreen())));
    await tester.pumpAndSettle();
    Future<void> tap(String key) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
    }

    await tap('snippet-target');
    await tap('snippet-target-2');
    await tap('snippet-a');
    expect(container.read(homeTabProvider), 1);
    expect(sent, ['2:pwd']);
    container.read(homeTabProvider.notifier).state = 3;
    await tap('snippet-b');
    expect(sent, ['2:pwd']);
    expect(container.read(homeTabProvider), 3);
    await tap('snippet-confirm-run');
    expect(sent, ['2:pwd', '2:ls', '2:\r']);
    expect(container.read(homeTabProvider), 1);
    container.read(homeTabProvider.notifier).state = 3;
    await tap('snippet-b');
    second.connected = false;
    await tap('snippet-confirm-run');
    expect(sent, hasLength(3));
    expect(container.read(homeTabProvider), 3);
  });

  testWidgets('snippet can be deleted after confirmation', (tester) async {
    SharedPreferences.setMockInitialValues({
      'shun_vault_v1': jsonEncode({
        'hosts': const [],
        'keys': const [],
        'snippets': [
          {
            'id': 'snippet-1',
            'label': 'Disk usage',
            'command': 'df -h',
          },
        ],
        'customGroups': const [],
      }),
    });
    final repository = await VaultRepository.open();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
        ],
        child: const MaterialApp(home: SnippetsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Disk usage'), findsOneWidget);
    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map)['text'];
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.text('Disk usage'));
    await tester.pumpAndSettle();
    expect(clipboard, 'df -h');
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.byKey(const ValueKey('snippet-actions-snippet-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('delete-snippet-snippet-1')));
    await tester.pumpAndSettle();

    expect(find.text('删除命令片段？'), findsOneWidget);
    // 云同步默认关着：不说「会传到其他设备」（R25）。
    expect(
      find.text('将删除“Disk usage”，删了不能撤销。'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('confirm-delete-snippet')));
    await tester.pumpAndSettle();

    expect(find.text('Disk usage'), findsNothing);
    expect(find.text('还没有命令片段'), findsOneWidget);
    expect((await repository.loadVault()).snippets, isEmpty);
  });
}
