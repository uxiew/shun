import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';

import '../../domain/models/container_overview.dart';
import '../../domain/models/system_management.dart' show DockerContainerState;
import '../tmux/tmux_protocol.dart' show displaySafe, isPortableScript;
import 'ssh_lease.dart';
import 'ssh_service.dart';

/// R53 只读容器探测最大读取字节数与单个运行时最大解析容器数。
const containerOverviewMaxBytes = 128 * 1024;
const containerOverviewMaxContainersPerRuntime = 100;

/// 固定受限只读探测脚本（R53）：
/// - 不含单引号、`!`、连续反斜杠或换行，跨 sh/bash/zsh/fish/csh 登录 shell 原样交给 `sh -c`。
/// - 不拼接任何外部输入，不调用 sudo，不启动 daemon，不改用户组。
/// - Docker 与 Podman 分别限制行数与单行长度；nerdctl / incus / lxc 只查命令存在与首行版本。
const containerOverviewProbeScript = r'LC_ALL=C; export LC_ALL; '
    r'if command -v docker >/dev/null 2>&1; then '
    r'printf "@@RT\tdocker\tinstalled\t%s\n" "$(docker --version 2>&1 | head -n 1 | cut -c 1-120)"; '
    r'out=$(docker ps -a --no-trunc --format "{{json .}}" 2>&1 | head -n 105 | cut -c 1-2048); rc=$?; '
    r'printf "@@RC\tdocker\t%s\n%s\n@@END\tdocker\n" "$rc" "$out"; '
    r'else printf "@@RT\tdocker\tmissing\t\n"; fi; '
    r'if command -v podman >/dev/null 2>&1; then '
    r'printf "@@RT\tpodman\tinstalled\t%s\n" "$(podman --version 2>&1 | head -n 1 | cut -c 1-120)"; '
    r'out=$(podman ps -a --format json 2>&1 | head -n 400 | cut -c 1-4096); rc=$?; '
    r'printf "@@RC\tpodman\t%s\n%s\n@@END\tpodman\n" "$rc" "$out"; '
    r'else printf "@@RT\tpodman\tmissing\t\n"; fi; '
    r'for rt in nerdctl incus lxc; do '
    r'if command -v "$rt" >/dev/null 2>&1; then '
    r'ver=$("$rt" --version 2>&1 | head -n 1 | cut -c 1-120); '
    r'printf "@@RT\t%s\tdetected\t%s\n" "$rt" "$ver"; '
    r'else printf "@@RT\t%s\tmissing\t\n" "$rt"; fi; '
    r'done';

String containerOverviewProbeCommand() {
  assert(
    isPortableScript(containerOverviewProbeScript),
    'container overview script must be shell-portable',
  );
  return "sh -c '$containerOverviewProbeScript' shun";
}

typedef ContainerOverviewRunner
    = Future<({String output, bool truncated, int? exitCode})> Function(
  ActiveTerminalSession session,
  String command,
);

/// R53 主机容器运行时只读概览探测服务。
///
/// 复用当前终端会话的同一代 [SshLease.read]，不建新连接、不回退直连、不用 sudo、不常驻后台轮询。
class ContainerOverviewService {
  ContainerOverviewService({
    ContainerOverviewRunner? runner,
    this.probeTimeout = const Duration(seconds: 12),
  }) : _runner = runner;

  final ContainerOverviewRunner? _runner;
  final Duration probeTimeout;
  final _leases = Expando<SshLease>();

  Future<HostContainerOverview> probe(ActiveTerminalSession session) async {
    final command = containerOverviewProbeCommand();
    final runner = _runner;
    if (runner != null) {
      final res = await runner(session, command).timeout(probeTimeout);
      return parseContainerOverview(
        res.output,
        truncated: res.truncated,
      );
    }
    if (!session.isSsh) {
      throw UnsupportedError('容器概览仅支持 SSH 连接');
    }
    final res = await SshLease.reuse(_leases, session).read(
      (client) => _executeBounded(client, command, timeout: probeTimeout),
    );
    return parseContainerOverview(
      res.output,
      truncated: res.truncated,
    );
  }

