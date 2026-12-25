import 'system_management.dart' show DockerContainerState;

/// R53：只读探测识别的容器运行时种类。
/// Docker 与 Podman 支持无特权只读容器列表结构化解析；其余运行时仅只读探测版本并如实声明存在。
enum ContainerRuntimeKind {
  docker('Docker'),
  podman('Podman'),
  nerdctl('nerdctl'),
  incus('Incus'),
  lxc('LXC');

  const ContainerRuntimeKind(this.displayName);

  final String displayName;
}

/// R53：单个容器运行时的只读可用性结论（绝不把无权限或服务未起伪报成“0 个容器”）。
enum ContainerRuntimeAvailability {
  /// 当前登录用户可直接只读列出容器（无需 sudo）。
  accessible,

  /// 已安装，但当前用户无权访问 socket/运行时（只读概览不请求 sudo）。
  permissionDenied,

  /// 已安装，但守护进程未运行。
  daemonStopped,

  /// 已检测到其他运行时二进制（首批仅声明存在与版本，不列容器）。
  detectedOnly,

  /// 未检测到该运行时命令。
  missing,

  /// 探测输出损坏或命令异常失败。
  failed,
}

class ReadonlyContainerSummary {
  const ReadonlyContainerSummary({
    required this.runtime,
    required this.id,
    required this.name,
    required this.image,
    required this.status,
    required this.state,
    this.ports = '',
  });

  final ContainerRuntimeKind runtime;
  final String id;
  final String name;
  final String image;
  final String status;
  final DockerContainerState state;
  final String ports;

  String get shortId => id.length <= 12 ? id : id.substring(0, 12);
}

class ContainerRuntimeReport {
  const ContainerRuntimeReport({
    required this.kind,
    required this.availability,
    this.version = '',
    this.problem,
    this.containers = const [],
    this.truncated = false,
  });

  final ContainerRuntimeKind kind;
  final ContainerRuntimeAvailability availability;
  final String version;
  final String? problem;
  final List<ReadonlyContainerSummary> containers;
  final bool truncated;

  int get runningCount => containers
      .where((item) => item.state == DockerContainerState.running)
      .length;

  int get pausedCount => containers
      .where((item) => item.state == DockerContainerState.paused)
      .length;

  int get stoppedCount => containers
      .where((item) => item.state == DockerContainerState.stopped)
      .length;
}

class HostContainerOverview {
  const HostContainerOverview({
    required this.sampledAt,
    required this.runtimes,
    this.truncated = false,
  });

  final DateTime sampledAt;
  final List<ContainerRuntimeReport> runtimes;
  final bool truncated;

  /// 主机上已安装（非 missing）的运行时报告。
  List<ContainerRuntimeReport> get presentRuntimes => runtimes
      .where((item) => item.availability != ContainerRuntimeAvailability.missing)
      .toList(growable: false);

  /// 所有可直接只读列出的容器（按运行时顺序合并）。
  List<ReadonlyContainerSummary> get accessibleContainers => [
        for (final runtime in runtimes)
          if (runtime.availability == ContainerRuntimeAvailability.accessible)
            ...runtime.containers,
      ];
}
