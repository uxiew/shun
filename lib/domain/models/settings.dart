enum SyncProviderType { webdav, githubGist, s3 }

const minTerminalFontSize = 6.0;

const maxTerminalFontSize = 24.0;

/// 终端下面的输入方式（R25 第一部分，所有者 10-07 提的）。记住上次用的，下次打开终端照旧。
/// - [terminalInputSystem]：系统键盘直接打进终端（原来的方式）；
/// - [terminalInputKeys]：App 的按键面板（方向键、Tab、Esc、修饰键、符号、F 键）；
/// - [terminalInputCompose]：大输入框，用系统输入法打字、说话，打完点「发送」。
const terminalInputSystem = 'system';
const terminalInputKeys = 'keys';
const terminalInputCompose = 'compose';
const supportedTerminalInputModes = <String>{
  terminalInputSystem,
  terminalInputKeys,
  terminalInputCompose,
};
const defaultAiModel = 'gpt-4.1-mini';
const maxAiChatHistoryMessages = 30;
const defaultAiReasoningEffort = 'default';
const supportedAiReasoningEfforts = <String>[
  defaultAiReasoningEffort,
  'minimal',
  'low',
  'medium',
  'high',
];
const supportedCustomBackgroundAlignments = <String>{
  'topLeft',
  'topCenter',
  'topRight',
  'centerLeft',
  'center',
  'centerRight',
  'bottomLeft',
  'bottomCenter',
  'bottomRight',
};
const supportedCustomBackgroundScopes = <String>{'global', 'terminal'};

class TerminalCustomKey {
  const TerminalCustomKey({
    required this.id,
    required this.label,
    required this.value,
  });

  factory TerminalCustomKey.fromJson(Map<String, dynamic> json) =>
      TerminalCustomKey(
        id: json['id']?.toString() ?? '',
        label: json['label']?.toString() ?? '',
        value: json['value']?.toString() ?? '',
      );

  final String id;
  final String label;
  final String value;

  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        'value': value,
      };
}

const defaultTailscaleSyncSeconds = 60;
const tailscaleSyncChoices = [30, 60, 300, 900, 0];

