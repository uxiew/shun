import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/connection/mosh_session.dart';
import 'package:shun/application/connection/port_forward_controller.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/models/vault.dart';
import 'package:shun/domain/plugins/mosh_bootstrap.dart';
import 'package:shun/domain/tmux/tmux_target.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/infrastructure/tmux/tmux_protocol.dart';
import 'package:shun/infrastructure/tmux/tmux_service.dart';
import 'package:shun/presentation/server/tmux_manager_panel.dart';
import 'package:shun/presentation/terminal/connection_transport_sheet.dart';
import 'package:shun/presentation/terminal/terminal_screen.dart';
import 'package:shun/presentation/vault/host_editor.dart';

import '../fixtures/mosh_plugin_harness.dart';
import '../support/prism_test_host.dart';

// R71 & R80：
// - R71：按主机开关连接时自动进入精确同名 tmux 会话（SSH 与 Mosh 单次引导共用），缺 tmux 平滑退回普通终端。
// - R80：已核实 tmux 标签上的快捷操作栏（TmuxQuickBar）、会话星标置顶与一键会话级鼠标开关。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const server = TmuxServerIdentity(
    socketPath: '/tmp/tmux-1000/default',
    pid: 70,
    startTime: 1700000000,
  );

  const sampleTarget = TmuxTarget(
    hostKey: 'box.example.com:22',
    unixUser: 'ops',
    uid: 1000,
    socket: TmuxSocketSpec.standard(),
    server: server,
    sessionId: r'$3',
    sessionCreated: 1700000100,
    displayName: 'shun',
  );

  TmuxSessionRow row(String id, String name, {bool mouse = false}) =>
      TmuxSessionRow(
        server: server,
        sessionId: id,
        created: 1700000100,
        windows: 2,
        attached: 1,
        activity: null,
        mouse: mouse,
        prefix: 'C-a',
        group: '',
        name: name,
      );

  TmuxProbe readyProbe(List<TmuxSessionRow> rows) => TmuxProbe(
        availability: TmuxAvailability.ready,
        unixUser: 'ops',
        uid: 1000,
        versionLine: 'tmux 3.5a',
        version: const TmuxVersion(3, 5, 'a'),
        socketPath: '/tmp/tmux-1000/default',
        server: server,
        sessions: rows,
      );

  group('HostProfile 模型序列化（R71 / R80）', () {
    test('默认不开启自动进 tmux；开启后默认会话名省略键、自定义名称写入键，关闭即清除', () {
      final base = HostProfile({
        'id': 'h1',
        'label': 'box',
        'hostname': 'box.example.com',
        'username': 'ops',
      });
      expect(base.autoEnterTmux, isFalse);
      expect(base.rawAutoTmuxSessionName, isNull);
      expect(base.autoTmuxSessionName, 'shun');

      final defaultOn = base.withAutoTmux(enabled: true, sessionName: '  ');
      expect(defaultOn.autoEnterTmux, isTrue);
      expect(defaultOn.data[autoEnterTmuxKey], isTrue);
      expect(defaultOn.data.containsKey(autoTmuxSessionKey), isFalse);
      expect(defaultOn.autoTmuxSessionName, 'shun');

      final explicitDefault =
          base.withAutoTmux(enabled: true, sessionName: 'shun');
      expect(explicitDefault.data.containsKey(autoTmuxSessionKey), isFalse);

      final custom =
          base.withAutoTmux(enabled: true, sessionName: ' ops-prod ');
      expect(custom.autoEnterTmux, isTrue);
      expect(custom.rawAutoTmuxSessionName, 'ops-prod');
      expect(custom.autoTmuxSessionName, 'ops-prod');

      final turnedOff = custom.withAutoTmux(enabled: false);
      expect(turnedOff.autoEnterTmux, isFalse);
      expect(turnedOff.data.containsKey(autoEnterTmuxKey), isFalse);
      expect(turnedOff.data.containsKey(autoTmuxSessionKey), isFalse);
    });

    test('星标 tmux 会话去重保序，全部取消后从 JSON 移除字段', () {
      var host = HostProfile({'id': 'h1', 'hostname': 'box.example.com'});
      expect(host.starredTmuxSessions, isEmpty);

      host = host
          .withStarredTmuxSession('prod', starred: true)
          .withStarredTmuxSession('logs', starred: true)
          .withStarredTmuxSession('prod', starred: true);
      expect(host.starredTmuxSessions, ['prod', 'logs']);
      expect(host.isTmuxSessionStarred('prod'), isTrue);
      expect(host.isTmuxSessionStarred('other'), isFalse);

      host = host.withStarredTmuxSession('prod', starred: false);
      expect(host.starredTmuxSessions, ['logs']);

      host = host.withStarredTmuxSession('logs', starred: false);
      expect(host.starredTmuxSessions, isEmpty);
      expect(host.data.containsKey(starredTmuxSessionsKey), isFalse);
    });
  });

  group('TmuxProtocol 受控命令与星标排序（R80）', () {
    test('全部快捷动作命令跨 shell 可移植且带 uid 与完整目标身份校验', () {
      for (final action in TmuxQuickAction.values) {
        final cmd = tmuxQuickActionCommand(sampleTarget, action);
        expect(cmd, contains("'1000'"));
        expect(cmd, contains("'${sampleTarget.guard}'"));
        expect(cmd, contains(r"'$3'"));
        expect(cmd, isNot(contains("'shun' '-t' 'shun'")));
      }
      final mouseQuery = tmuxSessionMouseQueryCommand(sampleTarget);
      expect(mouseQuery, contains('#{mouse}'));
      expect(mouseQuery, contains("'${sampleTarget.guard}'"));
      expect(parseTmuxSessionMouse('1\n'), isTrue);
      expect(parseTmuxSessionMouse('on\r\n'), isTrue);
      expect(parseTmuxSessionMouse('0\n'), isFalse);
      expect(parseTmuxSessionMouse('off'), isFalse);
      expect(parseTmuxSessionMouse(''), isFalse);
    });

    test('sortTmuxSessionsByStar 将星标排到前面并保持组内原顺序', () {
      final rows = [
        row(r'$0', 'alpha'),
        row(r'$1', 'prod'),
        row(r'$2', 'beta'),
        row(r'$3', 'logs'),
      ];
      final ordered = sortTmuxSessionsByStar(rows, {'logs', 'prod'});
      expect(ordered.map((r) => r.name).toList(), [
        'prod',
        'logs',
        'alpha',
        'beta',
      ]);
    });
  });

  group('TmuxService.resolveAutoTarget（R71）', () {
    final client = _FakeSshClient();

    test('只匹配精确同名，绝不把前缀会话 shun-other 当成 shun', () async {
      final prefixOnly = _ScriptedTmuxService([
        readyProbe([row(r'$0', 'shun-other')]),
      ]);
      final created = await prefixOnly.resolveAutoTarget(
        client,
        hostKey: 'box.example.com:22',
        sessionName: 'shun',
        startupCommand: 'htop',
      );
      expect(created, isA<AutoTmuxAttached>());
      final attachedCreated = created as AutoTmuxAttached;
      expect(attachedCreated.created, isTrue);
      expect(attachedCreated.target.sessionId, r'$9');
      expect(prefixOnly.createdCalls, [('shun', 'htop')]);

      final exactPresent = _ScriptedTmuxService([
        readyProbe([row(r'$0', 'shun-other'), row(r'$4', 'shun')]),
      ]);
      final reused = await exactPresent.resolveAutoTarget(
        client,
        hostKey: 'box.example.com:22',
        sessionName: 'shun',
      );
      expect(reused, isA<AutoTmuxAttached>());
      final attachedExisting = reused as AutoTmuxAttached;
      expect(attachedExisting.created, isFalse);
      expect(attachedExisting.target.sessionId, r'$4');
      expect(exactPresent.createdCalls, isEmpty);
    });

    test('并发新建遇到同名竞态时自动二次只读重查并附着精确同名会话', () async {
      final race = _ScriptedTmuxService(
        [
          readyProbe(const []),
          readyProbe([row(r'$7', 'shun')]),
        ],
        createError: const TmuxCommandException('tmux 命令失败：duplicate session: shun'),
      );
      final outcome = await race.resolveAutoTarget(
        client,
        hostKey: 'box.example.com:22',
        sessionName: 'shun',
      );
      expect(outcome, isA<AutoTmuxAttached>());
      final attached = outcome as AutoTmuxAttached;
      expect(attached.created, isFalse);
      expect(attached.target.sessionId, r'$7');
    });

    test('远端缺 tmux、版本过老或输出异常时平滑退回普通终端，不抛错、不自动安装', () async {
      for (final probe in [
        const TmuxProbe(availability: TmuxAvailability.missing, uid: 1000),
        const TmuxProbe(
          availability: TmuxAvailability.unsupported,
          uid: 1000,
          versionLine: 'tmux 1.8',
          problem: 'tmux 1.8 早于实测过的最老版本 2.4',
        ),
        const TmuxProbe(
          availability: TmuxAvailability.failed,
          uid: 1000,
          problem: '列表损坏',
        ),
      ]) {
        final svc = _ScriptedTmuxService([probe]);
        final outcome = await svc.resolveAutoTarget(
          client,
          hostKey: 'box.example.com:22',
          sessionName: 'shun',
        );
        expect(outcome, isA<AutoTmuxFallback>());
        expect((outcome as AutoTmuxFallback).notice, contains('普通终端'));
        expect(svc.createdCalls, isEmpty);
      }
    });
  });

  group('MoshBootstrapCoordinator 单次 SSH 自动进 tmux 与回退（R71）', () {
    late MoshPluginHarness plugin;
    setUp(() => plugin = MoshPluginHarness());
    tearDown(() => plugin.dispose());

    HostProfile moshHost({bool autoTmux = true, String? sessionName}) =>
        HostProfile({
          'id': 'm1',
          'label': 'box',
          'hostname': 'box.example.com',
          'port': 22,
          'username': 'ops',
          'protocol': 'mosh',
        }).withAutoTmux(enabled: autoTmux, sessionName: sessionName);

    test('Mosh 开启自动进 tmux：单次引导直接绑定已核实 TmuxClientBinding', () async {
      final ssh = _AutoTmuxMoshSsh(resolvedTarget: sampleTarget);
      final tmux = _ClientMatchingTmux(
        const TmuxClientBinding(
          target: sampleTarget,
          clientTty: '/dev/pts/6',
          clientPid: 8801,
        ),
      );
      final coordinator = MoshBootstrapCoordinator(ssh, plugin, tmux: tmux);
      final host = moshHost(sessionName: 'shun');
      final plan =
          resolveRoutePlan(host, hosts: [host], proxyProfiles: const []);
      final terminal = GhosttyTerminalAdapter();
      final attempt = ConnectionAttempt();

      final tab = await coordinator.connect(
        sessionId: 'm-tab',
        host: host,
        plan: plan,
        verifyHostKey: (_, __, ___) async => true,
        terminal: terminal,
        attempt: attempt,
      );
      addTearDown(tab.close);
      expect(ssh.autoBootstraps, 1);
      expect(ssh.plainBootstraps, 0);
      expect(tab.tmux?.target, sampleTarget);
      expect(tab.tmux?.clientTty, '/dev/pts/6');
    });

    test('Mosh 开启自动进 tmux 但远端未装 tmux：平滑退回普通 Mosh 并在终端提示', () async {
      final ssh = _AutoTmuxMoshSsh(
        fallbackNotice: '远端没有安装 tmux，已进入普通终端（没有自动安装）。',
      );
      final coordinator = MoshBootstrapCoordinator(ssh, plugin);
      final host = moshHost();
      final plan =
          resolveRoutePlan(host, hosts: [host], proxyProfiles: const []);
      final terminal = GhosttyTerminalAdapter();
      final attempt = ConnectionAttempt();

      final tab = await coordinator.connect(
        sessionId: 'm-fallback',
        host: host,
        plan: plan,
        verifyHostKey: (_, __, ___) async => true,
        terminal: terminal,
        attempt: attempt,
      );
      addTearDown(tab.close);
      await pumpEventQueue();
      expect(ssh.autoBootstraps, 1);
      expect(tab.tmux, isNull);
      expect(terminal.allText(), contains('[tmux]'));
      expect(terminal.allText(), contains('远端没有安装 tmux'));
    });
  });

  group('HostEditor 自动进 tmux 开关与校验（R71）', () {
    const secureStorage =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

    testWidgets('默认收起摘要不变；打开自动进 tmux 后摘要显示且拦截非法 # 名称', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(secureStorage, (call) async => null);
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();

      HostProfile? saved;
      final existing = HostProfile({
        'id': 'h1',
        'label': 'web',
        'hostname': 'web.example.com',
        'port': 22,
        'username': 'deploy',
        'protocol': 'ssh',
      });

      await tester.pumpWidget(ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
        ],
        child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                onPressed: () async {
                  saved = await showModalBottomSheet<HostProfile>(
                    context: context,
                    isScrollControlled: true,
                    enableDrag: false,
                    builder: (_) => HostEditor(host: existing),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('连接路径、启动命令、超时等'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const ValueKey('advanced-all')));
      await tester.tap(find.byKey(const ValueKey('advanced-all')));
      await tester.pumpAndSettle();

      final toggle = find.byKey(const ValueKey('host-auto-tmux'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.text('自动进 tmux'), findsOneWidget);

      final nameField = find.byKey(const ValueKey('host-auto-tmux-name'));
      await tester.ensureVisible(nameField);
      await tester.enterText(nameField, '#(id)');
      await tester.tap(find.byKey(const ValueKey('host-editor-save')));
      await tester.pumpAndSettle();
      expect(saved, isNull);
      expect(find.textContaining('不能含 #'), findsOneWidget);

      await tester.enterText(nameField, 'ops-main');
      await tester.tap(find.byKey(const ValueKey('host-editor-save')));
      await tester.pumpAndSettle();
      expect(saved, isNotNull);
      expect(saved!.autoEnterTmux, isTrue);
      expect(saved!.autoTmuxSessionName, 'ops-main');
    });
  });

  group('TmuxQuickBar 与会话加星（R80）', () {
    const pip = MethodChannel('top.xdwa.shun/picture_in_picture');
    const secureStorage =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

    ActiveTerminalSession buildTab(
      String id, {
      String protocol = 'ssh',
      String hostId = 'h1',
      TmuxClientBinding? tmux,
      bool hasSsh = true,
    }) =>
        ActiveTerminalSession(
          id: id,
          host: HostProfile({
            'id': hostId,
            'label': 'box',
            'hostname': 'box.example.com',
            'port': 22,
            'username': 'ops',
            'protocol': protocol,
          }),
          terminal: GhosttyTerminalAdapter(),
          verifyHostKey: (_, __, ___) async => true,
          keyboardInteractive: null,
          tmux: tmux,
          sshClients:
              hasSsh ? [SSHClient(_QuietSocket(), username: 'ops')] : const [],
        );

    testWidgets('普通终端隐藏快捷栏；tmux 标签（含借同主机 SSH 的 Mosh 标签）执行一键鼠标与快捷分屏/窗口/分离',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(pip, (call) async => null);
      messenger.setMockMethodCallHandler(secureStorage, (call) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(pip, null));
      addTearDown(
          () => messenger.setMockMethodCallHandler(secureStorage, null));
      tester.view.physicalSize = const Size(1440, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);
      final strategy = tester.binding.schedulingStrategy;
      tester.binding.schedulingStrategy =
          ({required int priority, required SchedulerBinding scheduler}) =>
              true;
      addTearDown(() => tester.binding.schedulingStrategy = strategy);

      final repository = await VaultRepository.open();
      await tester.runAsync(() async {
        await repository.saveVault(VaultData.fromJson({
          'hosts': [
            {
              'id': 'h1',
              'label': 'box',
              'hostname': 'box.example.com',
              'port': 22,
              'username': 'ops',
              'protocol': 'ssh',
            }
          ],
        }));
      });

      final fakeTmux = _RecordingQuickTmux(
        readyProbe([
          row(r'$0', 'alpha'),
          row(r'$3', 'shun'),
          row(r'$5', 'prod'),
        ]),
      );
      const binding = TmuxClientBinding(
        target: sampleTarget,
        clientTty: '/dev/pts/4',
        clientPid: 4100,
      );
      final plainTab = buildTab('plain');
      final moshTmuxTab = buildTab(
        'mosh-tmux',
        protocol: 'mosh',
        tmux: binding,
        hasSsh: false,
      );
      final companionSshTab = buildTab('ssh-helper', hasSsh: true);
      addTearDown(plainTab.close);
      addTearDown(moshTmuxTab.close);
      addTearDown(companionSshTab.close);

      late _TestSessionController controller;
      final container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        tmuxServiceProvider.overrideWithValue(fakeTmux),
        portForwardControllerProvider.overrideWith((ref) => _EmptyForwards()),
        sessionControllerProvider.overrideWith(
          (ref) => controller = _TestSessionController(
            ref.read(vaultControllerProvider.notifier),
            ref,
            SessionState(
              sessions: [plainTab, moshTmuxTab, companionSshTab],
              activeIndex: 0,
            ),
          ),
        ),
      ]);
      addTearDown(container.dispose);
      await tester.runAsync(
        () => container.read(vaultControllerProvider.notifier).ready(),
      );

      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: TerminalScreen()),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 300));

      // 普通 shell 标签不显示 TmuxQuickBar
      expect(find.byKey(const ValueKey('tmux-quick-bar')), findsNothing);

      // 切换到 Mosh-tmux 标签：自动借用 companionSshTab 渲染并操作快捷栏
      controller.activate(1);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tmux-quick-bar')), findsOneWidget);
      expect(find.text('鼠标'), findsOneWidget);

      // 一键开启会话级鼠标
      await tester.tap(find.byKey(const ValueKey('tmux-quick-mouse')));
      await tester.pumpAndSettle();
      expect(fakeTmux.mouseCalls, [(r'$3', true)]);
      expect(find.text('鼠标开'), findsOneWidget);

      // 再点一键恢复全局鼠标设置
      await tester.tap(find.byKey(const ValueKey('tmux-quick-mouse')));
      await tester.pumpAndSettle();
      expect(fakeTmux.mouseCalls.last, (r'$3', false));
      expect(find.text('鼠标关'), findsOneWidget);

      // 窗口/分屏/缩放/分离动作依次触发受控命令
      for (final (chipId, expected) in [
        ('tmux-quick-new-window', TmuxQuickAction.newWindow),
        ('tmux-quick-split-h', TmuxQuickAction.splitHorizontal),
        ('tmux-quick-split-v', TmuxQuickAction.splitVertical),
        ('tmux-quick-next-pane', TmuxQuickAction.nextPane),
        ('tmux-quick-prev-window', TmuxQuickAction.previousWindow),
        ('tmux-quick-next-window', TmuxQuickAction.nextWindow),
        ('tmux-quick-zoom', TmuxQuickAction.toggleZoom),
      ]) {
        final chip = find.byKey(ValueKey(chipId));
        await tester.ensureVisible(chip);
        await tester.tap(chip);
        await tester.pumpAndSettle();
        expect(fakeTmux.quickCalls.last, (r'$3', expected));
      }

      final detachChip = find.byKey(const ValueKey('tmux-quick-detach'));
      await tester.ensureVisible(detachChip);
      await tester.tap(detachChip);
      await tester.pumpAndSettle();
      expect(fakeTmux.detached, [('/dev/pts/4', 4100)]);

      // 点会话切换胶囊打开 TmuxPickerSheet 并给 prod 加星，验证置顶与持久化
      final sessionsChip = find.byKey(const ValueKey('tmux-quick-sessions'));
      await tester.ensureVisible(sessionsChip);
      await tester.tap(sessionsChip);
      await tester.pumpAndSettle();
      expect(find.byType(TmuxPickerSheet), findsOneWidget);

      await tester.runAsync(() async {
        await container
            .read(vaultControllerProvider.notifier)
            .toggleStarredTmuxSession('h1', 'prod');
      });
      await tester.pumpAndSettle();

      final prodY =
          tester.getTopLeft(find.byKey(const ValueKey(r'tmux-pick-$5'))).dy;
      final alphaY =
          tester.getTopLeft(find.byKey(const ValueKey(r'tmux-pick-$0'))).dy;
      expect(prodY, lessThan(alphaY), reason: '星标会话 prod 应排在未加星 alpha 前面');
      expect(
        container
            .read(vaultControllerProvider)
            .data!
            .hosts
            .single
            .starredTmuxSessions,
        ['prod'],
      );
    });

    testWidgets('TmuxManagerPanel 支持星标置顶与点击星标回调', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final tab = buildTab('ssh-panel');
      addTearDown(tab.close);
      final toggled = <String>[];
      final service = _RecordingQuickTmux(
        readyProbe([row(r'$0', 'alpha'), row(r'$5', 'prod')]),
      );

      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: Scaffold(
          body: TmuxManagerPanel(
            session: tab,
            snippets: const [],
            starredNames: const {'prod'},
            onToggleStar: toggled.add,
            service: service,
            refreshInterval: const Duration(hours: 1),
            onAttach: (_) async {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      final prodCardY =
          tester.getTopLeft(find.byKey(const ValueKey(r'70$5'))).dy;
      final alphaCardY =
          tester.getTopLeft(find.byKey(const ValueKey(r'70$0'))).dy;
      expect(prodCardY, lessThan(alphaCardY));

      await tester.tap(find.byKey(const ValueKey(r'tmux-panel-star-$0')));
      await tester.pump();
      expect(toggled, ['alpha']);
    });
  });
}