  static Future<({String output, bool truncated, int? exitCode})>
      _executeBounded(
    SSHClient client,
    String command, {
    required Duration timeout,
  }) async {
    final opening = client.execute(command);
    final SSHSession process;
    try {
      process = await opening.timeout(timeout);
    } on TimeoutException {
      unawaited(opening.then(
        (late) => client.isClosed ? null : late.close(),
        onError: (Object _) {},
      ));
      throw TimeoutException('只读探测容器运行时超时');
    }

    final chunks = <int>[];
    var truncated = false;
    final completer = Completer<void>();
    late final StreamSubscription<List<int>> stdoutSub;
    late final StreamSubscription<List<int>> stderrSub;

    void onData(List<int> data) {
      if (truncated) return;
      final remaining = containerOverviewMaxBytes - chunks.length;
      if (data.length <= remaining) {
        chunks.addAll(data);
      } else {
        if (remaining > 0) chunks.addAll(data.sublist(0, remaining));
        truncated = true;
        if (!client.isClosed) process.close();
        if (!completer.isCompleted) completer.complete();
      }
    }

    var activeStreams = 2;
    void onDone() {
      activeStreams--;
      if (activeStreams <= 0 && !completer.isCompleted) {
        completer.complete();
      }
    }

    stdoutSub = process.stdout.listen(
      onData,
      onDone: onDone,
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    stderrSub = process.stderr.listen(
      (_) {},
      onDone: onDone,
      onError: (Object _) => onDone(),
    );

    try {
      await completer.future.timeout(timeout);
      if (!truncated) {
        await process.done.timeout(const Duration(seconds: 2));
      }
      return (
        output: utf8.decode(chunks, allowMalformed: true),
        truncated: truncated,
        exitCode: process.exitCode,
      );
    } on TimeoutException {
      if (!client.isClosed) process.close();
      throw TimeoutException('只读探测容器运行时超时');
    } finally {
      await stdoutSub.cancel();
      await stderrSub.cancel();
    }
  }
}

HostContainerOverview parseContainerOverview(
  String raw, {
  DateTime? sampledAt,
  bool truncated = false,
}) {
  final markerStates = <ContainerRuntimeKind, (String status, String version)>{};
  final exitCodes = <ContainerRuntimeKind, int>{};
  final payloads = <ContainerRuntimeKind, List<String>>{};

  ContainerRuntimeKind? capturing;
  for (final line in const LineSplitter().convert(raw)) {
    if (capturing != null) {
      if (line == '@@END\t${capturing.name}') {
        capturing = null;
      } else {
        payloads[capturing]!.add(line);
      }
      continue;
    }
    if (line.startsWith('@@RT\t')) {
      final parts = line.split('\t');
      if (parts.length >= 3) {
        final kind = _runtimeByName(parts[1]);
        if (kind != null) {
          final version = parts.length >= 4
              ? displaySafe(parts.sublist(3).join(' ').trim(), max: 120)
              : '';
          markerStates[kind] = (parts[2].trim(), version);
        }
      }
      continue;
    }
    if (line.startsWith('@@RC\t')) {
      final parts = line.split('\t');
      if (parts.length == 3) {
        final kind = _runtimeByName(parts[1]);
        final code = int.tryParse(parts[2].trim());
        if (kind != null && code != null) {
          exitCodes[kind] = code;
          payloads[kind] = <String>[];
          capturing = kind;
        }
      }
    }
  }

  final reports = <ContainerRuntimeReport>[];
  for (final kind in ContainerRuntimeKind.values) {
    final marker = markerStates[kind];
    if (marker == null) {
      reports.add(ContainerRuntimeReport(
        kind: kind,
        availability: truncated
            ? ContainerRuntimeAvailability.failed
            : ContainerRuntimeAvailability.missing,
        problem: truncated ? '输出超出上限被截断' : null,
        truncated: truncated,
      ));
      continue;
    }
    final (stateTag, version) = marker;
    if (stateTag == 'missing') {
      reports.add(ContainerRuntimeReport(
        kind: kind,
        availability: ContainerRuntimeAvailability.missing,
      ));
      continue;
    }
    if (stateTag == 'detected') {
      reports.add(ContainerRuntimeReport(
        kind: kind,
        availability: ContainerRuntimeAvailability.detectedOnly,
        version: version,
      ));
      continue;
    }

    final rc = exitCodes[kind];
    final bodyLines = payloads[kind] ?? const <String>[];
    final body = bodyLines.join('\n').trim();
    if (rc == null) {
      reports.add(ContainerRuntimeReport(
        kind: kind,
        availability: ContainerRuntimeAvailability.failed,
        version: version,
        problem: '探测输出不完整',
        truncated: truncated,
      ));
      continue;
    }
    if (rc != 0) {
      final classified = _classifyRuntimeError(body);
      reports.add(ContainerRuntimeReport(
        kind: kind,
        availability: classified.availability,
        version: version,
        problem: classified.reason,
      ));
      continue;
    }

    final parsed = _parseRuntimeContainers(kind, body);
    if (!parsed.ok) {
      reports.add(ContainerRuntimeReport(
        kind: kind,
        availability: ContainerRuntimeAvailability.failed,
        version: version,
        problem: '容器列表格式无法解析',
        truncated: truncated,
      ));
      continue;
    }
    reports.add(ContainerRuntimeReport(
      kind: kind,
      availability: ContainerRuntimeAvailability.accessible,
      version: version,
      containers: parsed.containers,
      truncated: truncated || parsed.capped,
    ));
  }

  return HostContainerOverview(
    sampledAt: sampledAt ?? DateTime.now(),
    runtimes: reports,
    truncated: truncated,
  );
}

ContainerRuntimeKind? _runtimeByName(String raw) => switch (raw.trim()) {
      'docker' => ContainerRuntimeKind.docker,
      'podman' => ContainerRuntimeKind.podman,
      'nerdctl' => ContainerRuntimeKind.nerdctl,
      'incus' => ContainerRuntimeKind.incus,
      'lxc' => ContainerRuntimeKind.lxc,
      _ => null,
    };

({ContainerRuntimeAvailability availability, String reason})
    _classifyRuntimeError(String message) {
  final lower = message.toLowerCase();
  if (lower.contains('permission denied') ||
      lower.contains('access denied') ||
      lower.contains('operation not permitted')) {
    return (
      availability: ContainerRuntimeAvailability.permissionDenied,
      reason: '当前登录用户无访问权限（只读概览不请求 sudo）',
    );
  }
  if (lower.contains('cannot connect to the docker daemon') ||
      lower.contains('is the docker daemon running') ||
      lower.contains('unable to connect to podman') ||
      lower.contains('connection refused') ||
      lower.contains('no such file or directory') &&
          (lower.contains('.sock') || lower.contains('podman'))) {
    return (
      availability: ContainerRuntimeAvailability.daemonStopped,
      reason: '守护进程或套接字未运行',
    );
  }
  final detail = displaySafe(
    message.split(RegExp(r'[\r\n]+')).firstOrNull?.trim() ?? '',
    max: 140,
  );
  return (
    availability: ContainerRuntimeAvailability.failed,
    reason: detail.isEmpty ? '命令返回非零退出码' : detail,
  );
}

({bool ok, List<ReadonlyContainerSummary> containers, bool capped})
    _parseRuntimeContainers(
  ContainerRuntimeKind kind,
  String body,
) {
  if (body.isEmpty) {
    return (ok: true, containers: const [], capped: false);
  }
  final maps = <Map<String, dynamic>>[];
  if (body.startsWith('[')) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! List) {
        return (ok: false, containers: const [], capped: false);
      }
      for (final item in decoded) {
        if (item is Map) {
          maps.add(Map<String, dynamic>.from(item));
        }
      }
    } on FormatException {
      return (ok: false, containers: const [], capped: false);
    }
  } else {
    var sawNonEmpty = false;
    for (final line in const LineSplitter().convert(body)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      sawNonEmpty = true;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          maps.add(Map<String, dynamic>.from(decoded));
        } else {
          return (ok: false, containers: const [], capped: false);
        }
      } on FormatException {
        return (ok: false, containers: const [], capped: false);
      }
    }
    if (sawNonEmpty && maps.isEmpty) {
      return (ok: false, containers: const [], capped: false);
    }
  }

  final capped = maps.length > containerOverviewMaxContainersPerRuntime;
  final result = <ReadonlyContainerSummary>[];
  for (final item in maps.take(containerOverviewMaxContainersPerRuntime)) {
    final id = displaySafe(
      _firstString(item, const ['ID', 'Id', 'id']),
      max: 64,
    );
    final rawNames = item['Names'] ?? item['names'] ?? item['Name'];
    final nameText = switch (rawNames) {
      List list when list.isNotEmpty => list.first.toString(),
      Object value => value.toString(),
      null => '',
    };
    final name = displaySafe(
      nameText.startsWith('/') ? nameText.substring(1) : nameText,
      max: 96,
    );
    final image = displaySafe(
      _firstString(item, const ['Image', 'ImageName', 'image']),
      max: 120,
    );
    final status = displaySafe(
      _firstString(item, const ['Status', 'status']),
      max: 96,
    );
    final stateRaw = _firstString(item, const ['State', 'state']).toLowerCase();
    final state = _classifyState(stateRaw, status);
    final ports = displaySafe(_formatPorts(item['Ports'] ?? item['ports']),
        max: 96);
    if (id.isEmpty && name.isEmpty) continue;
    result.add(ReadonlyContainerSummary(
      runtime: kind,
      id: id,
      name: name.isEmpty ? id : name,
      image: image,
      status: status.isEmpty ? stateRaw : status,
      state: state,
      ports: ports,
    ));
  }
  return (ok: true, containers: result, capped: capped);
}

