import 'dart:collection';

/// Key in [HostProfile.data] storing multi-endpoint desktop definitions (ADR-16 §3.3).
///
/// The inner JSON structure of each endpoint entry is 100% wire-isomorphic with
/// desktop `xshun` `WorkspaceDocument` v4 (`BTreeMap<EndpointId, HostEndpoint>`).
/// Zero plaintext passwords, private keys, or session tickets are allowed here.
const hostEndpointsKey = 'shunEndpoints';

final _endpointIdPattern = RegExp(r'^ep_[a-z0-9_]{1,32}$');
final _controlChars = RegExp(r'[\x00-\x1f\x7f]');
final _whitespaceOrControl = RegExp(r'[\s\x00-\x1f\x7f]');
final _rustDeskForbidden = RegExp(r'[\s\x00-\x1f\x7f/?#&=:@]');

/// Validates a local endpoint identifier (`ep_[a-z0-9_]{1,32}`).
bool isValidEndpointId(String id) => _endpointIdPattern.hasMatch(id);

void requireValidEndpointId(String id) {
  if (!isValidEndpointId(id)) {
    throw FormatException('Invalid EndpointId: $id');
  }
}

enum DesktopTunnelMode {
  inheritRoute('inherit_route'),
  viaSelfSsh('via_self_ssh'),
  direct('direct');

  const DesktopTunnelMode(this.wire);
  final String wire;

  static DesktopTunnelMode fromWire(Object? raw) =>
      values.where((v) => v.wire == raw).firstOrNull ??
      (throw FormatException('Invalid DesktopTunnelMode: $raw'));
}

enum EndpointCredentialMode {
  inheritHost('inherit_host'),
  direct('direct'),
  alias('alias'),
  prompt('prompt');

  const EndpointCredentialMode(this.wire);
  final String wire;
}

/// Credential reference binding for a [HostEndpoint]. Never holds secret values.
///
/// Serializes identically to `xshun`'s Rust `EndpointCredentialBinding`:
/// - `inherit_host` -> `"inherit_host"`
/// - `prompt` -> `"prompt"`
/// - `direct` -> `{"direct": {"source": "...", "entry": "..."}}`
/// - `alias` -> `{"alias": "ca_..."}`
class EndpointCredentialBinding {
  const EndpointCredentialBinding._(
    this.mode, {
    this.refId,
    this.sourceId,
  });

  const EndpointCredentialBinding.inheritHost()
      : this._(EndpointCredentialMode.inheritHost);

  const EndpointCredentialBinding.prompt()
      : this._(EndpointCredentialMode.prompt);

  factory EndpointCredentialBinding.direct(
    String entryId, {
    String sourceId = 'cs_native',
  }) {
    final trimmedEntry = entryId.trim();
    final trimmedSource = sourceId.trim();
    if (trimmedEntry.isEmpty || _controlChars.hasMatch(trimmedEntry)) {
      throw ArgumentError.value(entryId, 'entryId', 'Invalid credential entry');
    }
    if (trimmedSource.isEmpty || _controlChars.hasMatch(trimmedSource)) {
      throw ArgumentError.value(
        sourceId,
        'sourceId',
        'Invalid credential source',
      );
    }
    return EndpointCredentialBinding._(
      EndpointCredentialMode.direct,
      refId: trimmedEntry,
      sourceId: trimmedSource,
    );
  }

  factory EndpointCredentialBinding.alias(String aliasId) {
    final trimmed = aliasId.trim();
    if (trimmed.isEmpty || _controlChars.hasMatch(trimmed)) {
      throw ArgumentError.value(aliasId, 'aliasId', 'Invalid credential alias');
    }
    return EndpointCredentialBinding._(
      EndpointCredentialMode.alias,
      refId: trimmed,
    );
  }

  final EndpointCredentialMode mode;
  final String? refId;
  final String? sourceId;

  Object toJson() => switch (mode) {
        EndpointCredentialMode.inheritHost => mode.wire,
        EndpointCredentialMode.prompt => mode.wire,
        EndpointCredentialMode.direct => {
            'direct': {
              'entry': refId,
              'source': sourceId ?? 'cs_native',
            },
          },
        EndpointCredentialMode.alias => {'alias': refId},
      };

