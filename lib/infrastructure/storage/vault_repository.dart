import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../domain/models/host.dart';
import '../../domain/models/settings.dart';
import '../../domain/models/vault.dart';
import '../../domain/vault/vault_secrets.dart';
import 'background_image_service.dart';
import '../ai/ai_workspace.dart';

final vaultRepositoryProvider = Provider<VaultRepository>(
  (ref) => throw StateError('VaultRepository has not been initialized'),
);

enum VaultChangeOrigin { local, remote }

class VaultChange {
  const VaultChange(this.vault, this.origin);

  final VaultData vault;
  final VaultChangeOrigin origin;
}

/// 保险库凭据的安全存储。
const vaultSecureStorage = FlutterSecureStorage(
  aOptions: AndroidOptions(
    encryptedSharedPreferences: true,
    // 显式写出默认文件名，不能省。flutter_secure_storage 9.2.4 的 Android 端只在调用带了
    // 非空文件名时才切换文件、从不切回默认（FlutterSecureStorage.java ensureOptions）：
    // 同一次运行里先碰过 UU/RustDesk 或 Tailscale 目录那几份带名字的存储，之后保险库的密码就
    // 全写进了它们的文件，重启后保险库读自己的文件读不到，报「无法解密」（R14 模拟器上撞到）。
    // 'FlutterSecureStorage' 就是原来的默认文件名，已经存着的凭据照常读得到。
    sharedPreferencesName: 'FlutterSecureStorage',
  ),
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
);

class VaultRepository {
  VaultRepository._(
    this._preferences,
    this._secureStorage,
    this._backgroundImageService,
  );

  static const _vaultKey = 'shun_vault_v1';
  static const _settingsKey = 'shun_settings_v1';
  static const _syncKey = 'shun_sync_v1';
  static const _syncVersionKey = 'shun_sync_version_v1';
  static const _syncReplicaKey = 'shun_pending_sync_v2';
  static const _masterPasswordKey = 'shun.sync.masterPassword';
  static const _aiApiKey = 'shun.ai.apiKey';
  static const _deviceIdKey = 'shun_device_id_v1';

  /// 哪些安全存储键存过非空凭据。只有键名（形如 `host.<id>.password`），没有值。
  static const _secretIndexKey = 'shun_secret_index_v1';

  final SharedPreferences _preferences;
  final FlutterSecureStorage _secureStorage;
  final BackgroundImageService _backgroundImageService;
  final _changes = StreamController<VaultChange>.broadcast();
  late final aiWorkspace = AiWorkspace(
    read: (key) => _secureStorage.read(key: 'shun.ai.workspace.$key'),
    write: (key, value) => value == null
        ? _secureStorage.delete(key: 'shun.ai.workspace.$key')
        : _secureStorage.write(key: 'shun.ai.workspace.$key', value: value),
  );
  VaultData? _cachedVault;
  Future<VaultData>? _vaultLoad;
  bool _vaultSecretsLoaded = false;
  SyncConnection? _cachedSyncConnection;
  Future<SyncConnection?>? _syncConnectionLoad;
  bool _syncConnectionLoaded = false;
  String? _cachedMasterPassword;
  Future<String?>? _masterPasswordLoad;
  bool _masterPasswordLoaded = false;

  static Future<VaultRepository> open({
    BackgroundImageService? backgroundImageService,
  }) async {
    final repository = VaultRepository._(
      await SharedPreferences.getInstance(),
      vaultSecureStorage,
      backgroundImageService ?? BackgroundImageService(),
    );
    repository.loadVaultPreview();
    return repository;
  }

  Stream<VaultData> get changes => _changes.stream.map((event) => event.vault);

  /// Emits only user-originated mutations. Cloud sync listens to this stream
  /// so applying a downloaded vault never schedules an upload loop.
  Stream<VaultData> get localChanges => _changes.stream
      .where((event) => event.origin == VaultChangeOrigin.local)
      .map((event) => event.vault);