class AppSettings {
  const AppSettings({
    this.themeMode = 'dark',
    this.uiThemeId = 'tokyo-night',
    this.serverViewMode = 'list',
    this.terminalFontSize = 14,
    this.terminalSecureKeyboard = false,
    this.terminalFullscreenSwipe = false,
    this.terminalShowMinimap = false,
    this.terminalInputMode = terminalInputSystem,
    this.allowSensitiveScreenshots = false,
    this.tailscaleSyncSeconds = defaultTailscaleSyncSeconds,
    this.appLockEnabled = false,
    this.appLockGraceSeconds = 60,
    this.appLockSkipWhileConnected = false,
    this.appLockPinOnly = false,
    this.appLockAllowWeakBiometrics = false,
    this.sftpSyntaxHighlight = true,
    this.customBackgroundEnabled = false,
    this.customBackgroundPath = '',
    this.customBackgroundOpacity = 0.35,
    this.customBackgroundAlignment = 'center',
    this.customBackgroundScope = 'global',
    this.language = 'zh-CN',
    this.aiEndpoint = 'https://api.openai.com/v1',
    this.aiModel = defaultAiModel,
    this.aiModels = const [defaultAiModel],
    this.aiReasoningEffort = defaultAiReasoningEffort,
    this.aiIncludeTerminalContext = false,
    this.autoSyncEnabled = false,
    this.terminalQuickKeys = defaultTerminalQuickKeys,
    this.terminalCustomKeys = const [],
    this.terminalQuickKeysExact = false,
    this.terminalKeyHeight = defaultTerminalKeyHeight,
    this.terminalKeyRepeatMs = defaultTerminalKeyRepeatMs,
    this.terminalKeyHaptics = false,
  });

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final customKeys = (json['terminalCustomKeys'] as List? ?? const [])
        .whereType<Map>()
        .map((value) => TerminalCustomKey.fromJson(
              Map<String, dynamic>.from(value),
            ))
        .where((key) =>
            key.id.startsWith('custom-') &&
            key.label.isNotEmpty &&
            key.value.isNotEmpty)
        .toList(growable: false);
    final supported = {
      ...supportedTerminalQuickKeys,
      ...customKeys.map((key) => key.id),
    };
    final rawStoredOrder = (json['terminalQuickKeys'] as List? ?? const [])
        .map((value) => value.toString())
        .toList();
    final storedOrder = rawStoredOrder.where(supported.contains).toList();
    final order = storedOrder.isEmpty ||
            _sameStrings(rawStoredOrder, legacyDefaultTerminalQuickKeys) ||
            _sameStrings(
                rawStoredOrder, previousMobileDefaultTerminalQuickKeys) ||
            _sameStrings(rawStoredOrder, r18DefaultTerminalQuickKeys) ||
            _sameStrings(rawStoredOrder, r25DefaultTerminalQuickKeys)
        ? defaultTerminalQuickKeys
        : storedOrder;
    final selectedAiModel =
        json['aiModel']?.toString().trim() ?? defaultAiModel;
    final aiModels = _normalizeAiModels(
      json['aiModels'],
      selectedAiModel: selectedAiModel,
    );
    return AppSettings(
      themeMode: json['themeMode']?.toString() ?? 'dark',
      uiThemeId: json['uiThemeId']?.toString() ?? 'tokyo-night',
      serverViewMode: _serverViewMode(json['serverViewMode']?.toString()),
      terminalFontSize: ((json['terminalFontSize'] as num?)?.toDouble() ?? 14)
          .clamp(minTerminalFontSize, maxTerminalFontSize)
          .toDouble(),
      terminalSecureKeyboard: json['terminalSecureKeyboard'] == true,
      terminalFullscreenSwipe: json['terminalFullscreenSwipe'] == true,
      terminalShowMinimap: json['terminalShowMinimap'] == true,
      terminalInputMode:
          supportedTerminalInputModes.contains(json['terminalInputMode'])
              ? json['terminalInputMode'] as String
              : terminalInputSystem,
      allowSensitiveScreenshots: json['allowSensitiveScreenshots'] == true,
      tailscaleSyncSeconds:
          tailscaleSyncChoices.contains(json['tailscaleSyncSeconds'])
              ? json['tailscaleSyncSeconds'] as int
              : defaultTailscaleSyncSeconds,
      appLockEnabled: json['appLockEnabled'] == true,
      appLockGraceSeconds: (json['appLockGraceSeconds'] as num?)?.toInt() ?? 60,
      appLockSkipWhileConnected: json['appLockSkipWhileConnected'] == true,
      appLockPinOnly: json['appLockPinOnly'] == true,
      appLockAllowWeakBiometrics: json['appLockAllowWeakBiometrics'] == true,
      sftpSyntaxHighlight: json['sftpSyntaxHighlight'] != false,
      customBackgroundEnabled: json['customBackgroundEnabled'] == true,
      customBackgroundPath: json['customBackgroundPath']?.toString() ?? '',
      customBackgroundOpacity:
          ((json['customBackgroundOpacity'] as num?)?.toDouble() ?? 0.35)
              .clamp(0.05, 1.0)
              .toDouble(),
      customBackgroundAlignment: _customBackgroundAlignment(
        json['customBackgroundAlignment']?.toString(),
      ),
      customBackgroundScope: _customBackgroundScope(
        json['customBackgroundScope']?.toString(),
      ),
      language: json['language']?.toString() ?? 'zh-CN',
      aiEndpoint: json['aiEndpoint']?.toString() ?? 'https://api.openai.com/v1',
      aiModel:
          aiModels.contains(selectedAiModel) ? selectedAiModel : aiModels.first,
      aiModels: aiModels,
      aiReasoningEffort: _aiReasoningEffort(
        json['aiReasoningEffort']?.toString(),
      ),
      aiIncludeTerminalContext: json['aiIncludeTerminalContext'] == true,
      autoSyncEnabled: json['autoSyncEnabled'] == true,
      terminalQuickKeys: order,
      terminalCustomKeys: customKeys,
      terminalQuickKeysExact: json['terminalQuickKeysExact'] == true,
      terminalKeyHeight: (json['terminalKeyHeight'] as num?)?.toDouble() ??
          defaultTerminalKeyHeight,
      terminalKeyRepeatMs: (json['terminalKeyRepeatMs'] as num?)?.toInt() ??
          defaultTerminalKeyRepeatMs,
      terminalKeyHaptics: json['terminalKeyHaptics'] == true,
    );
  }

  final String themeMode;
  final String uiThemeId;
  final String serverViewMode;
  final double terminalFontSize;
  final bool terminalSecureKeyboard;

  /// 「全屏程序里滑动翻页」（10-07）：less、vim 这类全屏程序没开鼠标报告时，手指滑动发 ↑/↓。默认关，
  /// 没开 mouse 的 tmux 也算全屏程序，↑ 会到 shell、翻出上一条历史命令（R19）。改了开着的终端马上生效。
  final bool terminalFullscreenSwipe;

  /// 终端右侧可选显示小地图（R50）：默认关，开启后显示缓冲区密度与当前视口缩略条。
  final bool terminalShowMinimap;

  /// 上次用的输入方式（[supportedTerminalInputModes]）。
  final String terminalInputMode;

  /// 带密码、私钥口令、代理口令的页面允不允许截屏（R44）。默认不允许：那些页面的窗口带 FLAG_SECURE，
  /// 截屏、录屏、最近任务里都是黑的。只管 Android；终端页不管开不开都能截。
  final bool allowSensitiveScreenshots;

  /// 停在「连接」页时隔多久读一次 Tailscale 设备状态。0：不定时读，只在进这页时读。
  final int tailscaleSyncSeconds;

  /// 应用锁（R46）。只挡住打开 App，不授权任何签名或访问请求。
  final bool appLockEnabled;

  /// 离开多少秒后回来要解锁。0 是立即。
  final int appLockGraceSeconds;

  /// 有连着的终端时回来不用解锁。
  final bool appLockSkipWhileConnected;

  /// 不弹生物识别，直接用手机的 PIN 或图案。
  final bool appLockPinOnly;

  /// 允许系统算「弱」的生物识别（比如部分手机的面容）。Android 11 起才有区别。
  final bool appLockAllowWeakBiometrics;
  final bool sftpSyntaxHighlight;
  final bool customBackgroundEnabled;
  final String customBackgroundPath;
  final double customBackgroundOpacity;
  final String customBackgroundAlignment;
  final String customBackgroundScope;
  final String language;
  final String aiEndpoint;
  final String aiModel;
  final List<String> aiModels;
  final String aiReasoningEffort;
  final bool aiIncludeTerminalContext;
  final bool autoSyncEnabled;
  final List<String> terminalQuickKeys;
  final List<TerminalCustomKey> terminalCustomKeys;

  /// [terminalQuickKeys] 就是用户要的那一套（在快捷键设置里存过）。没存过时，快捷键栏把默认键里缺的补在最后：
  /// 老用户自己排过的顺序里没有后来新加的键。存过之后再补，用户拿掉的键就又回来了。
  final bool terminalQuickKeysExact;

  /// 快捷键栏每行多高（dp），见 [terminalKeyHeightChoices]。
  final double terminalKeyHeight;

  /// 方向键长按时多久发一次（毫秒），见 [terminalKeyRepeatChoices]。
  final int terminalKeyRepeatMs;

  /// 按键时轻震一下。手机系统的触感反馈关着时不震。
  final bool terminalKeyHaptics;

  AppSettings copyWith({
    String? themeMode,
    String? uiThemeId,
    String? serverViewMode,
    double? terminalFontSize,
    bool? terminalSecureKeyboard,
    bool? terminalFullscreenSwipe,
    bool? terminalShowMinimap,
    String? terminalInputMode,
    bool? allowSensitiveScreenshots,
    int? tailscaleSyncSeconds,
    bool? appLockEnabled,
    int? appLockGraceSeconds,
    bool? appLockSkipWhileConnected,
    bool? appLockPinOnly,
    bool? appLockAllowWeakBiometrics,
    bool? sftpSyntaxHighlight,
    bool? customBackgroundEnabled,
    String? customBackgroundPath,
    double? customBackgroundOpacity,
    String? customBackgroundAlignment,
    String? customBackgroundScope,
    String? language,
    String? aiEndpoint,
    String? aiModel,
    List<String>? aiModels,
    String? aiReasoningEffort,
    bool? aiIncludeTerminalContext,
    bool? autoSyncEnabled,
    List<String>? terminalQuickKeys,
    List<TerminalCustomKey>? terminalCustomKeys,
    bool? terminalQuickKeysExact,
    double? terminalKeyHeight,
    int? terminalKeyRepeatMs,
    bool? terminalKeyHaptics,
  }) =>
      AppSettings(
        themeMode: themeMode ?? this.themeMode,
        uiThemeId: uiThemeId ?? this.uiThemeId,
        serverViewMode: serverViewMode ?? this.serverViewMode,
        terminalFontSize: terminalFontSize ?? this.terminalFontSize,
        terminalSecureKeyboard:
            terminalSecureKeyboard ?? this.terminalSecureKeyboard,
        terminalFullscreenSwipe:
            terminalFullscreenSwipe ?? this.terminalFullscreenSwipe,
        terminalShowMinimap: terminalShowMinimap ?? this.terminalShowMinimap,
        terminalInputMode: terminalInputMode ?? this.terminalInputMode,
        allowSensitiveScreenshots:
            allowSensitiveScreenshots ?? this.allowSensitiveScreenshots,
        tailscaleSyncSeconds: tailscaleSyncSeconds ?? this.tailscaleSyncSeconds,
        appLockEnabled: appLockEnabled ?? this.appLockEnabled,
        appLockGraceSeconds: appLockGraceSeconds ?? this.appLockGraceSeconds,
        appLockSkipWhileConnected:
            appLockSkipWhileConnected ?? this.appLockSkipWhileConnected,
        appLockPinOnly: appLockPinOnly ?? this.appLockPinOnly,
        appLockAllowWeakBiometrics:
            appLockAllowWeakBiometrics ?? this.appLockAllowWeakBiometrics,
        sftpSyntaxHighlight: sftpSyntaxHighlight ?? this.sftpSyntaxHighlight,
        customBackgroundEnabled:
            customBackgroundEnabled ?? this.customBackgroundEnabled,
        customBackgroundPath: customBackgroundPath ?? this.customBackgroundPath,
        customBackgroundOpacity:
            customBackgroundOpacity ?? this.customBackgroundOpacity,
        customBackgroundAlignment:
            customBackgroundAlignment ?? this.customBackgroundAlignment,
        customBackgroundScope:
            customBackgroundScope ?? this.customBackgroundScope,
        language: language ?? this.language,
        aiEndpoint: aiEndpoint ?? this.aiEndpoint,
        aiModel: aiModel ?? this.aiModel,
        aiModels: aiModels ?? this.aiModels,
        aiReasoningEffort: aiReasoningEffort ?? this.aiReasoningEffort,
        aiIncludeTerminalContext:
            aiIncludeTerminalContext ?? this.aiIncludeTerminalContext,
        autoSyncEnabled: autoSyncEnabled ?? this.autoSyncEnabled,
        terminalQuickKeys: terminalQuickKeys ?? this.terminalQuickKeys,
        terminalCustomKeys: terminalCustomKeys ?? this.terminalCustomKeys,
        terminalQuickKeysExact:
            terminalQuickKeysExact ?? this.terminalQuickKeysExact,
        terminalKeyHeight: terminalKeyHeight ?? this.terminalKeyHeight,
        terminalKeyRepeatMs: terminalKeyRepeatMs ?? this.terminalKeyRepeatMs,
        terminalKeyHaptics: terminalKeyHaptics ?? this.terminalKeyHaptics,
      );

  Map<String, dynamic> toJson() => {
        'themeMode': themeMode,
        'uiThemeId': uiThemeId,
        'serverViewMode': serverViewMode,
        'terminalFontSize': terminalFontSize,
        'terminalSecureKeyboard': terminalSecureKeyboard,
        'terminalFullscreenSwipe': terminalFullscreenSwipe,
        'terminalShowMinimap': terminalShowMinimap,
        'terminalInputMode': terminalInputMode,
        'allowSensitiveScreenshots': allowSensitiveScreenshots,
        'tailscaleSyncSeconds': tailscaleSyncSeconds,
        'appLockEnabled': appLockEnabled,
        'appLockGraceSeconds': appLockGraceSeconds,
        'appLockSkipWhileConnected': appLockSkipWhileConnected,
        'appLockPinOnly': appLockPinOnly,
        'appLockAllowWeakBiometrics': appLockAllowWeakBiometrics,
        'sftpSyntaxHighlight': sftpSyntaxHighlight,
        'customBackgroundEnabled': customBackgroundEnabled,
        'customBackgroundPath': customBackgroundPath,
        'customBackgroundOpacity': customBackgroundOpacity,
        'customBackgroundAlignment': customBackgroundAlignment,
        'customBackgroundScope': customBackgroundScope,
        'language': language,
        'aiEndpoint': aiEndpoint,
        'aiModel': aiModel,
        'aiModels': aiModels,
        'aiReasoningEffort': aiReasoningEffort,
        'aiIncludeTerminalContext': aiIncludeTerminalContext,
        'autoSyncEnabled': autoSyncEnabled,
        'terminalQuickKeys': terminalQuickKeys,
        'terminalCustomKeys':
            terminalCustomKeys.map((key) => key.toJson()).toList(),
        'terminalQuickKeysExact': terminalQuickKeysExact,
        'terminalKeyHeight': terminalKeyHeight,
        'terminalKeyRepeatMs': terminalKeyRepeatMs,
        'terminalKeyHaptics': terminalKeyHaptics,
      };

  static String _serverViewMode(String? value) =>
      const {'grid', 'list', 'tree'}.contains(value) ? value! : 'list';

  static String _customBackgroundAlignment(String? value) =>
      supportedCustomBackgroundAlignments.contains(value) ? value! : 'center';

  static String _customBackgroundScope(String? value) =>
      supportedCustomBackgroundScopes.contains(value) ? value! : 'global';

  static String _aiReasoningEffort(String? value) =>
      supportedAiReasoningEfforts.contains(value)
          ? value!
          : defaultAiReasoningEffort;

  static List<String> _normalizeAiModels(
    Object? value, {
    required String selectedAiModel,
  }) {
    final models = <String>[];
    void add(String model) {
      final normalized = model.trim();
      if (normalized.isNotEmpty && !models.contains(normalized)) {
        models.add(normalized);
      }
    }

    if (value is List) {
      for (final model in value) {
        add(model.toString());
      }
    }
    add(selectedAiModel);
    if (models.isEmpty) add(defaultAiModel);
    return List<String>.unmodifiable(models);
  }
}