  static EndpointCredentialBinding fromJson(Object? raw) {
    if (raw is String) {
      return switch (raw) {
        'inherit_host' => const EndpointCredentialBinding.inheritHost(),
        'prompt' => const EndpointCredentialBinding.prompt(),
        _ => throw FormatException('Invalid EndpointCredentialBinding: $raw'),
      };
    }
    if (raw is Map && raw.length == 1) {
      if (raw.containsKey('direct')) {
        final inner = raw['direct'];
        if (inner is Map) {
          _expectExactKeys(inner, const {'source', 'entry'}, 'direct');
          final source = inner['source'];
          final entry = inner['entry'];
          if (source is String && entry is String) {
            try {
              return EndpointCredentialBinding.direct(entry, sourceId: source);
            } on ArgumentError catch (e) {
              throw FormatException(e.toString());
            }
          }
        }
        throw const FormatException('Invalid direct credential reference');
      }
      if (raw.containsKey('alias')) {
        final alias = raw['alias'];
        if (alias is String) {
          try {
            return EndpointCredentialBinding.alias(alias);
          } on ArgumentError catch (e) {
            throw FormatException(e.toString());
          }
        }
        throw const FormatException('Invalid alias credential reference');
      }
    }
    throw FormatException('Invalid EndpointCredentialBinding: $raw');
  }

  @override
  bool operator ==(Object other) =>
      other is EndpointCredentialBinding &&
      other.mode == mode &&
      other.refId == refId &&
      other.sourceId == sourceId;

  @override
  int get hashCode => Object.hash(mode, refId, sourceId);
}

sealed class DesktopResolutionPolicy {
  const DesktopResolutionPolicy();

  const factory DesktopResolutionPolicy.dynamicFit() = DynamicFitResolution;
  factory DesktopResolutionPolicy.fixed({
    required int width,
    required int height,
  }) = FixedResolution;

  Map<String, Object?> toJson();

  static DesktopResolutionPolicy fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Invalid DesktopResolutionPolicy');
    }
    final mode = raw['mode'];
    return switch (mode) {
      'dynamic_fit' => () {
          _expectAllowedKeys(raw, const {'mode'}, 'resolution');
          return const DesktopResolutionPolicy.dynamicFit();
        }(),
      'fixed' => () {
          _expectExactKeys(
            raw,
            const {'mode', 'width', 'height'},
            'resolution',
          );
          return DesktopResolutionPolicy.fixed(
            width: _uint16(raw['width'], 'width'),
            height: _uint16(raw['height'], 'height'),
          );
        }(),
      _ => throw FormatException('Invalid resolution mode: $mode'),
    };
  }
}

final class DynamicFitResolution extends DesktopResolutionPolicy {
  const DynamicFitResolution();

  @override
  Map<String, Object?> toJson() => const {'mode': 'dynamic_fit'};

  @override
  bool operator ==(Object other) => other is DynamicFitResolution;

  @override
  int get hashCode => 0x44594e;
}

final class FixedResolution extends DesktopResolutionPolicy {
  FixedResolution({required this.width, required this.height}) {
    if (width < 1 || width > 0xffff || height < 1 || height > 0xffff) {
      throw FormatException('Invalid fixed resolution: ${width}x$height');
    }
  }

  final int width;
  final int height;

  @override
  Map<String, Object?> toJson() => {
        'height': height,
        'mode': 'fixed',
        'width': width,
      };

  @override
  bool operator ==(Object other) =>
      other is FixedResolution &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(width, height);
}

enum VncColorDepth {
  trueColor24('true_color24'),
  highColor16('high_color16'),
  lowColor8('low_color8');

  const VncColorDepth(this.wire);
  final String wire;

  static VncColorDepth fromWire(Object? raw) =>
      values.where((v) => v.wire == raw).firstOrNull ??
      (throw FormatException('Invalid VncColorDepth: $raw'));
}

enum ProxmoxGuestKind {
  qemu('qemu'),
  lxc('lxc');

  const ProxmoxGuestKind(this.wire);
  final String wire;

  static ProxmoxGuestKind fromWire(Object? raw) =>
      values.where((v) => v.wire == raw).firstOrNull ??
      (throw FormatException('Invalid ProxmoxGuestKind: $raw'));
}

sealed class EndpointProtocolConfig {
  const EndpointProtocolConfig();

