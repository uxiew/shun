import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/app/home_navigation.dart';
import 'package:shun/application/app/settings_controller.dart';
import 'package:shun/application/connection/connection_events.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/models/settings.dart';
import 'package:shun/domain/terminal/command_suggestions.dart';
import 'package:shun/domain/tmux/tmux_target.dart';
import 'package:shun/infrastructure/ssh/remote_command_catalog_service.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/local_command_history_store.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/infrastructure/terminal/terminal_session_adapter.dart';
import 'package:shun/presentation/settings/settings_screen.dart';
import 'package:shun/presentation/terminal/terminal_minimap.dart';
import 'package:shun/presentation/terminal/terminal_screen.dart';
import 'package:shun/presentation/ui/components.dart';

import '../support/prism_test_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('R50 命令补全与拼写纠正纯领域引擎', () {
    test('常见错拼词与管道/包装命令均可识别，点选只替换命令词且保留后续参数', () {
      final typoOnly = buildCommandSuggestions(text: 'suod');
      expect(typoOnly, isNotEmpty);
      expect(typoOnly.first.kind, CommandSuggestionKind.typoCorrection);
      expect(typoOnly.first.value, 'sudo');
      final appliedSingle = applyCommandSuggestion(
        text: 'suod',
        suggestion: typoOnly.first,
      );
      expect(appliedSingle.text, 'sudo ');

      // 已敲完空格和参数时仍能识别句首错拼并原位替换，光标保持在参数末尾。
      const draftWithArgs = 'suod apt update -y';
      final withArgs = buildCommandSuggestions(
        text: draftWithArgs,
        cursorOffset: draftWithArgs.length,
      );
      expect(withArgs.first.kind, CommandSuggestionKind.typoCorrection);
      expect(withArgs.first.value, 'sudo');
      final appliedWithArgs = applyCommandSuggestion(
        text: draftWithArgs,
        suggestion: withArgs.first,
        currentCursorOffset: draftWithArgs.length,
      );
      expect(appliedWithArgs.text, 'sudo apt update -y');
      expect(appliedWithArgs.cursorOffset, 'sudo apt update -y'.length);

      // sudo 包装与管道后续分段中的错拼同样能定位。
      const wrapped = 'sudo gti status';
      final wrappedFixes = buildCommandSuggestions(
        text: wrapped,
        cursorOffset: wrapped.length,
      );
      expect(wrappedFixes.first.kind, CommandSuggestionKind.typoCorrection);
      expect(wrappedFixes.first.value, 'git');
      expect(
        applyCommandSuggestion(
          text: wrapped,
          suggestion: wrappedFixes.first,
          currentCursorOffset: wrapped.length,
        ).text,
        'sudo git status',
      );

      const piped = 'ps aux | gerp nginx';
      final pipedFixes = buildCommandSuggestions(
        text: piped,
        cursorOffset: piped.length,
      );
      expect(pipedFixes.first.kind, CommandSuggestionKind.typoCorrection);
      expect(pipedFixes.first.value, 'grep');
      expect(
        applyCommandSuggestion(
          text: piped,
          suggestion: pipedFixes.first,
          currentCursorOffset: piped.length,
        ).text,
        'ps aux | grep nginx',
      );
    });

    test('合法命令前缀只给补全不误报拼写错误；远端独有命令错拼可按编辑距离 1 纠正', () {
      // 正在敲 `dock`（docker 的合法前缀）：给补全，不误报 typo。
      final prefixSuggestions = buildCommandSuggestions(
        text: 'dock',
        localHistory: const ['docker compose logs -f'],
        remoteCommands: const {'docker', 'dockerd', 'fastfetch'},
      );
      expect(
        prefixSuggestions
            .where((s) => s.kind == CommandSuggestionKind.typoCorrection),
        isEmpty,
      );
      expect(
        prefixSuggestions.first,
        isA<CommandSuggestion>()
            .having((s) => s.kind, 'kind', CommandSuggestionKind.history)
            .having((s) => s.value, 'value', 'docker compose logs -f'),
      );
      expect(
        prefixSuggestions
            .where((s) => s.kind == CommandSuggestionKind.command)
            .map((s) => s.value),
        containsAll(<String>['docker', 'dockerd']),
      );

      // `fastftech` 不是任何已知命令前缀，与远端 `fastfetch` 相邻转置距离为 1。
      final remoteTypo = buildCommandSuggestions(
        text: 'fastftech',
        remoteCommands: const {'fastfetch', 'htop'},
      );
      expect(remoteTypo.first.kind, CommandSuggestionKind.typoCorrection);
      expect(remoteTypo.first.value, 'fastfetch');
    });

    test('敏感输入、安全键盘、前导空格与多行脚本不记入本机建议历史', () {
      expect(
        shouldRecordCommandInLocalHistory('git status', secureKeyboard: false),
        isTrue,
      );
      expect(
        shouldRecordCommandInLocalHistory('git status', secureKeyboard: true),
        isFalse,
      );
      expect(
        shouldRecordCommandInLocalHistory(' secret-cmd', secureKeyboard: false),
        isFalse,
      );
      expect(
        shouldRecordCommandInLocalHistory('echo a\necho b',
            secureKeyboard: false),
        isFalse,
      );
      expect(
        shouldRecordCommandInLocalHistory(
            'mysql -u root --password=topsecret',
            secureKeyboard: false),
        isFalse,
      );
      expect(
        shouldRecordCommandInLocalHistory(
            'API_KEY=sk-123456 curl https://example.com',
            secureKeyboard: false),
        isFalse,
      );
      expect(
        shouldRecordCommandInLocalHistory(
            'sshpass -p 1234 ssh user@host',
            secureKeyboard: false),
        isFalse,
      );
    });
  });

  group('R50 受限单次 compgen 探测与本机历史隔离', () {
    test('同一会话只执行一次严格固定的 compgen -c；截断丢弃残行，不支持或异常时静默回退', () async {
      final executed = <String>[];
      final service = RemoteCommandCatalogService(
        runner: (session, command) async {
          executed.add(command);
          return (
            output: 'git\ndocker\n{invalid}\n![[\nfastfetch\nhalf_trunc',
            truncated: true,
            exitCode: 0,
          );
        },
      );
      final terminal = GhosttyTerminalAdapter();
      addTearDown(terminal.dispose);
      final session = ActiveTerminalSession(
        id: 'tab-1',
        host: HostProfile.create(
          id: 'h1',
          label: 'prod',
          hostname: '10.0.0.2',
          username: 'ops',
        ),
        terminal: terminal,
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
      );

      final first = await service.catalogFor(session);
      final second = await service.catalogFor(session);
      expect(executed, [remoteCompgenCommand]);
      expect(remoteCompgenCommand, 'compgen -c');
      expect(first.supported, isTrue);
      expect(first.commands, {'git', 'docker', 'fastfetch'});
      expect(first.commands, isNot(contains('half_trunc')),
          reason: '截断末尾未换行的半截词绝不混入补全词表');
      expect(second.commands, first.commands);

      // 远端登录 shell 为 dash/zsh/fish（返回 127）或抛异常时静默返回 unsupported。
      final unsupportedService = RemoteCommandCatalogService(
        runner: (_, __) async => (
          output: 'sh: 1: compgen: not found\n',
          truncated: false,
          exitCode: 127,
        ),
      );
      final unsupported = await unsupportedService.catalogFor(session);
      expect(unsupported.supported, isFalse);
      expect(unsupported.commands, isEmpty);

      final throwingService = RemoteCommandCatalogService(
        runner: (_, __) async => throw StateError('channel closed'),
      );
      final failed = await throwingService.catalogFor(session);
      expect(failed.supported, isFalse);
      expect(failed.commands, isEmpty);
    });

    test('本机历史可去重保存与一键清空，且绝不进入保险库序列化或连接诊断导出', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = LocalCommandHistoryStore(prefs);
      final controller = LocalCommandHistoryController(store: store);
      addTearDown(controller.dispose);

      await controller.record('systemctl status caddy', secureKeyboard: false);
      await controller.record('journalctl -u caddy -n 50',
          secureKeyboard: false);
      await controller.record('systemctl status caddy', secureKeyboard: false);

      expect(controller.state, [
        'systemctl status caddy',
        'journalctl -u caddy -n 50',
      ]);
      expect(store.load(), controller.state);

      // 验证保险库 JSON 与连接诊断文本均不含本机命令历史。
      final repository = await VaultRepository.open();
      final vaultJson = jsonEncode((await repository.loadVault()).toJson());
      expect(vaultJson, isNot(contains('systemctl status caddy')));
      expect(vaultJson, isNot(contains('journalctl -u caddy')));

      final eventLog = ConnectionEventLog(MemoryConnectionEventStore());
      addTearDown(eventLog.dispose);
      eventLog.record(ConnectionEvent(
        hostId: 'h1',
        at: DateTime(2026, 12, 25, 10),
        kind: ConnectionEventKind.open,
        protocol: HostProtocol.ssh,
      ));
      final exportedDiag = jsonEncode([
        for (final e in eventLog.state) e.toJson(),
      ]);
      expect(exportedDiag, isNot(contains('systemctl status caddy')));

      await controller.clear();
      expect(controller.state, isEmpty);
      expect(store.load(), isEmpty);
      expect(prefs.getString(localCommandHistoryStorageKey), isNull);
    });
  });

  group('R50 大输入框建议交互与终端右侧可选小地图', () {
    const secureStorage =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    const pip = MethodChannel('top.xdwa.shun/picture_in_picture');

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: 'shun',
        packageName: 'top.xdwa.shun',
        version: '1.4.7',
        buildNumber: '33',
        buildSignature: '',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(secureStorage, (call) async => null);
      messenger.setMockMethodCallHandler(pip, (call) async => null);
    });

    tearDown(() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(secureStorage, null);
      messenger.setMockMethodCallHandler(pip, null);
    });

    testWidgets('建议只显示不自动改写：未点选直接发送照原样发出；点选才填入草稿且不自动回车；可一键清空历史',
        (tester) async {
      final strategy = tester.binding.schedulingStrategy;
      tester.binding.schedulingStrategy =
          ({required int priority, required SchedulerBinding scheduler}) =>
              true;
      addTearDown(() => tester.binding.schedulingStrategy = strategy);
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);

      final repository = await VaultRepository.open();
      await repository.saveSettings(
        const AppSettings(terminalInputMode: terminalInputCompose),
      );

      final sent = <String>[];
      final terminal = GhosttyTerminalAdapter();
      addTearDown(terminal.dispose);
      terminal.bind((Uint8List bytes) => sent.add(utf8.decode(bytes)));

      final session = ActiveTerminalSession(
        id: 's1',
        host: HostProfile.create(
          id: 'h1',
          label: 'edge-node',
          hostname: '10.0.0.9',
          username: 'ubuntu',
        ),
        terminal: terminal,
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
      );

      final probeCommands = <String>[];
      final remoteService = RemoteCommandCatalogService(
        runner: (_, command) async {
          probeCommands.add(command);
          return (
            output: 'fastfetch\nkubectl\nsystemctl\n',
            truncated: false,
            exitCode: 0,
          );
        },
      );

      final container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        remoteCommandCatalogServiceProvider.overrideWithValue(remoteService),
        sessionControllerProvider.overrideWith(
          (ref) => _SeededSessionController(
            ref.read(vaultControllerProvider.notifier),
            ref,
            SessionState(sessions: [session]),
          ),
        ),
      ]);
      addTearDown(container.dispose);
      container.read(homeTabProvider.notifier).state = 1;

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: const Scaffold(body: TerminalScreen()),
        ),
      ));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      sent.clear();
      expect(probeCommands, ['compgen -c']);

      final editor = find.byKey(const ValueKey('terminal-compose-editor'));
      final send = find.byKey(const ValueKey('terminal-compose-send'));
      final suggestionsStrip =
          find.byKey(const ValueKey('terminal-compose-suggestions'));

      // 1. 输入错拼 `suod`：上方出现「纠正：sudo」，但不点选直接点「发送」必须原样发 `suod`（停止条件：不自动改写）。
      await tester.enterText(editor, 'suod');
      await tester.pump(const Duration(milliseconds: 100));
      expect(suggestionsStrip, findsOneWidget);
      expect(find.text('纠正：sudo'), findsOneWidget);
      expect(sent, isEmpty, reason: '显示建议绝不向终端发送任何字节');

      await tester.tap(send);
      await tester.pump(const Duration(milliseconds: 100));
      expect(sent, ['suod', '\r'], reason: '未点选建议时照用户敲的原文发送');
      sent.clear();

      // 2. 再次输入 `fastf`：显示远端 compgen 探测出的 `fastfetch`，点选后只填进输入框、不自动发送。
      await tester.enterText(editor, 'fastf');
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('fastfetch'), findsOneWidget);
      await tester.tap(find.text('fastfetch'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        tester.widget<ShunBareTextField>(editor).controller!.text,
        'fastfetch ',
      );
      expect(sent, isEmpty, reason: '点选补全只填入草稿，不自动发送');

      await tester.tap(send);
      await tester.pump(const Duration(milliseconds: 100));
      expect(sent, ['fastfetch ', '\r']);
      expect(
        container.read(localCommandHistoryProvider),
        contains('fastfetch'),
      );

      // 3. 输入 `fast` 能看到刚记下的本机历史，点右侧清空历史按钮立即清除。
      await tester.enterText(editor, 'fast');
      await tester.pump(const Duration(milliseconds: 100));
      final clearInline =
          find.byKey(const ValueKey('terminal-compose-clear-history-inline'));
      expect(clearInline, findsOneWidget);
      await tester.tap(clearInline);
      await tester.pump(const Duration(milliseconds: 100));
      expect(container.read(localCommandHistoryProvider), isEmpty);
      expect(probeCommands, ['compgen -c'], reason: '全程只跑过一次 compgen -c');
      sent.clear();

      // 4. 开启「系统安全键盘」时不展示补全建议、也不写入本机历史。
      await container
          .read(settingsControllerProvider.notifier)
          .updateTerminalSecureKeyboard(true);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.enterText(editor, 'suod');
      await tester.pump(const Duration(milliseconds: 100));
      expect(suggestionsStrip, findsNothing);
      await tester.tap(send);
      await tester.pump(const Duration(milliseconds: 100));
      expect(sent, ['suod', '\r']);
      expect(container.read(localCommandHistoryProvider), isEmpty);
    });

    testWidgets('终端右侧小地图默认关闭；在设置页开启后立即渲染并支持点击/拖动翻看回滚历史且不向远端发字节',
        (tester) async {
      final strategy = tester.binding.schedulingStrategy;
      tester.binding.schedulingStrategy =
          ({required int priority, required SchedulerBinding scheduler}) =>
              true;
      addTearDown(() => tester.binding.schedulingStrategy = strategy);
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);

      final repository = await VaultRepository.open();
      final sent = <String>[];
      final terminal = GhosttyTerminalAdapter();
      addTearDown(terminal.dispose);
      terminal.bind((Uint8List bytes) => sent.add(utf8.decode(bytes)));

      // 喂入 160 行输出，形成真实回滚区（含提示符与错误行）。
      final outputBuffer = StringBuffer();
      for (var i = 1; i <= 160; i++) {
        if (i % 25 == 0) {
          outputBuffer.writeln('ops@edge:~\$ systemctl status app-$i');
        } else if (i == 90) {
          outputBuffer.writeln('ERROR: connection failed at line $i');
        } else {
          outputBuffer.writeln('  log output line $i with payload data');
        }
      }
      terminal.feed(Uint8List.fromList(utf8.encode(outputBuffer.toString())));

      final session = ActiveTerminalSession(
        id: 's-map',
        host: HostProfile.create(
          id: 'h-map',
          label: 'map-host',
          hostname: '10.0.0.12',
          username: 'ops',
        ),
        terminal: terminal,
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
      );

      final container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        remoteCommandCatalogServiceProvider.overrideWithValue(
          RemoteCommandCatalogService(
            runner: (_, __) async =>
                (output: '', truncated: false, exitCode: 127),
          ),
        ),
        sessionControllerProvider.overrideWith(
          (ref) => _SeededSessionController(
            ref.read(vaultControllerProvider.notifier),
            ref,
            SessionState(sessions: [session]),
          ),
        ),
      ]);
      addTearDown(container.dispose);
      container.read(homeTabProvider.notifier).state = 1;

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: const Scaffold(body: TerminalScreen()),
        ),
      ));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      sent.clear();

      // 默认关闭：不显示小地图。
      expect(find.byKey(const ValueKey('terminal-minimap')), findsNothing);
      expect(find.byType(TerminalMinimap), findsNothing);

      // 打开终端右侧小地图开关。
      await container
          .read(settingsControllerProvider.notifier)
          .updateTerminalShowMinimap(true);
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      final minimap = find.byKey(const ValueKey('terminal-minimap'));
      expect(minimap, findsOneWidget);
      expect(terminal.controller.scrollbar.total,
          greaterThan(terminal.controller.scrollbar.visible));
      final bottomOffset = terminal.controller.scrollbar.offset;
      expect(bottomOffset, greaterThan(0));

      // 点按小地图顶部跳回历史顶端，不向远端发送任何字节。
      final rect = tester.getRect(minimap);
      await tester.tapAt(Offset(rect.center.dx, rect.top + 8));
      await tester.pump(const Duration(milliseconds: 100));
      expect(terminal.controller.scrollbar.offset, lessThan(bottomOffset));
      expect(sent, isEmpty, reason: '操作小地图只滚动本地回滚区，不发远端字节');

      // 拖回底部回到最新屏。
      await tester.tapAt(Offset(rect.center.dx, rect.bottom - 6));
      await tester.pump(const Duration(milliseconds: 100));
      expect(terminal.controller.scrollbar.offset, bottomOffset);
      expect(sent, isEmpty);
    });

    testWidgets('设置页「终端」分组可切换右侧小地图并清空本机命令建议历史', (tester) async {
      SharedPreferences.setMockInitialValues({
        localCommandHistoryStorageKey: jsonEncode(['htop', 'df -h']),
      });
      final repository = await VaultRepository.open();
      tester.view.physicalSize = const Size(800, 5000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(ProviderScope(
        overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
        child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: const SettingsScreen(),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 200));

      final minimapRow = find.byKey(const ValueKey('terminal-show-minimap'));
      final clearHistoryRow =
          find.byKey(const ValueKey('terminal-clear-command-history'));
      expect(minimapRow, findsOneWidget);
      expect(clearHistoryRow, findsOneWidget);
      expect(find.text('已记 2 条'), findsOneWidget);

      await tester.tap(minimapRow);
      await tester.pump(const Duration(milliseconds: 200));
      expect((await repository.loadSettings()).terminalShowMinimap, isTrue);

      await tester.tap(clearHistoryRow);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('暂无记录'), findsOneWidget);
      expect(find.text('已清空本机命令历史'), findsOneWidget);
    });
  });
}

class _SeededSessionController extends SessionController {
  _SeededSessionController(
    VaultController vaultController,
    Ref ref,
    SessionState initialState,
  ) : super(_NoNetworkSshService(), vaultController, ref) {
    state = initialState;
  }
}

class _NoNetworkSshService extends SshService {
  @override
  Future<ActiveTerminalSession> connect({
    required String sessionId,
    required HostProfile host,
    List<HostProfile> hosts = const [],
    List<SshKeyProfile> keys = const [],
    List<Map<String, dynamic>> identities = const [],
    List<ProxyProfile> proxyProfiles = const [],
    RoutePlan? routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    ConnectionPurpose purpose = ConnectionPurpose.fresh,
    ConnectionAttempt? attempt,
    TmuxTarget? tmuxAttach,
  }) async =>
      throw StateError('测试不连网络');
}