class _FakeSshClient extends Fake implements SSHClient {
  @override
  bool get isClosed => false;

  @override
  Future<void> close() async {}
}

class _ScriptedTmuxService extends TmuxService {
  _ScriptedTmuxService(this._probes, {this.createError});

  final List<TmuxProbe> _probes;
  final Object? createError;
  var _index = 0;
  final createdCalls = <(String, String)>[];

  @override
  Future<TmuxProbe> probe(SSHClient client, TmuxSocketSpec socket) async {
    final current = _probes[_index < _probes.length ? _index : _probes.length - 1];
    _index++;
    return current;
  }

  @override
  Future<TmuxTarget> create(
    SSHClient client, {
    required String hostKey,
    required String unixUser,
    required int uid,
    required TmuxSocketSpec socket,
    required String name,
    String startupCommand = '',
  }) async {
    if (createError case final err?) throw err;
    createdCalls.add((name, startupCommand));
    return TmuxTarget(
      hostKey: hostKey,
      unixUser: unixUser,
      uid: uid,
      socket: socket,
      server: const TmuxServerIdentity(
        socketPath: '/tmp/tmux-1000/default',
        pid: 70,
        startTime: 1700000000,
      ),
      sessionId: r'$9',
      sessionCreated: 1700000200,
      displayName: name,
    );
  }
}

