import 'host_endpoint.dart';
import 'server_stats.dart';

export 'host_endpoint.dart';

/// [plugin]：由第三方终端插件承载（X12），插件自己联网；用哪个插件见 domain/plugins/plugin_host.dart。
enum HostProtocol { ssh, telnet, mosh, plugin, unknown }

enum HostAuthMethod { auto, password, key }

enum ProxyType { http, socks5 }

class ProxyConfig {
  const ProxyConfig({
    required this.type,
    required this.host,
    required this.port,
    this.username,
    this.password,
    this.rawType,
  });

  factory ProxyConfig.fromJson(Map<String, dynamic> json) {
    final rawType = json['type']?.toString();
    return ProxyConfig(
      // 不认识的类型保持 null，连接时拒绝。以前默认当成 HTTP，
      // 会把 socks4、大小写写错的 SOCKS5 之类静默改走 HTTP CONNECT（RTE02）。
      type:
          ProxyType.values.where((value) => value.name == rawType).firstOrNull,
      rawType: rawType,
      host: json['host']?.toString() ?? '',
      // 端口不是数字（比如同步来的 "1080" 字符串）时记 0，由 invalidReason 在拨号前拒绝；
      // 以前 `as num?` 直接抛 TypeError，报错看不懂。
      port: switch (json['port']) {
        num value => value.toInt(),
        _ => 0,
      },
      username: json['username']?.toString(),
      password: json['password']?.toString(),
    );
  }

  /// null 表示数据里的类型本 App 不认识，见 [rawType]。
  final ProxyType? type;

  /// 数据里的原始类型字符串，保存时原样写回，不把未知类型改写成 http。
  final String? rawType;
  final String host;
  final int port;
  final String? username;
  final String? password;

  /// 配置能否用于拨号；不能用时返回给用户看的原因。
  ///
  /// 选了代理就必须经代理，配置无效只能报错，不能当作「没配代理」去直连。
  String? get invalidReason {
    if (type == null) {
      return rawType == null ? '代理类型未填写' : '不支持的代理类型：$rawType';
    }
    if (host.trim().isEmpty) return '代理地址为空';
    if (port < 1 || port > 65535) return '代理端口无效：$port';
    return null;
  }

  Map<String, dynamic> toJson() => {
        'type': type?.name ?? rawType,
        'host': host,
        'port': port,
        if (username?.isNotEmpty == true) 'username': username,
        if (password?.isNotEmpty == true) 'password': password,
      };
}

class ProxyProfile {
  ProxyProfile(Map<String, dynamic> value)
      : data = Map<String, dynamic>.from(value);

  final Map<String, dynamic> data;
  String get id => data['id']?.toString() ?? '';
  String get label => data['label']?.toString() ?? 'Proxy';
  ProxyConfig? get config {
    final value = data['config'];
    return value is Map
        ? ProxyConfig.fromJson(Map<String, dynamic>.from(value))
        : null;
  }

  Map<String, dynamic> toJson() => Map<String, dynamic>.from(data);
}

/// A lossless view over Netcatty's desktop Host JSON model.
///
/// [HostProfile.hidden] 存在哪个字段。带 shun 前缀：和桌面端以后可能加的同名字段分开。
const hiddenHostKey = 'shunHidden';

/// Unknown desktop/plugin fields remain in [data] and survive every save/sync.
const terminalKeysKey = 'terminalKeys';

/// 连接时自动进入 tmux 会话开关与默认会话名（R71，默认关闭）。
const autoEnterTmuxKey = 'shunAutoTmux';
const autoTmuxSessionKey = 'shunAutoTmuxSession';
const defaultAutoTmuxSessionName = 'shun';

/// 这台主机收藏（星标）的 tmux 会话名列表（R80，仅名称、不含凭据）。
const starredTmuxSessionsKey = 'shunStarredTmuxSessions';

