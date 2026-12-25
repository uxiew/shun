import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'ssh_lease.dart';
import 'ssh_service.dart';

/// R50 远端命令探测唯一允许执行的固定命令：
/// - 严格只运行 `compgen -c`，不在远端跑任何其他探测或兜底命令；
/// - 不带 PTY、不读 `~/.bash_history` / `~/.zsh_history`、不加载或修改任何 shell rc 文件；
/// - 远端登录 shell 不支持 `compgen`（如 dash / zsh / fish 返回 127）时静默降级为仅使用本机建议。
const remoteCompgenCommand = 'compgen -c';

const remoteCompgenMaxBytes = 64 * 1024;
const remoteCompgenMaxCommands = 4000;

final _safeCommandName = RegExp(r'^[A-Za-z0-9._+-]{2,64}$');

@immutable
class RemoteCommandCatalog {
  const RemoteCommandCatalog({
    required this.supported,
    required this.commands,
    this.truncated = false,
  });

  static const unsupported = RemoteCommandCatalog(
    supported: false,
    commands: <String>{},
  );

  final bool supported;
  final Set<String> commands;
  final bool truncated;
}

typedef RemoteCommandCatalogRunner
    = Future<({String output, bool truncated, int? exitCode})> Function(
  ActiveTerminalSession session,
  String command,
);

final remoteCommandCatalogServiceProvider =
    Provider<RemoteCommandCatalogService>(
  (ref) => RemoteCommandCatalogService(),
);

/// R50 远端 `compgen` 只读单次探测服务。
///
/// 同一条 [ActiveTerminalSession] 生命周期内最多借用 [SshLease.read] 执行一次 `compgen -c`；
/// 任何异常、超时、断线或非零退出码均静默返回 [RemoteCommandCatalog.unsupported]，绝不影响打字，
/// 且不写入连接日志或诊断数据。
class RemoteCommandCatalogService {
  RemoteCommandCatalogService({
    RemoteCommandCatalogRunner? runner,
    this.probeTimeout = const Duration(seconds: 6),
  }) : _runner = runner;

  final RemoteCommandCatalogRunner? _runner;
  final Duration probeTimeout;
  final _leases = Expando<SshLease>();
  final _cached = Expando<Future<RemoteCommandCatalog>>();

  Future<RemoteCommandCatalog> catalogFor(ActiveTerminalSession session) {
    if (!session.connected) {
      return Future<RemoteCommandCatalog>.value(
        RemoteCommandCatalog.unsupported,
      );
    }
    final existing = _cached[session];
    if (existing != null) return existing;
    final future = _probeOnce(session);
    _cached[session] = future;
    return future;
  }

  Future<RemoteCommandCatalog> _probeOnce(ActiveTerminalSession session) async {
    try {
      final runner = _runner;
      if (runner != null) {
        final res =
            await runner(session, remoteCompgenCommand).timeout(probeTimeout);
        return parseRemoteCompgenOutput(
          res.output,
          exitCode: res.exitCode,
          truncated: res.truncated,
        );
      }
      if (!session.isSsh || !session.connected) {
        return RemoteCommandCatalog.unsupported;
      }
      final res = await SshLease.reuse(_leases, session).read(
        (client) => _executeBounded(
          client,
          remoteCompgenCommand,
          timeout: probeTimeout,
        ),
      );
      return parseRemoteCompgenOutput(
        res.output,
        exitCode: res.exitCode,
        truncated: res.truncated,
      );
    } on Object {
      return RemoteCommandCatalog.unsupported;
    }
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
      rethrow;
    }

    final chunks = <int>[];
    var truncated = false;
    final completer = Completer<void>();
    late final StreamSubscription<List<int>> stdoutSub;
    late final StreamSubscription<List<int>> stderrSub;

    void onData(List<int> data) {
      if (truncated) return;
      final remaining = remoteCompgenMaxBytes - chunks.length;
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
      onError: (Object _) => onDone(),
    );
    stderrSub = process.stderr.listen(
      (_) {},
      onDone: onDone,
      onError: (Object _) => onDone(),
    );

    try {
      await completer.future.timeout(timeout);
      if (!truncated) {
        await process.done.timeout(
          const Duration(seconds: 1),
          onTimeout: () {},
        );
      }
      return (
        output: utf8.decode(chunks, allowMalformed: true),
        truncated: truncated,
        exitCode: process.exitCode,
      );
    } finally {
      await stdoutSub.cancel();
      await stderrSub.cancel();
      if (!client.isClosed) process.close();
    }
  }
}

RemoteCommandCatalog parseRemoteCompgenOutput(
  String raw, {
  required int? exitCode,
  bool truncated = false,
}) {
  // 未截断且退出码非 0（如 dash/zsh/fish 不支持 compgen 返回 127）：按不支持处理，不采纳杂讯输出。
  if (!truncated && exitCode != null && exitCode != 0) {
    return RemoteCommandCatalog.unsupported;
  }
  final lines = const LineSplitter().convert(raw);
  // 截断在半行末尾时丢掉最后一行残片，避免把半截命令名塞进补全词表（「不追加未知命令」）。
  final usableCount = truncated && lines.isNotEmpty && !raw.endsWith('\n')
      ? lines.length - 1
      : lines.length;
  final commands = <String>{};
  var capped = truncated;
  for (var i = 0; i < usableCount; i++) {
    final token = lines[i].trim();
    if (token.isEmpty || !_safeCommandName.hasMatch(token)) continue;
    commands.add(token);
    if (commands.length >= remoteCompgenMaxCommands) {
      capped = true;
      break;
    }
  }
  if (commands.isEmpty) {
    return RemoteCommandCatalog.unsupported;
  }
  return RemoteCommandCatalog(
    supported: true,
    commands: Set<String>.unmodifiable(commands),
    truncated: capped,
  );
}