  /// Returns the non-secret part of the vault directly from the in-memory
  /// preferences snapshot. This lets list-oriented screens render without
  /// waiting for platform keychain calls.
  VaultData? loadVaultPreview() {
    if (_cachedVault != null) return _cachedVault;
    try {
      return _cachedVault = _readStoredVault();
    } on Object {
      return null;
    }
  }

  Future<VaultData> loadVault() {
    if (_vaultSecretsLoaded && _cachedVault != null) {
      return Future.value(_cachedVault);
    }
    final active = _vaultLoad;
    if (active != null) return active;
    final operation = _loadVaultWithSecrets();
    _vaultLoad = operation;
    return operation.whenComplete(() {
      if (identical(_vaultLoad, operation)) _vaultLoad = null;
    });
  }

  VaultData _readStoredVault() {
    final raw = _preferences.getString(_vaultKey);
    if (raw == null) return VaultData.empty();
    return VaultData.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<VaultData> _loadVaultWithSecrets() async {
    final vault = _cachedVault ?? _readStoredVault();
    _savedSecretKeys ??= _loadSecretIndex();
    final legacyInstall = _savedSecretKeys == null;
    final seen = <String>{};
    _onSecretRead = (key, value) {
      if (value != null && value.isNotEmpty) seen.add(key);
    };
    // 这些是从普通存储里直接读出来的明文（见 [_moveSecretsOutOfPreferences]），要在补安全存储之前认。
    final plainSecrets = _hasPlainSecrets(vault);
    await Future.wait([
      ...vault.hosts.map(_loadHostSecrets),
      ...vault.keys.map(_loadKeySecrets),
      ...vault.proxyProfiles.map(_loadProxySecrets),
      ...vaultIdentityMaps(vault).map(_loadIdentitySecrets),
    ]);
    _onSecretRead = null;
    if (legacyInstall) {
      // 升级前的安装没有清单：按这次实际读到的补上，从此能认出「存过却读成空」。
      _savedSecretKeys = seen;
      await _persistSecretIndex();
    }
    if (plainSecrets) await _moveSecretsOutOfPreferences(vault);
    // A metadata-only edit (for example a snippet mutation) may complete while
    // platform keychain reads are still in flight. Keep that newer snapshot;
    // its host/key objects already received the hydrated secrets above.
    final latest = _cachedVault;
    final result = latest != null && !identical(latest, vault) ? latest : vault;
    _cachedVault = result;
    _vaultSecretsLoaded = true;
    return result;
  }

  /// 读不出来（解密失败）的凭据在安全存储里的键。
  ///
  /// 设备密钥失效（系统恢复、锁屏被重置）或密文被改动时，这些条目解不开。以前任何一条解不开，
  /// 整个保险库都加载失败：所有主机都连不上也改不了，界面上没有任何提示（SEC06 模拟器实测）。
  /// 现在逐条读，解不开的记在这里、当作没有，其余照常；用到它们的连接在拨号前拒绝并说明原因。
  final _unreadableSecrets = <String>{};

  Set<String> get unreadableSecrets => Set.unmodifiable(_unreadableSecrets);

  /// 存过凭据的键。为什么要单独记：Keystore 主密钥失效时，flutter_secure_storage 9.2.4 初始化
  /// 加密存储失败后不报错，而是悄悄换成它的旧版加密方式重新开一份——以前存的凭据全部读成空、不抛异常。
  /// 模拟器上改坏密钥集实测就是这样：没有任何提示，连接时当成「没存密码」去试。
  /// 有了这份清单，「清单里有、却读出空」就能认出来，和抛异常一样算解不开。
  /// null 表示旧安装还没有清单（升级后第一次加载时按实际读到的补上）。
  Set<String>? _savedSecretKeys;
  void Function(String key, String? value)? _onSecretRead;

  Set<String>? _loadSecretIndex() {
    return _preferences.getStringList(_secretIndexKey)?.toSet();
  }

  Future<void> _persistSecretIndex() async {
    final keys = _savedSecretKeys;
    if (keys == null) return;
    await _preferences.setStringList(_secretIndexKey, keys.toList()..sort());
  }

  Future<String?> _readSecret(String key) async {
    try {
      final value = await _secureStorage.read(key: key);
      if ((value == null || value.isEmpty) &&
          (_savedSecretKeys?.contains(key) ?? false)) {
        _unreadableSecrets.add(key);
        return null;
      }
      _unreadableSecrets.remove(key);
      _onSecretRead?.call(key, value);
      return value;
    } on Object {
      // 不带原始异常：平台异常的文本里有解密细节，没有必要进日志。
      _unreadableSecrets.add(key);
      return null;
    }
  }

  Future<void> _loadHostSecrets(HostProfile host) async {
    final hasTotp = host.data['totp'] is Map;
    final values = await Future.wait([
      _readSecret('host.${host.id}.password'),
      _readSecret('host.${host.id}.telnetPassword'),
      _readSecret('host.${host.id}.proxyPassword'),
      // 只有桌面端设过 TOTP 的主机才有这一条；本 App 的主机不多读一次安全存储。
      if (hasTotp) _readSecret('host.${host.id}.totpUri'),
    ]);
    final password = values[0];
    final telnet = values[1];
    final proxyPassword = values[2];
    final totpUri = hasTotp ? values[3] : null;
    if (password != null) host.data['password'] = password;
    if (telnet != null) host.data['telnetPassword'] = telnet;
    if (proxyPassword != null && host.data['proxyConfig'] is Map) {
      host.data['proxyConfig'] = {
        ...Map<String, dynamic>.from(host.data['proxyConfig'] as Map),
        'password': proxyPassword,
      };
    }
    if (totpUri != null && host.data['totp'] is Map) {
      host.data['totp'] = {
        ...Map<String, dynamic>.from(host.data['totp'] as Map),
        'uri': totpUri,
      };
    }
  }

  Future<void> _loadIdentitySecrets(Map<String, dynamic> identity) async {
    final password = await _readSecret('identity.${identity['id']}.password');
    if (password != null) identity['password'] = password;
  }

  static String? _totpUri(HostProfile host) {
    final totp = host.data['totp'];
    return totp is Map ? totp['uri']?.toString() : null;
  }

  /// 没设 TOTP 的主机不碰安全存储；以前存过、现在去掉了的才删。
  Future<void> _writeTotpSecret(HostProfile host) async {
    final key = 'host.${host.id}.totpUri';
    if (host.data['totp'] is Map ||
        (_savedSecretKeys?.contains(key) ?? false)) {
      await _writeSecret(key, _totpUri(host));
    }
  }

  /// 普通存储里留着的明文凭据：身份密码、TOTP 种子。R26 F25 之前 [vaultWithoutSecrets] 不认这两样，
  /// 导入桌面端文件后它们会原样写进 SharedPreferences。
  static bool _hasPlainSecrets(VaultData vault) =>
      vault.hosts.any((host) => (_totpUri(host) ?? '').isNotEmpty) ||
      vaultIdentityMaps(vault)
          .any((identity) => '${identity['password'] ?? ''}'.isNotEmpty);

  /// 把 [_hasPlainSecrets] 认出的明文搬进安全存储，再把普通存储里那份重写成不带凭据的。
  /// 不发变更通知：内容没变，只是换了存放位置，不该触发同步。
  Future<void> _moveSecretsOutOfPreferences(VaultData vault) async {
    for (final host in vault.hosts) {
      await _writeTotpSecret(host);
    }
    for (final identity in vaultIdentityMaps(vault)) {
      await _writeSecret('identity.${identity['id']}.password',
          identity['password']?.toString());
    }
    await _persistSecretIndex();
    await _preferences.setString(
        _vaultKey, jsonEncode(vaultWithoutSecrets(vault).toJson()));
  }

  Future<void> _loadKeySecrets(SshKeyProfile key) async {
    final values = await Future.wait([
      _readSecret('key.${key.id}.private'),
      _readSecret('key.${key.id}.passphrase'),
    ]);
    final privateKey = values[0];
    final passphrase = values[1];
    if (privateKey != null) key.data['privateKey'] = privateKey;
    if (passphrase != null) key.data['passphrase'] = passphrase;
  }

  Future<void> _loadProxySecrets(ProxyProfile profile) async {
    final password = await _readSecret('proxy.${profile.id}.password');
    if (password != null && profile.data['config'] is Map) {
      profile.data['config'] = {
        ...Map<String, dynamic>.from(profile.data['config'] as Map),
        'password': password,
      };
    }
  }

  Future<void> saveVault(VaultData vault, {bool remote = false}) async {
    final activeLoad = _vaultLoad;
    if (activeLoad != null) await activeLoad;
    final previousRaw = _preferences.getString(_vaultKey);
    if (previousRaw != null) {
      final previous = VaultData.fromJson(
        jsonDecode(previousRaw) as Map<String, dynamic>,
      );
      final hostIds = vault.hosts.map((value) => value.id).toSet();
      final keyIds = vault.keys.map((value) => value.id).toSet();
      final proxyIds = vault.proxyProfiles.map((value) => value.id).toSet();
      final identityIds =
          vaultIdentityMaps(vault).map((value) => '${value['id']}').toSet();
      for (final host in previous.hosts.where(
        (value) => !hostIds.contains(value.id),
      )) {
        await _deleteSecret('host.${host.id}.password');
        await _deleteSecret('host.${host.id}.telnetPassword');
        await _deleteSecret('host.${host.id}.proxyPassword');
        await _deleteSecret('host.${host.id}.totpUri');
      }
      for (final identity in vaultIdentityMaps(previous).where(
        (value) => !identityIds.contains('${value['id']}'),
      )) {
        await _deleteSecret('identity.${identity['id']}.password');
      }
      for (final proxy in previous.proxyProfiles.where(
        (value) => !proxyIds.contains(value.id),
      )) {
        await _deleteSecret('proxy.${proxy.id}.password');
      }
      for (final key in previous.keys.where(
        (value) => !keyIds.contains(value.id),
      )) {
        await _deleteSecret('key.${key.id}.private');
        await _deleteSecret('key.${key.id}.passphrase');
      }
    }
    for (final host in vault.hosts) {
      await _writeSecret('host.${host.id}.password', host.password);
      await _writeSecret(
        'host.${host.id}.telnetPassword',
        host.data['telnetPassword']?.toString(),
      );
      final proxy = host.proxyConfig;
      await _writeSecret('host.${host.id}.proxyPassword', proxy?.password);
      await _writeTotpSecret(host);
    }
    for (final identity in vaultIdentityMaps(vault)) {
      await _writeSecret('identity.${identity['id']}.password',
          identity['password']?.toString());
    }
    for (final key in vault.keys) {
      await _writeSecret('key.${key.id}.private', key.privateKey);
      await _writeSecret('key.${key.id}.passphrase', key.passphrase);
    }
    for (final profile in vault.proxyProfiles) {
      final config = profile.config;
      await _writeSecret('proxy.${profile.id}.password', config?.password);
    }
    await _persistSecretIndex();
    final sanitized = vaultWithoutSecrets(vault);
    await _preferences.setString(_vaultKey, jsonEncode(sanitized.toJson()));
    _cachedVault = vault;
    _vaultSecretsLoaded = true;
    _changes.add(VaultChange(
      vault,
      remote ? VaultChangeOrigin.remote : VaultChangeOrigin.local,
    ));
  }

  /// Persists fields that never contain credentials without touching the
  /// platform keychain. This is intentionally limited to controller paths that
  /// only change snippets or other known non-secret metadata.
  Future<void> saveVaultMetadata(VaultData vault) async {
    final previousCache = _cachedVault;
    _cachedVault = vault;
    try {
      final sanitized = vaultWithoutSecrets(vault);
      await _preferences.setString(_vaultKey, jsonEncode(sanitized.toJson()));
      _changes.add(VaultChange(vault, VaultChangeOrigin.local));
    } on Object {
      if (identical(_cachedVault, vault)) _cachedVault = previousCache;
      rethrow;
    }
  }

  /// 同步读一份设置，不解析背景图路径。给第一帧之前就要知道的东西用（应用锁，R46）。
  /// 读不出来就当默认值，和 [loadVaultPreview] 一个路数。
  AppSettings loadSettingsPreview() {
    try {
      final raw = _preferences.getString(_settingsKey);
      if (raw == null) return const AppSettings();
      return AppSettings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return const AppSettings();
    }
  }

  Future<AppSettings> loadSettings() async {
    final raw = _preferences.getString(_settingsKey);
    if (raw == null) return const AppSettings();
    final settings = AppSettings.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
    );
    String resolvedPath;
    try {
      resolvedPath = await _backgroundImageService.resolveStoredPath(
        settings.customBackgroundPath,
      );
    } on Object {
      return settings;
    }
    final resolved = resolvedPath == settings.customBackgroundPath
        ? settings
        : settings.copyWith(customBackgroundPath: resolvedPath);
    var portablePath = settings.customBackgroundPath;
    if (!portablePath.startsWith(BackgroundImageService.managedPathPrefix)) {
      try {
        portablePath = await _backgroundImageService.toStoredPath(resolvedPath);
      } on Object {
        return resolved;
      }
    }
    if (portablePath != settings.customBackgroundPath) {
      await _preferences.setString(
        _settingsKey,
        jsonEncode(
          resolved.copyWith(customBackgroundPath: portablePath).toJson(),
        ),
      );
    }
    return resolved;
  }