  factory EndpointProtocolConfig.rdp({
    int port = 3389,
    String? domain,
    String? usernameOverride,
    bool nlaRequired = true,
    bool clipboardSharing = false,
    bool audioPlayback = true,
  }) =>
      RdpEndpointConfig(
        port: port,
        domain: domain,
        usernameOverride: usernameOverride,
        nlaRequired: nlaRequired,
        clipboardSharing: clipboardSharing,
        audioPlayback: audioPlayback,
      );

  factory EndpointProtocolConfig.vnc({
    int port = 5900,
    String? usernameOverride,
    bool viewOnly = false,
    bool clipboardSharing = false,
    VncColorDepth colorDepth = VncColorDepth.trueColor24,
  }) =>
      VncEndpointConfig(
        port: port,
        usernameOverride: usernameOverride,
        viewOnly: viewOnly,
        clipboardSharing: clipboardSharing,
        colorDepth: colorDepth,
      );

  factory EndpointProtocolConfig.proxmoxVnc({
    int apiPort = 8006,
    required String node,
    required ProxmoxGuestKind guestKind,
    required int vmid,
    bool viewOnly = false,
  }) =>
      ProxmoxVncEndpointConfig(
        apiPort: apiPort,
        node: node,
        guestKind: guestKind,
        vmid: vmid,
        viewOnly: viewOnly,
      );

  factory EndpointProtocolConfig.rustdesk({
    String? peerId,
    int? directPort,
    bool preferEmbedded = false,
  }) =>
      RustDeskEndpointConfig(
        peerId: peerId,
        directPort: directPort,
        preferEmbedded: preferEmbedded,
      );

  String get kind;
  String? get usernameOverride => null;
  int? get tunnelTargetPort;
  Map<String, Object?> toJson();

  static EndpointProtocolConfig fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Invalid EndpointProtocolConfig');
    }
    final kind = raw['kind'];
    return switch (kind) {
      'rdp' => () {
          _expectAllowedKeys(
            raw,
            const {
              'kind',
              'port',
              'domain',
              'username_override',
              'nla_required',
              'clipboard_sharing',
              'audio_playback',
            },
            'protocol(rdp)',
          );
          return RdpEndpointConfig(
            port: _port(raw['port'], 'port'),
            domain: _optionalNonEmptyString(raw, 'domain'),
            usernameOverride: _optionalNonEmptyString(raw, 'username_override'),
            nlaRequired: _optionalBool(raw, 'nla_required', fallback: true),
            clipboardSharing:
                _optionalBool(raw, 'clipboard_sharing', fallback: false),
            audioPlayback: _optionalBool(raw, 'audio_playback', fallback: true),
          );
        }(),
      'vnc' => () {
          _expectAllowedKeys(
            raw,
            const {
              'kind',
              'port',
              'username_override',
              'view_only',
              'clipboard_sharing',
              'color_depth',
            },
            'protocol(vnc)',
          );
          return VncEndpointConfig(
            port: _port(raw['port'], 'port'),
            usernameOverride: _optionalNonEmptyString(raw, 'username_override'),
            viewOnly: _optionalBool(raw, 'view_only', fallback: false),
            clipboardSharing:
                _optionalBool(raw, 'clipboard_sharing', fallback: false),
            colorDepth: raw.containsKey('color_depth')
                ? VncColorDepth.fromWire(raw['color_depth'])
                : VncColorDepth.trueColor24,
          );
        }(),
      'proxmox_vnc' => () {
          _expectAllowedKeys(
            raw,
            const {
              'kind',
              'api_port',
              'node',
              'guest_kind',
              'vmid',
              'view_only',
            },
            'protocol(proxmox_vnc)',
          );
          final node = raw['node'];
          if (node is! String) {
            throw const FormatException('Proxmox node must be a string');
          }
          return ProxmoxVncEndpointConfig(
            apiPort: _port(raw['api_port'], 'api_port'),
            node: node,
            guestKind: ProxmoxGuestKind.fromWire(raw['guest_kind']),
            vmid: _uint32NonZero(raw['vmid'], 'vmid'),
            viewOnly: _optionalBool(raw, 'view_only', fallback: false),
          );
        }(),
      'rustdesk' => () {
          _expectAllowedKeys(
            raw,
            const {
              'kind',
              'peer_id',
              'direct_port',
              'prefer_embedded',
            },
            'protocol(rustdesk)',
          );
          return RustDeskEndpointConfig(
            peerId: _optionalNonEmptyString(raw, 'peer_id'),
            directPort: raw['direct_port'] == null
                ? null
                : _port(raw['direct_port'], 'direct_port'),
            preferEmbedded:
                _optionalBool(raw, 'prefer_embedded', fallback: false),
          );
        }(),
      _ => throw FormatException('Unknown endpoint protocol kind: $kind'),
    };
  }
}