/// 快捷键栏的默认顺序：两行，每行 7 个（屏幕够宽时，见 `terminal_special_keys.dart`）。
/// Home ↑ End 正好在 ← ↓ → 上面，PgUp 在 PgDn 上面（PgUp/PgDn 是 10-07 加的）。
/// 「粘贴」10-30 挪到了按键面板顶上那行（R26 所有者要的），它的位置换成 Ctrl+C。
const defaultTerminalQuickKeys = <String>[
  'escape',
  'alt',
  'home',
  'arrowUp',
  'end',
  'pageUp',
  'ctrlC',
  'tab',
  'ctrl',
  'arrowLeft',
  'arrowDown',
  'arrowRight',
  'pageDown',
  'shift',
];

/// 10-07 到 10-30 的默认（含「粘贴」）。存的顺序正好是它时换成新默认。
const r25DefaultTerminalQuickKeys = <String>[
  'escape',
  'alt',
  'home',
  'arrowUp',
  'end',
  'pageUp',
  'paste',
  'tab',
  'ctrl',
  'arrowLeft',
  'arrowDown',
  'arrowRight',
  'pageDown',
  'shift',
];

/// R18 到 10-07 的默认（12 个，每行 6 个）。存的顺序正好是它时换成新默认：
/// 不然新加的 PgUp/PgDn 会排到最后，方向键上下就对不齐了。
const r18DefaultTerminalQuickKeys = <String>[
  'escape',
  'alt',
  'home',
  'arrowUp',
  'end',
  'paste',
  'tab',
  'ctrl',
  'arrowLeft',
  'arrowDown',
  'arrowRight',
  'shift',
];

