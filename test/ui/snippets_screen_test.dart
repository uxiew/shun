import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shun/application/app/home_navigation.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import '../support/test_terminal.dart';
import '../support/prism_test_host.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/presentation/ui/components.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/presentation/snippets/snippets_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Tabs extends SessionController {
  _Tabs(VaultController vault, Ref ref, List<ActiveTerminalSession> tabs)
      : super(SshService(), vault, ref) {
    state = SessionState(sessions: tabs);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('矮屏大字弹键盘：片段校验分别清除，滚动后能保存多行命令', (tester) async {
    SharedPreferences.setMockInitialValues({
      'shun_vault_v1': jsonEncode({
        'snippets': [
          {'id': 'draft', 'label': 'Old', 'command': 'pwd', 'noAutoRun': true}
        ],
      }),
    });
    final repository = await VaultRepository.open();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(740, 360);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: const MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: SnippetsScreen(),
      ),
    ));
    await tester.pumpAndSettle();
    Finder key(String name) => find.byKey(ValueKey(name));
    await tester.tap(key('snippet-actions-draft'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    final name = key('snippet-label');
    final command = key('snippet-command');
    final save = key('snippet-save');
    expect(
        find.descendant(of: name, matching: find.text('Old')), findsOneWidget);
    await tester.showKeyboard(name);
    tester.view.viewInsets = const FakeViewPadding(bottom: 210);
    await tester.pumpAndSettle();

    Future<void> fill(Finder field, String value) async {
      await tester.ensureVisible(field);
      await tester.enterText(field, value);
      await tester.pumpAndSettle();
    }

    Future<void> submit() async {
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(save).dy, lessThanOrEqualTo(150));
      await tester.tap(save);
      await tester.pumpAndSettle();
    }

    await fill(name, '  ');
    await fill(command, '\n ');
    expect(find.text('请填写名称'), findsNothing);
    expect(find.text('请填写命令'), findsNothing);
    await submit();
    expect(find.text('请填写名称'), findsOneWidget);
    expect(find.text('请填写命令'), findsOneWidget);
    expect((await repository.loadVault()).snippets.single.command, 'pwd');
    await fill(name, ' New ');
    expect(find.text('请填写名称'), findsNothing);
    expect(find.text('请填写命令'), findsOneWidget);
    await fill(command, 'pwd\nls');
    expect(find.text('请填写命令'), findsNothing);
    await submit();
    expect(save, findsNothing);
    final updated = (await repository.loadVault()).snippets.single;
    expect(updated.id, 'draft');
    expect(updated.label, 'New');
    expect(updated.command, 'pwd\nls');
    expect(updated.autoRun, isFalse);
  });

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
        child: const MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: SnippetsScreen()),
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
    expect(find.byType(ShunAlertDialog), findsNothing);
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

  testWidgets('多条片段支持即时搜索过滤，连接终端时也能一键仅复制命令', (tester) async {
    SharedPreferences.setMockInitialValues({
      'shun_vault_v1': jsonEncode({
        'hosts': const [],
        'keys': const [],
        'customGroups': const [],
        'snippets': [
          {'id': 's1', 'label': 'Docker ps', 'command': 'docker ps'},
          {
            'id': 's2',
            'label': 'Draft grep',
            'command': 'grep -R ',
            'noAutoRun': true,
          },
          {'id': 's3', 'label': 'Disk', 'command': 'df -h'},
          {'id': 's4', 'label': 'Journal', 'command': 'journalctl -xe'},
        ],
      }),
    });
    final repository = await VaultRepository.open();
    final sent = <String>[];
    final terminal = newTestTerminal()
      ..bind((bytes) => sent.add(utf8.decode(bytes)));
    addTearDown(terminal.dispose);
    final liveTab = ActiveTerminalSession(
      id: '1',
      host: HostProfile({'id': '1', 'label': 'prod'}),
      terminal: terminal,
      verifyHostKey: (_, __, ___) async => false,
      keyboardInteractive: null,
    );
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final container = ProviderContainer(overrides: [
      vaultRepositoryProvider.overrideWithValue(repository),
      sessionControllerProvider.overrideWith(
        (ref) =>
            _Tabs(ref.read(vaultControllerProvider.notifier), ref, [liveTab]),
      ),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: SnippetsScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('填入不回车'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('snippet-copy-s1')));
    await tester.pumpAndSettle();
    expect(copied, 'docker ps');
    expect(sent, isEmpty, reason: '点复制按钮只复制，不向活动终端发送命令');

    final search = find.byKey(const ValueKey('snippet-search'));
    await tester.enterText(search, 'journal');
    await tester.pumpAndSettle();
    expect(find.text('Journal'), findsOneWidget);
    expect(find.text('Docker ps'), findsNothing);

    await tester.enterText(search, 'no-such-command');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的命令片段'), findsOneWidget);
  });
}