final class RdpEndpointConfig extends EndpointProtocolConfig {
  RdpEndpointConfig({
    this.port = 3389,
    this.domain,
    this.usernameOverride,
    this.nlaRequired = true,
    this.clipboardSharing = false,
    this.audioPlayback = true,
  }) {
    _validatePortValue(port, 'port');
    _validateOptionalToken(domain, 'domain');
    _validateOptionalToken(usernameOverride, 'username_override');
  }

  final int port;
  final String? domain;
  @override
  final String? usernameOverride;
  final bool nlaRequired;
  final bool clipboardSharing;
  final bool audioPlayback;

  @override
  String get kind => 'rdp';

  @override
  int get tunnelTargetPort => port;

  @override
  Map<String, Object?> toJson() => {
        'audio_playback': audioPlayback,
        'clipboard_sharing': clipboardSharing,
        if (domain != null) 'domain': domain,
        'kind': kind,
        'nla_required': nlaRequired,
        'port': port,
        if (usernameOverride != null) 'username_override': usernameOverride,
      };

  @override
  bool operator ==(Object other) =>
      other is RdpEndpointConfig &&
      other.port == port &&
      other.domain == domain &&
      other.usernameOverride == usernameOverride &&
      other.nlaRequired == nlaRequired &&
      other.clipboardSharing == clipboardSharing &&
      other.audioPlayback == audioPlayback;

  @override
  int get hashCode => Object.hash(
        port,
        domain,
        usernameOverride,
        nlaRequired,
        clipboardSharing,
        audioPlayback,
      );
}

final class VncEndpointConfig extends EndpointProtocolConfig {
  VncEndpointConfig({
    this.port = 5900,
    this.usernameOverride,
    this.viewOnly = false,
    this.clipboardSharing = false,
    this.colorDepth = VncColorDepth.trueColor24,
  }) {
    _validatePortValue(port, 'port');
    _validateOptionalToken(usernameOverride, 'username_override');
  }

  final int port;
  @override
  final String? usernameOverride;
  final bool viewOnly;
  final bool clipboardSharing;
  final VncColorDepth colorDepth;

  @override
  String get kind => 'vnc';

  @override
  int get tunnelTargetPort => port;

  @override
  Map<String, Object?> toJson() => {
        'clipboard_sharing': clipboardSharing,
        'color_depth': colorDepth.wire,
        'kind': kind,
        'port': port,
        if (usernameOverride != null) 'username_override': usernameOverride,
        'view_only': viewOnly,
      };

  @override
  bool operator ==(Object other) =>
      other is VncEndpointConfig &&
      other.port == port &&
      other.usernameOverride == usernameOverride &&
      other.viewOnly == viewOnly &&
      other.clipboardSharing == clipboardSharing &&
      other.colorDepth == colorDepth;

  @override
  int get hashCode => Object.hash(
        port,
        usernameOverride,
        viewOnly,
        clipboardSharing,
        colorDepth,
      );
}

final class ProxmoxVncEndpointConfig extends EndpointProtocolConfig {
  ProxmoxVncEndpointConfig({
    this.apiPort = 8006,
    required this.node,
    required this.guestKind,
    required this.vmid,
    this.viewOnly = false,
  }) {
    _validatePortValue(apiPort, 'api_port');
    if (node.trim().isEmpty ||
        _whitespaceOrControl.hasMatch(node) ||
        node.contains('/')) {
      throw FormatException('Invalid Proxmox node: $node');
    }
    if (vmid < 1 || vmid > 0xffffffff) {
      throw FormatException('Invalid Proxmox vmid: $vmid');
    }
  }

  final int apiPort;
  final String node;
  final ProxmoxGuestKind guestKind;
  final int vmid;
  final bool viewOnly;

  @override
  String get kind => 'proxmox_vnc';

  @override
  int get tunnelTargetPort => apiPort;

  @override
  Map<String, Object?> toJson() => {
        'api_port': apiPort,
        'guest_kind': guestKind.wire,
        'kind': kind,
        'node': node,
        'view_only': viewOnly,
        'vmid': vmid,
      };

