import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/domain/models/container_overview.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/models/server_stats.dart';
import 'package:shun/domain/models/system_management.dart';
import 'package:shun/infrastructure/ssh/container_overview_service.dart';
import 'package:shun/infrastructure/ssh/server_monitor_service.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/infrastructure/tmux/tmux_protocol.dart'
    show isPortableScript;
import 'package:shun/presentation/server/server_overview_panel.dart';
import 'package:shun/presentation/server/server_resource_chart.dart';

import '../support/prism_test_host.dart';

void main() {
  group('ContainerOverviewService 协议与结构化解析（R53）', () {
    test('只读探测脚本跨 shell 可移植，绝不调用 sudo 或修改服务状态', () {
      expect(isPortableScript(containerOverviewProbeScript), isTrue);
      final command = containerOverviewProbeCommand();
      expect(command, startsWith("sh -c '"));
      expect(command, isNot(contains('sudo')));
      expect(command, isNot(contains('systemctl start')));
      expect(command, isNot(contains('usermod')));
    });

    test('分别解析 Docker 无权限、Podman JSON 数组列表与其他运行时声明，不把无权限伪报为 0 容器', () {
      final podmanContainers = jsonEncode([
        {
          'Id': 'abcdef1234567890',
          'Names': ['api\u202e-spoof'],
          'Image': 'ghcr.io/demo/api:1.2',
          'State': 'running',
          'Status': 'Up 3 hours',
          'Ports': [
            {'host_port': 8080, 'container_port': 80, 'protocol': 'tcp'},
          ],
        },
        {
          'Id': 'fedcba0987654321',
          'Names': ['job-runner'],
          'Image': 'alpine:3.22',
          'State': 'exited',
          'Status': 'Exited (0) 5 minutes ago',
          'Ports': [],
        },
      ]);
      final raw = [
        '@@RT\tdocker\tinstalled\tDocker version 27.3.1',
        '@@RC\tdocker\t1',
        'Got permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock',
        '@@END\tdocker',
        '@@RT\tpodman\tinstalled\tpodman version 5.2.2',
        '@@RC\tpodman\t0',
        podmanContainers,
        '@@END\tpodman',
        '@@RT\tnerdctl\tdetected\tnerdctl version 2.0.0',
        '@@RT\tincus\tmissing\t',
        '@@RT\tlxc\tmissing\t',
      ].join('\n');

      final overview = parseContainerOverview(
        raw,
        sampledAt: DateTime(2026, 12, 25, 12),
      );
      expect(
        overview.presentRuntimes.map((r) => r.kind).toList(),
        [
          ContainerRuntimeKind.docker,
          ContainerRuntimeKind.podman,
          ContainerRuntimeKind.nerdctl,
        ],
      );

      final docker = overview.runtimes.firstWhere(
        (r) => r.kind == ContainerRuntimeKind.docker,
      );
      expect(docker.availability, ContainerRuntimeAvailability.permissionDenied);
      expect(docker.containers, isEmpty);
      expect(docker.problem, contains('不请求 sudo'));

      final podman = overview.runtimes.firstWhere(
        (r) => r.kind == ContainerRuntimeKind.podman,
      );
      expect(podman.availability, ContainerRuntimeAvailability.accessible);
      expect(podman.runningCount, 1);
      expect(podman.stoppedCount, 1);
      expect(podman.containers.first.name, isNot(contains('\u202e')),
          reason: '双向控制字符必须被转义过滤');
      expect(podman.containers.first.ports, '8080->80/tcp');
      expect(podman.containers.first.state, DockerContainerState.running);

      final nerdctl = overview.runtimes.firstWhere(
        (r) => r.kind == ContainerRuntimeKind.nerdctl,
      );
      expect(nerdctl.availability, ContainerRuntimeAvailability.detectedOnly);
      expect(nerdctl.version, 'nerdctl version 2.0.0');
    });

    test('区分守护进程未运行、损坏 JSON 与单运行时数量上限', () {
      final manyLines = [
        for (var i = 0; i < 105; i++)
          jsonEncode({
            'ID': 'cid$i',
            'Names': 'c-$i',
            'Image': 'busybox',
            'State': 'running',
            'Status': 'Up 1m',
          }),
      ].join('\n');
      final raw = [
        '@@RT\tdocker\tinstalled\tDocker 27',
        '@@RC\tdocker\t0',
        manyLines,
        '@@END\tdocker',
        '@@RT\tpodman\tinstalled\tpodman 5',
        '@@RC\tpodman\t125',
        'Cannot connect to Podman. connection refused',
        '@@END\tpodman',
      ].join('\n');

      final overview = parseContainerOverview(raw);
      final docker = overview.runtimes.firstWhere(
        (r) => r.kind == ContainerRuntimeKind.docker,
      );
      expect(docker.availability, ContainerRuntimeAvailability.accessible);
      expect(
        docker.containers.length,
        containerOverviewMaxContainersPerRuntime,
      );
      expect(docker.truncated, isTrue);

      final podman = overview.runtimes.firstWhere(
        (r) => r.kind == ContainerRuntimeKind.podman,
      );
      expect(podman.availability, ContainerRuntimeAvailability.daemonStopped);

      final broken = parseContainerOverview([
        '@@RT\tdocker\tinstalled\tDocker 27',
        '@@RC\tdocker\t0',
        '{not-valid-json',
        '@@END\tdocker',
      ].join('\n'));
      expect(
        broken.runtimes.first.availability,
        ContainerRuntimeAvailability.failed,
      );
    });
  });

  group('ServerResourceChart 趋势曲线与触控冻结（R53）', () {
    final start = DateTime(2026, 12, 25, 12);

    List<ServerStats> samples() {
      final parser = ServerMonitorService();
      parser.parse('CPU=100 100\nMEM=1000 200', sampledAt: start);
      return [
        parser.parse(
          'CPU=200 180\nMEM=1000 250',
          sampledAt: start,
        ),
        parser.parse(
          'CPU=300 230\nMEM=1000 500',
          sampledAt: start.add(const Duration(seconds: 90)),
        ),
        parser.parse(
          'CPU=400 250\nMEM=1000 750',
          sampledAt: start.add(const Duration(minutes: 3)),
        ),
      ];
    }

    Widget host(
      List<ServerStats> list, {
      bool stale = false,
      ThemeData? theme,
    }) =>
        MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          theme: theme,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: ServerResourceChart(samples: list, stale: stale),
              ),
            ),
          ),
        );

    testWidgets('主题色图例、按住冻结时间轴、拖动查看 CPU/内存百分比与断开置灰标记', (tester) async {
      final list = samples();
      final light = ThemeData();
      await tester.pumpWidget(host(list, theme: light));
      await tester.pumpAndSettle();

      expect(find.text('12:00:00'), findsOneWidget);
      expect(find.text('12:01:30'), findsOneWidget);
      expect(find.text('12:03:00'), findsOneWidget);
      expect(find.byKey(const ValueKey('resource-chart-stale')), findsNothing);

      final rect = tester.getRect(
        find.byKey(const ValueKey('resource-chart-touch-area')),
      );
      final gesture = await tester.startGesture(rect.center);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('resource-chart-tooltip')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('resource-selected-time')))
            .data,
        '12:01:30',
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('resource-selected-cpu')))
            .data,
        '50.0%',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('resource-selected-memory')),
            )
            .data,
        '50.0%',
      );

      // 按住期间来了新采样，时间轴保持冻结不跳走
      final newer = ServerMonitorService().parse(
        'CPU_PERCENT=90\nMEM=1000 900',
        sampledAt: start.add(const Duration(minutes: 4)),
      );
      await tester.pumpWidget(host([...list, newer], theme: light));
      expect(find.text('12:04:00'), findsNothing);

      await gesture.up();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('resource-chart-tooltip')),
        findsNothing,
      );
      expect(find.text('12:04:00'), findsOneWidget);

      await tester.pumpWidget(host(list, stale: true, theme: light));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('resource-chart-stale')),
        findsOneWidget,
      );
    });
  });

  group('ServerOverviewPanel 只读容器概览集成与断线收敛（R53）', () {
    testWidgets('在线单次只读探测展示各运行时状态与容器摘要；断开后标旧数据且不再轮询', (tester) async {
      final session = ActiveTerminalSession(
        id: 'r53-live',
        host: HostProfile({'id': 'h1', 'label': 'Prod'}),
        terminal: GhosttyTerminalAdapter(),
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
      );
      addTearDown(session.close);

      final monitorService = _StaticMonitorService();
      final monitor = SessionMonitor(session, service: monitorService);
      addTearDown(monitor.dispose);
      session.monitor = monitor;

      var probeCount = 0;
      final containerService = ContainerOverviewService(
        runner: (_, command) async {
          probeCount++;
          return (
            output: [
              '@@RT\tdocker\tinstalled\tDocker 27.3',
              '@@RC\tdocker\t1',
              'permission denied while trying to connect to /var/run/docker.sock',
              '@@END\tdocker',
              '@@RT\tpodman\tinstalled\tpodman 5.2',
              '@@RC\tpodman\t0',
              jsonEncode([
                {
                  'Id': '112233445566',
                  'Names': ['caddy-edge'],
                  'Image': 'caddy:2.9',
                  'State': 'running',
                  'Status': 'Up 2 days',
                  'Ports': '443/tcp',
                },
              ]),
              '@@END\tpodman',
              '@@RT\tnerdctl\tdetected\tnerdctl 2.0',
            ].join('\n'),
            truncated: false,
            exitCode: 0,
          );
        },
      );

      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: prismTestDelegates,
        builder: prismTestBuilder,
        home: Scaffold(
          body: ServerOverviewPanel(
            session: session,
            containerService: containerService,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(probeCount, 1, reason: '打开概览只发一次只读探测，不驻留高频容器轮询');
      expect(find.text('CPU 与内存趋势'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('container-overview-card')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('容器只读概览'), findsOneWidget);
      expect(find.text('无权限（不用 sudo）'), findsOneWidget);
      expect(find.text('运行 1 · 暂停 0 · 停止 0'), findsOneWidget);
      expect(find.text('仅声明已安装'), findsOneWidget);
      expect(find.text('caddy-edge (Podman)'), findsOneWidget);

      // 会话断开后：停止监控，趋势图与容器卡片都标明断开前的数据，且不再发任何探测
      session.connected = false;
      monitor.stop();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('container-overview-stale')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 10));
      expect(probeCount, 1);
    });
  });
}

class _StaticMonitorService extends ServerMonitorService {
  final _parser = ServerMonitorService();
  var _tick = 0;

  @override
  Future<ServerStats> poll(ActiveTerminalSession session) async {
    _tick++;
    return _parser.parse(
      'CORES=4\nCPU=${_tick * 100} ${_tick * 70}\nMEM=4096 2048\nNET=1024 2048',
      sampledAt: DateTime(2026, 12, 25, 12).add(Duration(seconds: _tick * 3)),
    );
  }
}