class HostProfile {
  HostProfile(Map<String, dynamic> value)
      : data = Map<String, dynamic>.from(value);

  factory HostProfile.create({
    required String id,
    required String label,
    required String hostname,
    required String username,
    int port = 22,
    HostProtocol protocol = HostProtocol.ssh,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return HostProfile({
      'id': id,
      'label': label,
      'hostname': hostname,
      'username': username,
      'port': port,
      'protocol': protocol.name,
      'tags': <String>[],
      'os': 'linux',
      'createdAt': now,
      'authMethod': 'auto',
      'savePassword': true,
    });
  }

  final Map<String, dynamic> data;

  String get id => data['id']?.toString() ?? '';
  String get label => data['label']?.toString() ?? hostname;
  String get hostname => data['hostname']?.toString() ?? '';
  String get username => data['username']?.toString() ?? '';
  int get port => (data['port'] as num?)?.toInt() ?? 22;
  String? get group => data['group']?.toString();
  String? get password => data['password']?.toString();
  String? get identityFileId => data['identityFileId']?.toString();
  HostAuthMethod get authMethod => HostAuthMethod.values.firstWhere(
        (value) => value.name == data['authMethod'],
        orElse: () => HostAuthMethod.auto,
      );
  List<String> get hostChainIds {
    final chain = data['hostChain'];
    if (chain is! Map) return const [];
    return (chain['hostIds'] as List? ?? const [])
        .map((value) => value.toString())
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }

  String? get proxyProfileId => data['proxyProfileId']?.toString();
  ProxyConfig? get proxyConfig {
    final value = data['proxyConfig'];
    return value is Map
        ? ProxyConfig.fromJson(Map<String, dynamic>.from(value))
        : null;
  }

  String? get startupCommand => data['startupCommand']?.toString();
  String get distro => normalizeDistroId(
        data['distro']?.toString() ??
            (data['systemInfo'] is Map
                ? (data['systemInfo'] as Map)['distro']?.toString()
                : null) ??
            data['os']?.toString() ??
            'linux',
      );
  ServerSystemInfo? get systemInfo {
    final value = data['systemInfo'];
    return value is Map
        ? ServerSystemInfo.fromJson(Map<String, dynamic>.from(value))
        : null;
  }

  bool get pinned => data['pinned'] == true;

  /// 在主机列表里藏起来（R43）。只管列表显示：照常能连、能当跳板机，跟着保险库同步；
  /// 桌面端不认识这个字段，照常显示。
  bool get hidden => data[hiddenHostKey] == true;
  int get lastConnectedAt => (data['lastConnectedAt'] as num?)?.toInt() ?? 0;
  List<String> get tags => (data['tags'] as List? ?? const [])
      .map((value) => value.toString())
      .toList(growable: false);

  /// Missing legacy protocol means SSH. An explicit unrecognized value never
  /// grants SSH capabilities; the original value stays in [data] unchanged.
  HostProtocol get protocol {
    final raw = data['protocol'];
    if (raw == null) return HostProtocol.ssh;
    return HostProtocol.values.firstWhere(
      (value) => value.name == raw,
      orElse: () => HostProtocol.unknown,
    );
  }

  HostProfile copyWith({
    String? label,
    String? hostname,
    String? username,
    int? port,
    String? group,
    String? password,
    String? identityFileId,
    HostAuthMethod? authMethod,
    List<String>? hostChainIds,
    String? proxyProfileId,
    ProxyConfig? proxyConfig,
    List<String>? tags,
    HostProtocol? protocol,
    bool? pinned,
    int? lastConnectedAt,
  }) {
    final next = Map<String, dynamic>.from(data);
    void set(String key, Object? value) {
      if (value == null) {
        next.remove(key);
      } else {
        next[key] = value;
      }
    }

    if (label != null) set('label', label);
    if (hostname != null) set('hostname', hostname);
    if (username != null) set('username', username);
    if (port != null) set('port', port);
    if (group != null) set('group', group.isEmpty ? null : group);
    if (password != null) set('password', password.isEmpty ? null : password);
    if (identityFileId != null) {
      set('identityFileId', identityFileId.isEmpty ? null : identityFileId);
    }
    if (authMethod != null) set('authMethod', authMethod.name);
    if (hostChainIds != null) {
      set('hostChain', hostChainIds.isEmpty ? null : {'hostIds': hostChainIds});
    }
    if (proxyProfileId != null) {
      set('proxyProfileId', proxyProfileId.isEmpty ? null : proxyProfileId);
    }
    if (proxyConfig != null) set('proxyConfig', proxyConfig.toJson());
    if (tags != null) set('tags', tags);
    if (protocol != null) set('protocol', protocol.name);
    if (pinned != null) set('pinned', pinned);
    if (lastConnectedAt != null) set('lastConnectedAt', lastConnectedAt);
    return HostProfile(next);
  }

  /// 这台主机专用的快捷键布局（R45），只有键的 id，没有键的内容。null 表示跟全局。
  List<String>? get terminalKeys {
    final keys = (data[terminalKeysKey] as List?)
        ?.map((key) => key.toString())
        .toList(growable: false);
    return keys == null || keys.isEmpty ? null : keys;
  }

  HostProfile withTerminalKeys(List<String>? keys) {
    final next = Map<String, dynamic>.from(data);
    if (keys == null) {
      next.remove(terminalKeysKey);
    } else {
      next[terminalKeysKey] = keys;
    }
    return HostProfile(next);
  }

  /// 连接时是否自动进入（精确同名附着或新建）远端 tmux 会话（R71，默认 false）。
  bool get autoEnterTmux => data[autoEnterTmuxKey] == true;

  String? get rawAutoTmuxSessionName {
    final raw = data[autoTmuxSessionKey]?.toString().trim();
    return raw == null || raw.isEmpty ? null : raw;
  }

  String get autoTmuxSessionName =>
      rawAutoTmuxSessionName ?? defaultAutoTmuxSessionName;

  HostProfile withAutoTmux({
    required bool enabled,
    String? sessionName,
  }) {
    final next = Map<String, dynamic>.from(data);
    if (enabled) {
      next[autoEnterTmuxKey] = true;
    } else {
      next.remove(autoEnterTmuxKey);
    }
    final trimmed = sessionName?.trim() ?? '';
    if (trimmed.isEmpty || trimmed == defaultAutoTmuxSessionName) {
      next.remove(autoTmuxSessionKey);
    } else {
      next[autoTmuxSessionKey] = trimmed;
    }
    return HostProfile(next);
  }

  /// 这台主机上收藏的 tmux 会话名（R80），保持添加顺序且去重。
  List<String> get starredTmuxSessions {
    final raw = data[starredTmuxSessionsKey];
    if (raw is! List) return const [];
    final seen = <String>{};
    final result = <String>[];
    for (final item in raw) {
      final name = item.toString().trim();
      if (name.isNotEmpty && seen.add(name)) {
        result.add(name);
      }
    }
    return List.unmodifiable(result);
  }

  bool isTmuxSessionStarred(String sessionName) =>
      starredTmuxSessions.contains(sessionName.trim());

  HostProfile withStarredTmuxSession(
    String sessionName, {
    required bool starred,
  }) {
    final target = sessionName.trim();
    if (target.isEmpty) return this;
    final current = List<String>.from(starredTmuxSessions);
    if (starred) {
      if (!current.contains(target)) current.add(target);
    } else {
      current.removeWhere((name) => name == target);
    }
    final next = Map<String, dynamic>.from(data);
    if (current.isEmpty) {
      next.remove(starredTmuxSessionsKey);
    } else {
      next[starredTmuxSessionsKey] = current;
    }
    return HostProfile(next);
  }

  /// 是否为独立迁移或新建的纯远程桌面条目（无 SSH 终端参数，仅挂载 [endpoints]）。
  bool get isStandaloneRemoteDesktop =>
      data['protocol'] == 'remote-desktop' && endpoints.isNotEmpty;

  /// 挂载在这台主机下的图形/远控端点（ADR-16 §3.3）。
  ///
  /// 读取时对未来未知协议变体保持无损跳过，不阻塞列表加载；
  /// 需要严格结构校验时调用 [parseEndpointsStrict]。
  Map<String, HostEndpoint> get endpoints =>
      parseHostEndpointsLossless(data[hostEndpointsKey]);

  Map<String, HostEndpoint> parseEndpointsStrict() =>
      parseHostEndpointsStrict(data[hostEndpointsKey]);

  HostProfile withEndpoints(Map<String, HostEndpoint> nextEndpoints) {
    final next = Map<String, dynamic>.from(data);
    if (nextEndpoints.isEmpty) {
      next.remove(hostEndpointsKey);
    } else {
      next[hostEndpointsKey] = encodeHostEndpoints(nextEndpoints);
    }
    return HostProfile(next);
  }

  HostProfile upsertEndpoint(String endpointId, HostEndpoint endpoint) {
    requireValidEndpointId(endpointId);
    final current = Map<String, HostEndpoint>.from(endpoints);
    current[endpointId] = endpoint;
    final rawMap = data[hostEndpointsKey];
    final preserved = rawMap is Map
        ? Map<String, Object?>.from(rawMap.cast<String, Object?>())
        : <String, Object?>{};
    preserved[endpointId] = endpoint.toJson();
    final sortedKeys = preserved.keys.toList()..sort();
    final next = Map<String, dynamic>.from(data);
    next[hostEndpointsKey] = {
      for (final key in sortedKeys) key: preserved[key],
    };
    return HostProfile(next);
  }

  HostProfile removeEndpoint(String endpointId) {
    final rawMap = data[hostEndpointsKey];
    if (rawMap is! Map || !rawMap.containsKey(endpointId)) return this;
    final preserved = Map<String, Object?>.from(rawMap.cast<String, Object?>())
      ..remove(endpointId);
    final next = Map<String, dynamic>.from(data);
    if (preserved.isEmpty) {
      next.remove(hostEndpointsKey);
    } else {
      final sortedKeys = preserved.keys.toList()..sort();
      next[hostEndpointsKey] = {
        for (final key in sortedKeys) key: preserved[key],
      };
    }
    return HostProfile(next);
  }

  Map<String, dynamic> toJson() => Map<String, dynamic>.from(data);

  /// 只给调试看：id、名称、协议。以前是整份 JSON，主机对象一旦被拼进报错、日志、
  /// 崩溃报告，密码和代理口令就以明文跟着出去（REG03）。要完整数据用 [toJson]。
  @override
  String toString() =>
      'HostProfile(id: $id, label: ${data['label'] ?? ''}, ${protocol.name})';
}

class SshKeyProfile {
  SshKeyProfile(Map<String, dynamic> value)
      : data = Map<String, dynamic>.from(value);

  final Map<String, dynamic> data;
  String get id => data['id']?.toString() ?? '';
  String get label => data['label']?.toString() ?? 'SSH key';
  String get privateKey => data['privateKey']?.toString() ?? '';
  String? get passphrase => data['passphrase']?.toString();
  Map<String, dynamic> toJson() => Map<String, dynamic>.from(data);
}

class CommandSnippet {
  CommandSnippet(Map<String, dynamic> value)
      : data = Map<String, dynamic>.from(value);

  final Map<String, dynamic> data;
  String get id => data['id']?.toString() ?? '';
  String get label => data['label']?.toString() ?? 'Snippet';
  String get command => data['command']?.toString() ?? '';
  bool get autoRun => data['noAutoRun'] != true;
  Map<String, dynamic> toJson() => Map<String, dynamic>.from(data);
}