String _firstString(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value != null) {
      final text = value.toString().trim();
      if (text.isNotEmpty) return text;
    }
  }
  return '';
}

DockerContainerState _classifyState(String stateText, String statusText) {
  final lowerStatus = statusText.toLowerCase();
  return switch (stateText) {
    'running' => DockerContainerState.running,
    'paused' => DockerContainerState.paused,
    'created' ||
    'configured' ||
    'exited' ||
    'stopped' ||
    'dead' ||
    'removing' =>
      DockerContainerState.stopped,
    _ when lowerStatus.contains('paused') => DockerContainerState.paused,
    _ when lowerStatus.startsWith('up') => DockerContainerState.running,
    _ when lowerStatus.isNotEmpty => DockerContainerState.stopped,
    _ => DockerContainerState.unknown,
  };
}

String _formatPorts(Object? raw) {
  if (raw == null) return '';
  if (raw is String) return raw.trim();
  if (raw is List) {
    final parts = <String>[];
    for (final entry in raw.take(4)) {
      if (entry is Map) {
        final hostPort = entry['host_port'] ?? entry['hostPort'] ?? '';
        final containerPort =
            entry['container_port'] ?? entry['containerPort'] ?? '';
        final protocol = entry['protocol'] ?? 'tcp';
        if ('$hostPort'.isNotEmpty && '$containerPort'.isNotEmpty) {
          parts.add('$hostPort->$containerPort/$protocol');
        } else if ('$containerPort'.isNotEmpty) {
          parts.add('$containerPort/$protocol');
        }
      } else if (entry != null) {
        parts.add(entry.toString());
      }
    }
    return parts.join(', ');
  }
  return raw.toString().trim();
}