const previousMobileDefaultTerminalQuickKeys = <String>[
  'escape',
  'alt',
  'ctrl',
  'shift',
  'tab',
  'arrowUp',
  'arrowDown',
  'arrowLeft',
  'arrowRight',
  'home',
  'end',
  'paste',
];

/// 不含「粘贴」：自己排过顺序、里面有粘贴的，读出来时就拿掉了（挪到面板上，见上面）。
const supportedTerminalQuickKeys = <String>[
  ...defaultTerminalQuickKeys,
  'ctrlD',
  'ctrlZ',
  'pipe',
  'slash',
  'tilde',
  // 下面这些是模板用的（R45），也能在快捷键设置里单独加。
  'ctrlB',
  'ctrlR',
  'shiftTab',
  'enter',
  'backspace',
  'delete',
  'colon',
  'at',
  'bang',
  'backslash',
  'dollar',
  'minus',
];

/// 一套起点布局。选了只是把列表换成这些键，还能接着改（R45）。
class TerminalKeyTemplate {
  const TerminalKeyTemplate(this.id, this.label, this.keys);

  final String id;
  final String label;
  final List<String> keys;
}

/// 每套 14 个，两行放完。方向键都排成倒 T：↑ 在 ↓ 正上方，这是第 5 列。
const terminalKeyTemplates = <TerminalKeyTemplate>[
  TerminalKeyTemplate('tmux-vim', 'tmux / vim', [
    'escape', 'ctrlB', 'colon', 'slash', 'arrowUp', 'pageUp', 'ctrlC', //
    'tab', 'ctrl', 'alt', 'arrowLeft', 'arrowDown', 'arrowRight', 'pageDown',
  ]),
  TerminalKeyTemplate('ai-cli', 'AI 命令行', [
    'escape', 'shiftTab', 'slash', 'at', 'arrowUp', 'bang', 'ctrlC', //
    'tab', 'ctrl', 'ctrlR', 'arrowLeft', 'arrowDown', 'arrowRight', 'enter',
  ]),
  TerminalKeyTemplate('windows', 'Windows', [
    'escape', 'pipe', 'backslash', 'dollar', 'arrowUp', 'home', 'ctrlC', //
    'tab', 'ctrl', 'minus', 'arrowLeft', 'arrowDown', 'arrowRight', 'end',
  ]),
];