  @override
  bool operator ==(Object other) =>
      other is ProxmoxVncEndpointConfig &&
      other.apiPort == apiPort &&
      other.node == node &&
      other.guestKind == guestKind &&
      other.vmid == vmid &&
      other.viewOnly == viewOnly;

  @override
  int get hashCode => Object.hash(apiPort, node, guestKind, vmid, viewOnly);
}

final class RustDeskEndpointConfig extends EndpointProtocolConfig {
  RustDeskEndpointConfig({
    this.peerId,
    this.directPort,
    this.preferEmbedded = false,
  }) {
    if (peerId == null && directPort == null) {
      throw const FormatException(
        'RustDesk endpoint requires peerId or directPort',
      );
    }
    if (directPort != null) {
      _validatePortValue(directPort!, 'direct_port');
    }
    if (peerId != null) {
      final p = peerId!;
      if (p.trim().isEmpty ||
          p.trim() != p ||
          p.length > 64 ||
          p.contains('://') ||
          _rustDeskForbidden.hasMatch(p)) {
        throw FormatException('Invalid RustDesk peer_id: $p');
      }
    }
  }

  final String? peerId;
  final int? directPort;
  final bool preferEmbedded;

  @override
  String get kind => 'rustdesk';

  @override
  int? get tunnelTargetPort => directPort;

  @override
  Map<String, Object?> toJson() => {
        if (directPort != null) 'direct_port': directPort,
        'kind': kind,
        if (peerId != null) 'peer_id': peerId,
        'prefer_embedded': preferEmbedded,
      };

  @override
  bool operator ==(Object other) =>
      other is RustDeskEndpointConfig &&
      other.peerId == peerId &&
      other.directPort == directPort &&
      other.preferEmbedded == preferEmbedded;

  @override
  int get hashCode => Object.hash(peerId, directPort, preferEmbedded);
}

/// A remote desktop / graphical endpoint mounted under a [HostProfile].
class HostEndpoint {
  HostEndpoint({
    required this.label,
    this.tunnel = DesktopTunnelMode.inheritRoute,
    this.remoteBindHost,
    this.credential = const EndpointCredentialBinding.inheritHost(),
    this.resolution = const DesktopResolutionPolicy.dynamicFit(),
    required this.protocol,
  }) {
    if (label.trim().isEmpty) {
      throw const FormatException('HostEndpoint label must not be empty');
    }
    if (remoteBindHost != null) {
      if (tunnel != DesktopTunnelMode.viaSelfSsh) {
        throw const FormatException(
          'remote_bind_host is only permitted when tunnel is via_self_ssh',
        );
      }
      if (remoteBindHost!.trim().isEmpty ||
          _whitespaceOrControl.hasMatch(remoteBindHost!)) {
        throw FormatException('Invalid remote_bind_host: $remoteBindHost');
      }
    }
  }

  final String label;
  final DesktopTunnelMode tunnel;
  final String? remoteBindHost;
  final EndpointCredentialBinding credential;
  final DesktopResolutionPolicy resolution;
  final EndpointProtocolConfig protocol;

  String? get effectiveRemoteBindHost => tunnel == DesktopTunnelMode.viaSelfSsh
      ? (remoteBindHost ?? '127.0.0.1')
      : null;

  int? get tunnelTargetPort => protocol.tunnelTargetPort;

  Map<String, Object?> toJson() => {
        'credential': credential.toJson(),
        'label': label,
        'protocol': protocol.toJson(),
        if (remoteBindHost != null) 'remote_bind_host': remoteBindHost,
        'resolution': resolution.toJson(),
        'tunnel': tunnel.wire,
      };