  Future<void> saveSettings(AppSettings settings) async {
    var portablePath = settings.customBackgroundPath;
    try {
      portablePath = await _backgroundImageService.toStoredPath(portablePath);
    } on Object {
      // Keep settings writable if the platform storage API is unavailable.
    }
    final persisted = settings.copyWith(customBackgroundPath: portablePath);
    await _preferences.setString(_settingsKey, jsonEncode(persisted.toJson()));
  }

  /// 同步读一份云端备份配置的非凭据部分（已加载过凭据则直接带凭据返回）。
  /// 给云端备份页和设置页首帧用，避免等安全存储解密期间先画出默认的 WebDAV 再闪烁跳到 S3。
  SyncConnection? loadSyncConnectionPreview() {
    if (_syncConnectionLoaded) return _cachedSyncConnection;
    try {
      final raw = _preferences.getString(_syncKey);
      if (raw == null) return null;
      return SyncConnection.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } on Object {
      return null;
    }
  }

  bool hasSavedSecret(String key) =>
      (_savedSecretKeys ??= _loadSecretIndex())?.contains(key) ?? false;

  Future<SyncConnection?> loadSyncConnection() {
    if (_syncConnectionLoaded) return Future.value(_cachedSyncConnection);
    final active = _syncConnectionLoad;
    if (active != null) return active;
    final operation = _loadSyncConnectionWithSecrets();
    _syncConnectionLoad = operation;
    return operation.whenComplete(() {
      if (identical(_syncConnectionLoad, operation)) {
        _syncConnectionLoad = null;
      }
    });
  }

