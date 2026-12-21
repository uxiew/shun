import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/application/connection/connection_diagnosis.dart';
import 'package:shun/application/connection/connection_events.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/ai/ai_cli_launch.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/plugins/mosh_install_hint.dart';
import 'package:shun/domain/connection/route_description.dart';
import 'package:shun/domain/tmux/ai_cli_tmux_run.dart';
import 'package:shun/domain/tmux/tmux_target.dart';
import 'package:shun/domain/connection/tailscale_ssh.dart';
import 'package:shun/infrastructure/ssh/ssh_login_watch.dart';
import 'package:shun/presentation/vault/host_editor.dart';
import 'package:shun/infrastructure/ssh/ssh_identity.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/terminal/terminal_session_adapter.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/transport/proxy_transport.dart';
import 'package:shun/presentation/settings/app_log_screen.dart';
import 'package:shun/presentation/terminal/terminal_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fixtures/net/socks5_fixture.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';

import '../support/prism_test_host.dart';

// R10 / UX04：失败后给出对应真实失败类型的下一步；路线描述只写 App 自己做的事。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HostProfile host(String id, {Map<String, Object?> extra = const {}}) =>
      HostProfile({
        'id': id,
        'label': id,
        'hostname': '$id.example.com',
        'port': 2222,
        'username': 'deploy',
        'protocol': 'ssh',
        ...extra,
      });

  RouteHopException hopError(Object cause) =>
      RouteHopException(0, '目标“web”（web:22）SSH 握手或登录失败：…', cause);

  group('connectionHint 按真实失败类型给下一步', () {
    test('各类失败对应各自的提示', () {
      expect(connectionHint(const RouteConfigException('x')), contains('连接路径'));
      expect(connectionHint(hopError(const SshIdentityException('私钥口令不对'))),
          contains('私钥'));
      expect(connectionHint(hopError(const ProxyHandshakeException('x'))),
          contains('代理之后怎么走由代理决定'));
      expect(connectionHint(hopError(const ConnectStageException('x'))),
          contains('SSH 端口和代理端口是两个不同的端口'));
      expect(connectionHint(hopError(SSHAuthFailError('x'))),
          contains('authorized_keys'));
      expect(connectionHint(hopError(SSHAuthAbortError('x'))),
          contains('把代理端口或别的服务端口填成了 SSH 端口'));
      expect(
          connectionHint(
              RouteHopException(0, '…', SSHAuthAbortError('x'), relayed: true)),
          contains('代理或跳板机之后的那一段断了'));
      expect(connectionHint(hopError(SSHHostkeyError('x'))),
          contains('不要为了连上而接受不认识的指纹'));
      expect(connectionHint(hopError(SSHChannelOpenError(1, 'refused'))),
          contains('AllowTcpForwarding'));
      expect(connectionHint(hopError(const SocketException('x'))),
          contains('VPN'));
    });

    test('R25：指路和现在的界面对得上——引擎在「设置 → 终端」，缺 mosh-server 指到「看安装命令」', () {
      final engine = connectionHint(
          TerminalEngineUnavailableException('ghostty', StateError('x')))!;
      expect(engine, contains('「设置 → 终端」的「终端引擎」'));
      expect(engine, isNot(contains('外观')));
      final mosh = connectionHint(
          const MoshServerMissing(MoshInstallHint(distro: 'Debian')))!;
      expect(mosh, contains('「看安装命令」'));
      expect(mosh, isNot(contains('不会替你安装')), reason: 'R42 起能在 App 里确认后装');
    });

    test('报错自己已经说清的、认不出的：不画蛇添足', () {
      expect(connectionHint(StateError('x')), isNull);
      expect(connectionHint(UnsupportedError('Mosh')), isNull);
    });
  });

  group('连上后在登录前被关：经代理和直连分开说（R15）', () {
    // 接下 TCP 就关：直连时像「端口上不是 SSH」，经代理时也可能是代理之后那一段断了。
    late ServerSocket closer;
    setUp(() async {
      closer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      closer.listen((socket) => socket.destroy());
    });
    tearDown(() => closer.close());

    Future<Object> failure(HostProfile target) async {
      try {
        await SshService().connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'r15-relayed',
          host: target,
          hosts: [target],
          verifyHostKey: (_, __, ___) async => true,
        );
      } catch (error) {
        return error;
      }
      fail('应当失败');
    }

    test('经代理：代理回报连上、随后被关 → 提示也指向代理之后那一段', () async {
      final socks = await Socks5Fixture.start(names: {
        'web.internal': (host: '127.0.0.1', port: closer.port),
      });
      addTearDown(socks.close);
      final error = await failure(HostProfile({
        'id': 'web',
        'label': 'web',
        'hostname': 'web.internal',
        'port': 22,
        'username': 'deploy',
        'protocol': 'ssh',
        'proxyConfig': {
          'type': 'socks5',
          'host': '127.0.0.1',
          'port': socks.port
        },
      }));
      expect(error, isA<RouteHopException>());
      error as RouteHopException;
      expect(error.cause, isA<SSHAuthAbortError>());
      expect(error.relayed, isTrue);
      expect(connectionHint(error), contains('代理或跳板机之后的那一段断了'));
    });

    test('直连：仍按「这个端口上不是 SSH」提示', () async {
      final error = await failure(HostProfile({
        'id': 'web',
        'label': 'web',
        'hostname': '127.0.0.1',
        'port': closer.port,
        'username': 'deploy',
        'protocol': 'ssh',
      }));
      expect(error, isA<RouteHopException>());
      error as RouteHopException;
      expect(error.cause, isA<SSHAuthAbortError>());
      expect(error.relayed, isFalse);
      expect(connectionHint(error), contains('把代理端口或别的服务端口填成了 SSH 端口'));
    });
  });

  group('拨不通：写用户填的地址和人话原因，不甘 SocketException 原文（R25 / UX04）', () {
    // 先占一个端口再关掉：那个端口上没人听，拨过去就是「拒绝连接」。
    late int closed;
    setUp(() async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      closed = socket.port;
      await socket.close();
    });

    Future<RouteHopException> failure(Map<String, Object?> extra,
        {TcpDialer? dialer}) async {
      final target = HostProfile({
        'id': 'web',
        'label': 'web',
        'hostname': '127.0.0.1',
        'port': closed,
        'username': 'deploy',
        'protocol': 'ssh',
        ...extra,
      });
      try {
        await SshService(dialer: dialer).connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'ux04-dial',
          host: target,
          hosts: [target],
          verifyHostKey: (_, __, ___) async => true,
        );
      } on RouteHopException catch (error) {
        return error;
      }
      fail('应当失败');
    }

    int count(String text, String part) => part.allMatches(text).length;

    test('直连：地址只写一遍（前面「目标“web”（地址）」已经写了）', () async {
      final error = await failure(const {});
      expect(error.cause, isA<ConnectStageException>());
      expect(error.message, contains('目标“web”（127.0.0.1:$closed）直连失败：对方拒绝连接'));
      expect(count(error.message, '127.0.0.1:$closed'), 1,
          reason: error.message);
      expect(error.message, isNot(contains('SocketException')));
      expect(connectionHint(error), contains('VPN'));
    });

    test('直连超时：地址也只写一遍，秒数照写', () async {
      final error = await failure(const {'sshTcpConnectTimeoutSeconds': 1},
          dialer: (host, port, {timeout}) => Completer<Socket>().future);
      expect(error.message, contains('直连失败：TCP 连接超时（1 秒）'));
      expect(count(error.message, '127.0.0.1:$closed'), 1,
          reason: error.message);
    });

    test('经代理：说的是代理那个地址，不是手机这头的随机端口', () async {
      final error = await failure({
        'hostname': 'web.internal',
        'port': 22,
        'proxyConfig': {'type': 'socks5', 'host': '127.0.0.1', 'port': closed},
      });
      expect(error.cause, isA<ConnectStageException>());
      expect(error.message, contains('连不上代理 127.0.0.1:$closed：对方拒绝连接'));
      // 拨的是代理、前面写的是目标：两个地址各写一遍，代理地址不能省。
      expect(error.message, contains('目标“web”（web.internal:22）经代理连接失败'));
      expect(error.message, isNot(contains('port =')));
    });
  });

  group('路线描述', () {
    test('经代理的一段注明代理之后 App 看不到；SSH 端口和代理端口分开写', () {
      final plan = resolveRoutePlan(
        host('web', extra: {
          'hostChain': {
            'hostIds': ['edge'],
          },
          'proxyConfig': {'type': 'socks5', 'host': '127.0.0.1', 'port': 1080},
        }),
        hosts: [
          host('edge', extra: {'port': 22})
        ],
        proxyProfiles: const [],
      );
      final legs = describeRoute(plan);
      expect(legs.map((l) => l.title), [
        '手机',
        'SOCKS5 代理',
        '跳板机“edge”',
        '目标“web”',
      ]);
      expect(legs[1].detail, '127.0.0.1:1080（代理之后怎么走由代理决定，App 看不到）');
      expect(legs[2].detail, 'deploy@edge.example.com:22');
      expect(legs[3].detail, 'SSH deploy@web.example.com:2222');
      expect(routeSummary(plan), '手机 → SOCKS5 代理 → 跳板机“edge” → 目标“web”');
    });
  });

  testWidgets('失败页：显示错误、下一步、这次实际走的路线', (tester) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
            (call) async => null);
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final target = host('web', extra: {
      'proxyConfig': {'type': 'socks5', 'host': '127.0.0.1', 'port': 1080},
    });
    final plan =
        resolveRoutePlan(target, hosts: const [], proxyProfiles: const []);
    final failed = PendingTerminalConnection(
      id: 'p1',
      host: target,
      phase: PendingConnectionPhase.failed,
      error: RouteHopException(
        0,
        '目标“web”（web.example.com:2222）SSH 握手或登录失败：登录完成前连接被对方关闭',
        SSHAuthAbortError('closed'),
        relayed: true,
      ),
      routePlan: plan,
    );
    await tester.pumpWidget(ProviderScope(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        connectionEventStoreProvider
            .overrideWithValue(MemoryConnectionEventStore()),
        sessionControllerProvider.overrideWith((ref) => _Seeded(
              ref.read(vaultControllerProvider.notifier),
              ref,
              SessionState(pendingConnections: [failed], activePendingId: 'p1'),
            )),
      ],
      child: const MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: Scaffold(body: TerminalScreen()),
      ),
    ));
    await tester.pump();
    expect(find.text('连接失败'), findsOneWidget);
    expect(
        find.byKey(const ValueKey('connection-failure-hint')), findsOneWidget);
    expect(find.textContaining('代理或跳板机之后的那一段断了'), findsOneWidget);
    expect(find.text('这次实际走的路线'), findsOneWidget);
    expect(find.text('2. SOCKS5 代理'), findsOneWidget);
    expect(find.text('SSH deploy@web.example.com:2222'), findsOneWidget);

    // R25：失败页上能打开这台主机的连接记录（只是看本机记录，不重试）。
    final log = find.byKey(const ValueKey('connection-failure-log'));
    expect(log, findsOneWidget);
    await tester.ensureVisible(log);
    await tester.tap(log);
    await tester.pumpAndSettle();
    expect(find.byType(AppLogScreen), findsOneWidget);
  });

  group('失败页的「重试」', () {
    late _Recording controller;

    Future<void> open(
        WidgetTester tester, PendingTerminalConnection failed) async {
      tester.view.physicalSize = const Size(900, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel(
                  'plugins.it_nomads.com/flutter_secure_storage'),
              (call) async => null);
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
          connectionEventStoreProvider
              .overrideWithValue(MemoryConnectionEventStore()),
          sessionControllerProvider
              .overrideWith((ref) => controller = _Recording(
                    ref.read(vaultControllerProvider.notifier),
                    ref,
                    SessionState(
                        pendingConnections: [failed],
                        activePendingId: failed.id),
                  )),
        ],
        child: const MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: Scaffold(body: TerminalScreen())),
      ));
      await tester.pump();
    }

    Future<void> saveInVault(WidgetTester tester, HostProfile host) =>
        ProviderScope.containerOf(tester.element(find.byType(TerminalScreen)))
            .read(vaultControllerProvider.notifier)
            .upsertHost(host);

    PendingTerminalConnection failedDirect({required bool retryable}) {
      final target = host('web');
      return PendingTerminalConnection(
        id: 'p1',
        host: target,
        phase: PendingConnectionPhase.failed,
        error: const SocketException('Connection refused'),
        routePlan:
            resolveRoutePlan(target, hosts: const [], proxyProfiles: const []),
        retryable: retryable,
      );
    }

    testWidgets('直连不画路线；点「重试」关掉这张卡片、按同一台主机再连一次', (tester) async {
      await open(tester, failedDirect(retryable: true));
      expect(find.text('连接失败'), findsOneWidget);
      expect(find.text('这次实际走的路线'), findsNothing,
          reason: '直连只有「手机 → 目标」，等于把地址再写一遍');

      await tester.tap(find.byKey(const ValueKey('retry-failed-connection')));
      await tester.pump();
      expect(controller.connected.map((h) => h.id), ['web']);
      expect(controller.state.pendingConnections, isEmpty,
          reason: '旧的失败卡片关掉，新的一次自己开卡片');
    });

    PendingTerminalConnection failedTailscale(
      Object error, {
      Map<String, dynamic> extra = const {},
      String address = '100.64.0.9',
    }) {
      final target = HostProfile({
        ...host('web').data,
        'hostname': address,
        ...extra,
      });
      return PendingTerminalConnection(
        id: 'p1',
        host: target,
        phase: PendingConnectionPhase.failed,
        error: error,
        routePlan:
            resolveRoutePlan(target, hosts: const [], proxyProfiles: const []),
        retryable: true,
      );
    }

    final hint = find.byKey(const ValueKey('connection-failure-hint'));
    final command = find.byKey(const ValueKey('tailscale-fix-command'));

    testWidgets('UXR06：没开 Tailscale SSH：给命令能复制；不自动重试', (tester) async {
      await open(
        tester,
        failedTailscale(
          const TailscaleLoginDenied(null, refusedNone: true),
          extra: {sshLoginModeKey: 'tailscale'},
        ),
      );
      expect(
          find.descendant(
              of: hint, matching: find.textContaining('没开 Tailscale SSH')),
          findsOneWidget);
      expect(tester.widget<SelectableText>(command).data,
          'sudo tailscale set --ssh');
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.tap(find.byKey(const ValueKey('tailscale-fix-copy')));
      await tester.pump();
      expect(copied, 'sudo tailscale set --ssh');
      expect(controller.connected, isEmpty, reason: '一次失败不自动重试');
    });

    testWidgets('UXR06：策略拒绝、普通 SSH 碰上 check：说原来的话，不给命令', (tester) async {
      await open(
        tester,
        failedTailscale(
          const TailscaleLoginDenied('policy'),
          extra: {sshLoginModeKey: 'tailscale'},
        ),
      );
      expect(find.descendant(of: hint, matching: find.textContaining('访问策略')),
          findsOneWidget);
      expect(command, findsNothing);
    });

    // 真实连接失败都包成 RouteHopException（SshService._atHop）。第一版只测了裸 SocketException，
    // 条件写反了也是绿的，真 App 里这句提示一次都不出现。
    const dialFailed =
        RouteHopException(0, '直连失败', SocketException('timed out'));

    testWidgets('UXR06：手机没连 tailnet：Tailscale 地址说打开 App', (tester) async {
      await open(tester, failedTailscale(dialFailed));
      expect(
          find.descendant(
              of: hint, matching: find.textContaining('连上 tailnet')),
          findsOneWidget);
    });

    testWidgets('UXR06：不是 Tailscale 地址：还是通用提示', (tester) async {
      await open(tester, failedTailscale(dialFailed, address: '192.0.2.9'));
      expect(find.textContaining('连上 tailnet'), findsNothing);
      expect(
          find.descendant(of: hint, matching: find.textContaining('手机连不到这个地址')),
          findsOneWidget);
    });

    testWidgets('UXR06：手机没连 tailnet 给「打开 Tailscale」，没装说一声，都不重连',
        (tester) async {
      var result = true;
      var calls = 0;
      const channel = MethodChannel('top.xdwa.shun/tailscale_app');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
          (call) async {
        calls++;
        return result;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));
      await open(tester, failedTailscale(dialFailed));
      final button = find.byKey(const ValueKey('tailscale-fix-open'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pump();
      expect(calls, 1);
      expect(find.text('没找到 Tailscale App'), findsNothing);

      result = false;
      await tester.tap(button);
      await tester.pump();
      expect(calls, 2);
      expect(find.text('没找到 Tailscale App'), findsOneWidget);
      expect(controller.connected, isEmpty);
    });

    test('UXR06：只有手机自己拨的 tailnet 地址才说手机没连 tailnet', () {
      HostProfile profile(String id, String address,
              [Map<String, dynamic> extra = const {}]) =>
          HostProfile({
            ...host(id).data,
            'id': id,
            'hostname': address,
            ...extra,
          });
      bool opensApp(HostProfile target, RouteHopException error,
          {List<HostProfile> hosts = const []}) {
        final route =
            resolveRoutePlan(target, hosts: hosts, proxyProfiles: const []);
        return tailscaleFix(target, error, route: route)?.openApp ?? false;
      }

      final direct = profile('t', '100.64.0.9');
      expect(opensApp(direct, dialFailed), isTrue);
      expect(
          opensApp(
              direct,
              const RouteHopException(0, '经代理连接失败', SocketException('x'),
                  relayed: true)),
          isFalse,
          reason: '经代理：代理之后那段 App 看不到');

      final publicJump = profile('j', '192.0.2.1');
      final behindPublicJump = profile('t', '100.64.0.9', {
        'hostChain': {
          'hostIds': ['j'],
        },
      });
      expect(
          opensApp(behindPublicJump, dialFailed, hosts: [publicJump]), isFalse,
          reason: '拨的是公网跳板，和手机连没连 tailnet 无关');

      final tailnetJump = profile('j', '100.64.0.1');
      expect(
          opensApp(behindPublicJump, dialFailed, hosts: [tailnetJump]), isTrue,
          reason: '跳板本身在 tailnet 上，手机拨不通就是没连');
      expect(
          opensApp(
              behindPublicJump,
              const RouteHopException(1, '跳板之后', SocketException('x'),
                  relayed: true),
              hosts: [tailnetJump]),
          isFalse,
          reason: '第二跳是跳板转发的，不是手机拨的');
    });

    testWidgets('UXR06：不是手机这头的问题不给「打开 Tailscale」', (tester) async {
      await open(tester,
          failedTailscale(const TailscaleLoginDenied(null, refusedNone: true)));
      expect(find.byKey(const ValueKey('tailscale-fix-open')), findsNothing);
    });

    testWidgets('UXR06：保险库里有这台才给「改认证方式或路线」，点了进编辑器，不重连', (tester) async {
      final pending = failedTailscale(const SocketException('timed out'));
      await open(tester, pending);
      final edit = find.byKey(const ValueKey('tailscale-fix-edit'));
      expect(edit, findsNothing, reason: '这台不在保险库里');

      await saveInVault(tester, pending.host);
      await tester.pump();
      await tester
          .tap(find.byKey(const ValueKey('terminal-connection-status-dialog')));
      await tester.pump();
      expect(edit, findsOneWidget);
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      expect(find.byType(HostEditor), findsOneWidget);
      expect(controller.connected, isEmpty);
    });

    testWidgets('附着 tmux、启动 AI 工具、换方式这类失败不给「重试」，只能关掉', (tester) async {
      await open(tester, failedDirect(retryable: false));
      expect(
          find.byKey(const ValueKey('retry-failed-connection')), findsNothing);
      expect(find.byKey(const ValueKey('close-failed-connection')),
          findsOneWidget);
      // 绕过界面直接调也不连。
      expect(await controller.retryPending('p1', (_, __, ___) async => true),
          isFalse);
      expect(controller.connected, isEmpty);
      expect(controller.state.pendingConnections, hasLength(1));
    });
  });
}

class _Seeded extends SessionController {
  _Seeded(VaultController vault, Ref ref, SessionState initial)
      : super(SshService(), vault, ref) {
    state = initial;
  }
}

/// 只记「要连哪台」，不拨号：重试该不该发生、连的是不是同一台，看这里。
class _Recording extends _Seeded {
  _Recording(super.vault, super.ref, super.initial);

  final connected = <HostProfile>[];

  @override
  Future<bool> connect(
    HostProfile host,
    HostKeyVerifier verifyHostKey, {
    KeyboardInteractiveHandler? keyboardInteractive,
    RoutePlan? routePlan,
    TmuxTarget? tmuxAttach,
    AiCliLaunchSpec? aiLaunch,
    AiCliTmuxRun? aiTmuxRun,
    void Function(ActiveTerminalSession)? onOpened,
    ConnectionEventKind eventKind = ConnectionEventKind.open,
    bool allowRetry = true,
  }) async {
    connected.add(host);
    return false;
  }
}