  static HostEndpoint fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('HostEndpoint must be a JSON object');
    }
    _expectAllowedKeys(
      raw,
      const {
        'label',
        'tunnel',
        'remote_bind_host',
        'credential',
        'resolution',
        'protocol',
      },
      'HostEndpoint',
    );
    final label = raw['label'];
    if (label is! String) {
      throw const FormatException('HostEndpoint label must be a string');
    }
    return HostEndpoint(
      label: label,
      tunnel: DesktopTunnelMode.fromWire(raw['tunnel']),
      remoteBindHost: _optionalNonEmptyString(raw, 'remote_bind_host'),
      credential: EndpointCredentialBinding.fromJson(raw['credential']),
      resolution: DesktopResolutionPolicy.fromJson(raw['resolution']),
      protocol: EndpointProtocolConfig.fromJson(raw['protocol']),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HostEndpoint &&
      other.label == label &&
      other.tunnel == tunnel &&
      other.remoteBindHost == remoteBindHost &&
      other.credential == credential &&
      other.resolution == resolution &&
      other.protocol == protocol;

  @override
  int get hashCode => Object.hash(
        label,
        tunnel,
        remoteBindHost,
        credential,
        resolution,
        protocol,
      );

  @override
  String toString() =>
      'HostEndpoint(label: $label, protocol: ${protocol.kind}, tunnel: ${tunnel.wire})';
}

/// Parses an endpoints JSON map strictly (validates every key and value).
Map<String, HostEndpoint> parseHostEndpointsStrict(Object? raw) {
  if (raw == null) return const {};
  if (raw is! Map) {
    throw const FormatException('shunEndpoints must be a JSON object');
  }
  final sorted = SplayTreeMap<String, HostEndpoint>();
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw const FormatException('Endpoint key must be a string');
    }
    requireValidEndpointId(key);
    sorted[key] = HostEndpoint.fromJson(entry.value);
  }
  return Map.unmodifiable(sorted);
}

/// Parses valid endpoints losslessly while skipping unrecognized future kinds
/// so reading a synced vault from a newer desktop/mobile build never crashes.
Map<String, HostEndpoint> parseHostEndpointsLossless(Object? raw) {
  if (raw is! Map) return const {};
  final sorted = SplayTreeMap<String, HostEndpoint>();
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String || !isValidEndpointId(key)) continue;
    try {
      sorted[key] = HostEndpoint.fromJson(entry.value);
    } on FormatException {
      // Unknown future protocol variant stays intact inside raw HostProfile.data.
    }
  }
  return Map.unmodifiable(sorted);
}

/// Deterministically serializes [endpoints] sorted by [EndpointId].
Map<String, Object?> encodeHostEndpoints(Map<String, HostEndpoint> endpoints) {
  final sortedKeys = endpoints.keys.toList()..sort();
  return {
    for (final key in sortedKeys) ...{
      () {
        requireValidEndpointId(key);
        return key;
      }(): endpoints[key]!.toJson(),
    },
  };
}

void _expectAllowedKeys(Map raw, Set<String> allowed, String context) {
  for (final key in raw.keys) {
    if (key is! String || !allowed.contains(key)) {
      throw FormatException('Unexpected field "$key" in $context');
    }
  }
}

void _expectExactKeys(Map raw, Set<String> expected, String context) {
  _expectAllowedKeys(raw, expected, context);
  for (final key in expected) {
    if (!raw.containsKey(key)) {
      throw FormatException('Missing required field "$key" in $context');
    }
  }
}

int _uint16(Object? value, String field) {
  if (value is! int || value < 1 || value > 0xffff) {
    throw FormatException('Field "$field" must be an integer in 1..65535');
  }
  return value;
}

int _port(Object? value, String field) => _uint16(value, field);

void _validatePortValue(int value, String field) {
  if (value < 1 || value > 0xffff) {
    throw FormatException('Field "$field" must be in 1..65535: $value');
  }
}

int _uint32NonZero(Object? value, String field) {
  if (value is! int || value < 1 || value > 0xffffffff) {
    throw FormatException('Field "$field" must be a positive 32-bit integer');
  }
  return value;
}

bool _optionalBool(Map raw, String key, {required bool fallback}) {
  if (!raw.containsKey(key) || raw[key] == null) return fallback;
  final v = raw[key];
  if (v is! bool) {
    throw FormatException('Field "$key" must be a boolean');
  }
  return v;
}

String? _optionalNonEmptyString(Map raw, String key) {
  if (!raw.containsKey(key) || raw[key] == null) return null;
  final v = raw[key];
  if (v is! String) {
    throw FormatException('Field "$key" must be a string');
  }
  _validateOptionalToken(v, key);
  return v;
}

void _validateOptionalToken(String? value, String field) {
  if (value == null) return;
  if (value.trim().isEmpty || _controlChars.hasMatch(value)) {
    throw FormatException(
      'Field "$field" must not be empty or contain control characters',
    );
  }
}