  Future<SyncConnection?> _loadSyncConnectionWithSecrets() async {
    final raw = _preferences.getString(_syncKey);
    if (raw == null) {
      _cachedSyncConnection = null;
      _syncConnectionLoaded = true;
      return null;
    }
    final connection = SyncConnection.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
    );
    final secrets = await Future.wait([
      _secureStorage.read(key: 'sync.provider.secret'),
      _secureStorage.read(key: 'sync.provider.sessionToken'),
    ]);
    final hydrated = connection.copyWith(
      secret: secrets[0],
      sessionToken: secrets[1],
    );
    _cachedSyncConnection = hydrated;
    _syncConnectionLoaded = true;
    return hydrated;
  }

  Future<void> saveSyncConnection(SyncConnection connection) async {
    final active = _syncConnectionLoad;
    if (active != null) await active;
    await _preferences.setString(_syncKey, jsonEncode(connection.toJson()));
    await _writeSecret('sync.provider.secret', connection.secret);
    await _writeSecret(
      'sync.provider.sessionToken',
      connection.sessionToken,
    );
    await _persistSecretIndex();
    _cachedSyncConnection = SyncConnection(
      type: connection.type,
      endpoint: connection.endpoint,
      username: connection.username,
      secret: (connection.secret?.isEmpty ?? true) ? null : connection.secret,
      resourceId: connection.resourceId,
      region: connection.region,
      bucket: connection.bucket,
      accessKeyId: connection.accessKeyId,
      sessionToken: (connection.sessionToken?.isEmpty ?? true)
          ? null
          : connection.sessionToken,
      prefix: connection.prefix,
      forcePathStyle: connection.forcePathStyle,
      allowInsecure: connection.allowInsecure,
    );
    _syncConnectionLoaded = true;
  }

  Future<SyncVersionCheckpoint?> loadSyncVersionCheckpoint() async {
    final raw = _preferences.getString(_syncVersionKey);
    if (raw == null) return null;
    try {
      final checkpoint = SyncVersionCheckpoint.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
      return checkpoint.target.isEmpty ||
              checkpoint.version < 0 ||
              checkpoint.vaultFingerprint.isEmpty
          ? null
          : checkpoint;
    } on Object {
      return null;
    }
  }

  Future<void> saveSyncVersionCheckpoint(
    SyncVersionCheckpoint checkpoint,
  ) =>
      _preferences.setString(
        _syncVersionKey,
        jsonEncode(checkpoint.toJson()),
      );

  Future<void> clearSyncVersionCheckpoint() =>
      _preferences.remove(_syncVersionKey);

  // Contains only an encrypted replica/baseline bundle, never plaintext secrets.
  Future<Map<String, dynamic>?> loadPendingSyncReplica() async {
    final raw = _preferences.getString(_syncReplicaKey);
    return raw == null
        ? null
        : Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<void> savePendingSyncReplica(Map<String, dynamic> value) =>
      _preferences.setString(_syncReplicaKey, jsonEncode(value));

  Future<void> clearPendingSyncReplica() =>
      _preferences.remove(_syncReplicaKey);

  String? readMasterPasswordPreview() =>
      _masterPasswordLoaded ? _cachedMasterPassword : null;

  Future<String?> readMasterPassword() {
    if (_masterPasswordLoaded) return Future.value(_cachedMasterPassword);
    final active = _masterPasswordLoad;
    if (active != null) return active;
    final operation =
        _secureStorage.read(key: _masterPasswordKey).then((value) {
      _cachedMasterPassword = value;
      _masterPasswordLoaded = true;
      return value;
    });
    _masterPasswordLoad = operation;
    return operation.whenComplete(() {
      if (identical(_masterPasswordLoad, operation)) {
        _masterPasswordLoad = null;
      }
    });
  }

  Future<void> saveMasterPassword(String? value) async {
    final active = _masterPasswordLoad;
    if (active != null) await active;
    await _writeSecret(_masterPasswordKey, value);
    await _persistSecretIndex();
    _cachedMasterPassword = (value == null || value.isEmpty) ? null : value;
    _masterPasswordLoaded = true;
  }

  Future<String?> readAiApiKey() => _secureStorage.read(key: _aiApiKey);
  Future<void> saveAiApiKey(String? value) => _writeSecret(_aiApiKey, value);

  Future<String> readOrCreateDeviceId() async {
    final existing = _preferences.getString(_deviceIdKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final created = const Uuid().v4();
    await _preferences.setString(_deviceIdKey, created);
    return created;
  }

  /// 整台主机、私钥或代理配置被删除时用：连同解不开的那条一起删。
  Future<void> _deleteSecret(String key) async {
    await _secureStorage.delete(key: key);
    _unreadableSecrets.remove(key);
    _savedSecretKeys?.remove(key);
  }

  Future<void> _writeSecret(String key, String? value) async {
    if (value == null || value.isEmpty) {
      // 解不开的那条，用户没重新填就别删：可能只是暂时解不开，删了就真没了。
      // 整台主机、整把私钥被删除时，上面按 id 清理的循环会删掉它。
      if (_unreadableSecrets.contains(key)) return;
      await _secureStorage.delete(key: key);
      _savedSecretKeys?.remove(key);
    } else {
      await _secureStorage.write(key: key, value: value);
      _unreadableSecrets.remove(key);
      (_savedSecretKeys ??= <String>{}).add(key);
    }
  }
}