class _ClientMatchingTmux extends TmuxService {
  const _ClientMatchingTmux(this.binding);

  final TmuxClientBinding binding;

  @override
  Future<TmuxClientBinding?> clientUnder(
    SSHClient client,
    TmuxTarget target,
    int parentPid,
  ) async =>
      binding;
}

class _AutoTmuxMoshSsh extends SshService {
  _AutoTmuxMoshSsh({this.resolvedTarget, this.fallbackNotice});

  final TmuxTarget? resolvedTarget;
  final String? fallbackNotice;
  var autoBootstraps = 0;
  var plainBootstraps = 0;

  @override
  Future<
      ({
        MoshBootstrapOutcome? fallbackOutcome,
        String? fallbackNotice,
        T? attachedSession,
      })> bootstrapMoshAutoTmux<T>({
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    (int, int) portRange = MoshBootstrap.defaultPortRange,
    String? serverPath,
    String? locale,
    required String autoSessionName,
    String startupCommand = '',
    TmuxService? tmuxOverride,
    required Future<T> Function(
      SSHClient client,
      MoshBootstrapOutcome outcome,
      TmuxTarget target,
    ) thenAttached,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    autoBootstraps++;
    if (resolvedTarget case final target?) {
      final outcome = MoshBootstrapOutcome(
        '10.0.2.2',
        MoshBootstrap.parse(
          utf8.encode(
            '[mosh-server detached, pid = 7700]\nMOSH CONNECT 60101 v450/k6rhyS3hwDL4ejCIQ\n',
          ),
        ),
      );
      final session = await thenAttached(_FakeSshClient(), outcome, target);
      return (
        fallbackOutcome: null,
        fallbackNotice: null,
        attachedSession: session,
      );
    }
    return (
      fallbackOutcome: MoshBootstrapOutcome(
        '10.0.2.2',
        MoshBootstrap.parse(
          utf8.encode('MOSH CONNECT 60101 v450/k6rhyS3hwDL4ejCIQ\n'),
        ),
      ),
      fallbackNotice: fallbackNotice,
      attachedSession: null,
    );
  }

  @override
  Future<MoshBootstrapOutcome> bootstrapMosh({
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    (int, int) portRange = MoshBootstrap.defaultPortRange,
    String? serverPath,
    String? locale,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    plainBootstraps++;
    throw StateError('不应走到普通 bootstrapMosh');
  }
}

class _RecordingQuickTmux extends TmuxService {
  _RecordingQuickTmux(this._probe);

  final TmuxProbe _probe;
  var currentMouse = false;
  final mouseCalls = <(String, bool)>[];
  final quickCalls = <(String, TmuxQuickAction)>[];
  final detached = <(String, int)>[];

  @override
  Future<TmuxProbe> probe(SSHClient client, TmuxSocketSpec socket) async =>
      _probe;

  @override
  Future<bool> queryMouse(SSHClient client, TmuxTarget target) async =>
      currentMouse;

  @override
  Future<void> setMouse(
    SSHClient client,
    TmuxTarget target, {
    required bool enable,
  }) async {
    currentMouse = enable;
    mouseCalls.add((target.sessionId, enable));
  }

  @override
  Future<void> quickAction(
    SSHClient client,
    TmuxTarget target,
    TmuxQuickAction action,
  ) async {
    quickCalls.add((target.sessionId, action));
  }

  @override
  Future<void> detach(SSHClient client, TmuxClientBinding binding) async {
    detached.add((binding.clientTty, binding.clientPid));
  }
}

class _TestSessionController extends SessionController {
  _TestSessionController(
    VaultController vault,
    Ref ref,
    SessionState initial,
  ) : super(SshService(), vault, ref) {
    state = initial;
  }
}

class _EmptyForwards extends PortForwardController {
  @override
  List<ActivePortForward> forwardsOn(ActiveTerminalSession session) => const [];
}

class _QuietSocket implements SSHSocket {
  final _in = StreamController<Uint8List>();
  final _out = StreamController<List<int>>()..stream.listen((_) {});

  @override
  Stream<Uint8List> get stream => _in.stream;
  @override
  StreamSink<List<int>> get sink => _out.sink;
  @override
  Future<void> get done => _in.done;
  @override
  Future<void> close() async => destroy();
  @override
  Future<void> flush() async {}
  @override
  void destroy() {
    unawaited(_in.close());
    unawaited(_out.close());
  }
}