const defaultTerminalKeyHeight = 48.0;

/// 不给比 48dp 矮的：那是 Android 的最小触控目标（UX02），矮了手指按不准。
final terminalKeyHeightChoices = <double, String>{
  defaultTerminalKeyHeight: '标准',
  56.0: '高',
  64.0: '更高',
};

const defaultTerminalKeyRepeatMs = 70;

const terminalKeyRepeatChoices = <int, String>{
  120: '慢',
  defaultTerminalKeyRepeatMs: '标准',
  40: '快',
};

const legacyDefaultTerminalQuickKeys = <String>[
  'escape',
  'tab',
  'ctrlC',
  'ctrlD',
  'ctrlZ',
  'arrowUp',
  'arrowDown',
  'arrowLeft',
  'arrowRight',
  'pipe',
  'slash',
  'tilde',
  'hideKeyboard',
];

bool _sameStrings(List<String> left, List<String> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

class SyncConnection {
  const SyncConnection({
    required this.type,
    required this.endpoint,
    this.username,
    this.secret,
    this.resourceId,
    this.region,
    this.bucket,
    this.accessKeyId,
    this.sessionToken,
    this.prefix,
    this.forcePathStyle = true,
    this.allowInsecure = false,
  });

  factory SyncConnection.fromJson(Map<String, dynamic> json) => SyncConnection(
        type: SyncProviderType.values.firstWhere(
          (value) => value.name == json['type'],
          orElse: () => SyncProviderType.webdav,
        ),
        endpoint: json['endpoint']?.toString() ?? '',
        username: json['username']?.toString(),
        resourceId: json['resourceId']?.toString(),
        region: json['region']?.toString(),
        bucket: json['bucket']?.toString(),
        accessKeyId: json['accessKeyId']?.toString(),
        prefix: json['prefix']?.toString(),
        forcePathStyle: json['forcePathStyle'] as bool? ?? true,
        allowInsecure: json['allowInsecure'] as bool? ?? false,
      );

  final SyncProviderType type;
  final String endpoint;
  final String? username;
  final String? secret;
  final String? resourceId;
  final String? region;
  final String? bucket;
  final String? accessKeyId;
  final String? sessionToken;
  final String? prefix;
  final bool forcePathStyle;
  final bool allowInsecure;

  SyncConnection copyWith({
    SyncProviderType? type,
    String? endpoint,
    String? username,
    String? secret,
    String? resourceId,
    String? region,
    String? bucket,
    String? accessKeyId,
    String? sessionToken,
    String? prefix,
    bool? forcePathStyle,
    bool? allowInsecure,
  }) =>
      SyncConnection(
        type: type ?? this.type,
        endpoint: endpoint ?? this.endpoint,
        username: username ?? this.username,
        secret: secret ?? this.secret,
        resourceId: resourceId ?? this.resourceId,
        region: region ?? this.region,
        bucket: bucket ?? this.bucket,
        accessKeyId: accessKeyId ?? this.accessKeyId,
        sessionToken: sessionToken ?? this.sessionToken,
        prefix: prefix ?? this.prefix,
        forcePathStyle: forcePathStyle ?? this.forcePathStyle,
        allowInsecure: allowInsecure ?? this.allowInsecure,
      );

  Map<String, dynamic> toJson() => {
        'type': type.name,
        'endpoint': endpoint,
        'username': username,
        'resourceId': resourceId,
        'region': region,
        'bucket': bucket,
        'accessKeyId': accessKeyId,
        'prefix': prefix,
        'forcePathStyle': forcePathStyle,
        'allowInsecure': allowInsecure,
      };
}

class SyncVersionCheckpoint {
  const SyncVersionCheckpoint({
    required this.target,
    required this.version,
    required this.vaultFingerprint,
    this.encryptedBase,
  });

  factory SyncVersionCheckpoint.fromJson(Map<String, dynamic> json) =>
      SyncVersionCheckpoint(
        target: json['target']?.toString() ?? '',
        version: (json['version'] as num?)?.toInt() ?? 0,
        vaultFingerprint: json['vaultFingerprint']?.toString() ?? '',
        encryptedBase: json['encryptedBase'] is Map
            ? Map<String, dynamic>.from(json['encryptedBase'] as Map)
            : null,
      );

  final String target;
  final int version;
  final String vaultFingerprint;
  final Map<String, dynamic>? encryptedBase;

  Map<String, dynamic> toJson() => {
        'target': target,
        'version': version,
        'vaultFingerprint': vaultFingerprint,
        if (encryptedBase != null) 'encryptedBase': encryptedBase,
      };
}
