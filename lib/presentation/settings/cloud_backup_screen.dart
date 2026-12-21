import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:url_launcher/url_launcher.dart';

import '../../application/sync/auto_sync_controller.dart';
import '../../application/app/fork_features.dart';
import '../../application/app/settings_controller.dart';
import '../../application/vault/vault_controller.dart';
import '../../application/vault/vault_import.dart';
import '../../domain/models/settings.dart';
import '../../infrastructure/platform/http_client_provider.dart';
import '../../infrastructure/storage/encrypted_vault_file.dart';
import '../../infrastructure/storage/vault_repository.dart';
import '../../infrastructure/sync/cloud_sync_service.dart';
import '../../infrastructure/sync/github_auth_service.dart';
import '../../infrastructure/sync/sync_safety.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../ui/choice_segments.dart';
import '../ui/form_gap.dart';
import 'github_manual_config.dart';
import '../ui/hint.dart';
import '../ui/secret_content.dart';
import '../vault/vault_import_dialog.dart';

/// 云端备份（R61，所有者 10-31 从设置页搬出来）：填 WebDAV 或 S3，备份、恢复都在这页。
///
/// 没填好就不外连。代码里叫 sync 是因为底下还是那套合并逻辑：备份时先和云端那份合并再传，
/// 恢复是另一条路，只读云端那份，走和文件恢复同一个确认框，不写云端。
class CloudBackupScreen extends ConsumerStatefulWidget {
  const CloudBackupScreen({super.key});

  @override
  ConsumerState<CloudBackupScreen> createState() => _CloudBackupScreenState();
}

class _CloudBackupScreenState extends ConsumerState<CloudBackupScreen> {
  final endpoint = TextEditingController();
  final username = TextEditingController();
  final providerSecret = TextEditingController();
  final resourceId = TextEditingController();
  final s3Region = TextEditingController(text: 'us-east-1');
  final s3Bucket = TextEditingController();
  final s3AccessKeyId = TextEditingController();
  final s3SessionToken = TextEditingController();
  final s3Prefix = TextEditingController();
  final masterPassword = TextEditingController();
  var provider = SyncProviderType.webdav;
  var s3ForcePathStyle = true;
  var s3AllowInsecure = false;
  var autoSyncEnabled = false;
  var _savingAutoSync = false;
  var _busy = false;
  var _checkingSyncVersions = false;
  var _loaded = false;
  var _leaving = false;
  var _hasSavedProviderSecret = false;
  var _hasSavedMasterPassword = false;
  List<Object?> _previewForm = const [];
  List<Object?> _savedForm = const [];
  String? _githubUser;
  CloudSyncVersions? _syncVersions;
  Object? _syncVersionsError;

  bool get _hasProviderSecret =>
      providerSecret.text.isNotEmpty || (!_loaded && _hasSavedProviderSecret);

  bool get _loadingSyncVersions =>
      _checkingSyncVersions ||
      (!_loaded && _hasSavedProviderSecret && _hasSavedMasterPassword);

  @override
  void initState() {
    super.initState();
    _applyPreview();
    unawaited(_load());
  }

  @override
  void dispose() {
    endpoint.dispose();
    username.dispose();
    providerSecret.dispose();
    resourceId.dispose();
    s3Region.dispose();
    s3Bucket.dispose();
    s3AccessKeyId.dispose();
    s3SessionToken.dispose();
    s3Prefix.dispose();
    masterPassword.dispose();
    super.dispose();
  }

  /// 首帧同步填入已存的存储类型（WebDAV / S3 / GitHub）与非凭据字段：
  /// 避免在安全存储异步解密那几十毫秒里先画出默认的 WebDAV 再跳回 S3。
  void _applyPreview() {
    final repository = ref.read(vaultRepositoryProvider);
    final sync = repository.loadSyncConnectionPreview();
    final settings = repository.loadSettingsPreview();
    final password = repository.readMasterPasswordPreview() ?? '';
    final features = ref.read(forkFeaturesProvider);
    _hasSavedProviderSecret = sync?.secret?.isNotEmpty == true ||
        repository.hasSavedSecret('sync.provider.secret');
    _hasSavedMasterPassword = password.isNotEmpty ||
        repository.hasSavedSecret('shun.sync.masterPassword');
    _applySnapshot(
      sync: sync,
      settings: settings,
      password: password,
      features: features,
    );
    _previewForm = _formValues();
  }

  SyncProviderType _resolvedProvider(
    SyncConnection? sync,
    ForkFeatures features,
  ) {
    final github = sync?.type == SyncProviderType.githubGist;
    // 存着 GitHub 配置但这个版本没有那一项：选中一个不存在的分段会触发断言。
    return github && !features.githubSync
        ? SyncProviderType.webdav
        : sync?.type ?? SyncProviderType.webdav;
  }

  List<Object?> _snapshotValues(
    SyncConnection? sync,
    String password,
    ForkFeatures features,
  ) =>
      [
        _resolvedProvider(sync, features),
        sync?.endpoint ?? '',
        sync?.username ?? '',
        sync?.secret ?? '',
        sync?.resourceId ?? '',
        sync?.region?.isNotEmpty == true ? sync!.region! : 'us-east-1',
        sync?.bucket ?? '',
        sync?.accessKeyId ?? '',
        sync?.sessionToken ?? '',
        sync?.prefix ?? '',
        sync?.forcePathStyle ?? true,
        sync?.allowInsecure ?? false,
        password,
      ];

  void _applySnapshot({
    required SyncConnection? sync,
    required AppSettings settings,
    required String password,
    required ForkFeatures features,
  }) {
    final github = sync?.type == SyncProviderType.githubGist;
    endpoint.text = sync?.endpoint ?? '';
    username.text = sync?.username ?? '';
    providerSecret.text = sync?.secret ?? '';
    resourceId.text = sync?.resourceId ?? '';
    s3Region.text =
        sync?.region?.isNotEmpty == true ? sync!.region! : 'us-east-1';
    s3Bucket.text = sync?.bucket ?? '';
    s3AccessKeyId.text = sync?.accessKeyId ?? '';
    s3SessionToken.text = sync?.sessionToken ?? '';
    s3Prefix.text = sync?.prefix ?? '';
    s3ForcePathStyle = sync?.forcePathStyle ?? true;
    s3AllowInsecure = sync?.allowInsecure ?? false;
    masterPassword.text = password;
    autoSyncEnabled = settings.autoSyncEnabled;
    _githubUser = github ? sync?.username : null;
    provider = _resolvedProvider(sync, features);
  }

  Future<void> _load() async {
    final repository = ref.read(vaultRepositoryProvider);
    final sync = await repository.loadSyncConnection();
    final settings = await repository.loadSettings();
    final password = await repository.readMasterPassword() ?? '';
    if (!mounted) return;
    final features = ref.read(forkFeaturesProvider);
    final github = sync?.type == SyncProviderType.githubGist;
    final untouched = listEquals(_formValues(), _previewForm);
    setState(() {
      if (untouched) {
        _applySnapshot(
          sync: sync,
          settings: settings,
          password: password,
          features: features,
        );
      } else {
        if (providerSecret.text.isEmpty) {
          providerSecret.text = sync?.secret ?? '';
        }
        if (s3SessionToken.text.isEmpty) {
          s3SessionToken.text = sync?.sessionToken ?? '';
        }
        if (masterPassword.text.isEmpty) {
          masterPassword.text = password;
        }
      }
      _savedForm = _snapshotValues(sync, password, features);
      _loaded = true;
    });
    if (untouched &&
        ((github && features.githubSync) ||
            sync?.type == SyncProviderType.s3) &&
        sync?.secret?.isNotEmpty == true &&
        password.isNotEmpty) {
      unawaited(_refreshSyncVersions());
    }
  }

  @override
  Widget build(BuildContext context) {
    final autoSyncState = ref.watch(autoSyncControllerProvider);
    final features = ref.watch(forkFeaturesProvider);
    final status = _autoSyncStatus(autoSyncState);
    // 整页防截屏（R44）：有 WebDAV/S3/GitHub 的口令和主密码。
    return SecretContent(
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(_leave());
        },
        child: ShunSubPage(
          title: const LText('云端备份'),
          actions: const [
            HintButton(
              title: '云端备份',
              message: '填好才会外连。密码和私钥加密后才传上去，靠主密码保护，忘了就解不开。备份时会先和云端那份合并。',
            ),
          ],
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            children: [
              ChoiceSegments<SyncProviderType>(
                key: const ValueKey('cloud-provider'),
                segments: [
                  const ChoiceSegment(SyncProviderType.webdav, 'WebDAV'),
                  if (features.githubSync)
                    const ChoiceSegment(SyncProviderType.githubGist, 'GitHub'),
                  const ChoiceSegment(SyncProviderType.s3, 'S3'),
                ],
                selected: provider,
                onTap: (value) {
                  if (value == provider) return;
                  setState(() {
                    provider = value;
                    _syncVersions = null;
                    _syncVersionsError = null;
                  });
                },
              ),
              const FormGap(),
              if (provider == SyncProviderType.webdav) ...[
                _BackupFields(children: [
                  ShunTextField(
                    controller: endpoint,
                    keyboardType: TextInputType.url,
                    label: 'WebDAV 地址',
                    hintText: 'https://dav.example.com/shun',
                  ),
                  const FormGap(),
                  ShunTextField(
                    controller: username,
                    label: '用户名',
                  ),
                  const FormGap(),
                  ShunSecretField(
                    key: const ValueKey('cloud-webdav-password'),
                    controller: providerSecret,
                    label: '密码 / 应用密码',
                  ),
                ]),
              ] else if (provider == SyncProviderType.s3) ...[
                _BackupFields(children: [
                  ShunTextField(
                    controller: endpoint,
                    keyboardType: TextInputType.url,
                    label: 'S3 Endpoint',
                    hintText: 'https://s3.example.com',
                  ),
                  const FormGap(),
                  Row(
                    children: [
                      Expanded(
                        child: ShunTextField(
                          controller: s3Region,
                          label: 'Region',
                          hintText: 'us-east-1',
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ShunTextField(
                          controller: s3Bucket,
                          label: 'Bucket',
                        ),
                      ),
                    ],
                  ),
                  const FormGap(),
                  ShunTextField(
                    controller: s3AccessKeyId,
                    label: 'Access Key ID',
                  ),
                  const FormGap(),
                  ShunSecretField(
                    key: const ValueKey('cloud-s3-secret'),
                    controller: providerSecret,
                    label: 'Secret Access Key',
                    onChanged: (_) => setState(() {}),
                  ),
                  const FormGap(),
                  ShunSecretField(
                    key: const ValueKey('cloud-s3-session-token'),
                    controller: s3SessionToken,
                    label: 'Session Token（可选）',
                  ),
                  const FormGap(),
                  ShunTextField(
                    controller: s3Prefix,
                    label: '对象前缀（可选）',
                    hintText: 'shun',
                  ),
                ]),
                ShunSection(
                  children: [
                    ShunSwitchRow(
                      key: const ValueKey('cloud-s3-path-style'),
                      title: '使用路径式访问',
                      hint: 'MinIO 这类自建 S3 要开着。默认开。',
                      value: s3ForcePathStyle,
                      onChanged: (value) =>
                          setState(() => s3ForcePathStyle = value),
                    ),
                    ShunSwitchRow(
                      key: const ValueKey('cloud-s3-insecure'),
                      title: '允许不安全连接',
                      hint: '只给 HTTP 或自签名 HTTPS 的服务用。开着时任何证书都接受，被中间人截走也发现不了。',
                      value: s3AllowInsecure,
                      onChanged: (value) =>
                          setState(() => s3AllowInsecure = value),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: ShunButton(
                    key: const ValueKey('cloud-s3-test'),
                    kind: ShunButtonKind.tonal,
                    icon: Icons.wifi_tethering_outlined,
                    label: '测试 S3 连接',
                    onPressed: _busy ? null : _testS3Connection,
                  ),
                ),
                _syncVersionsCard(),
              ] else ...[
                ShunSection(
                  children: [
                    ShunListRow(
                      key: const ValueKey('cloud-github-status'),
                      leading: Icon(
                        !_hasProviderSecret ? Icons.login : Icons.check,
                        size: 22,
                      ),
                      title: !_hasProviderSecret ? '尚未登录 GitHub' : '已连接 GitHub',
                      subtitle: _githubUser == null
                          ? '登录后自动查找或创建 Gist'
                          : '@$_githubUser · 自动同步私有 Gist',
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: !_hasProviderSecret
                      ? ShunButton(
                          key: const ValueKey('cloud-github-login'),
                          icon: Icons.login,
                          label: '登录 GitHub',
                          onPressed: _busy ? null : _connectGitHub,
                        )
                      : ShunButton(
                          key: const ValueKey('cloud-github-logout'),
                          kind: ShunButtonKind.tonal,
                          icon: Icons.logout,
                          label: '退出 GitHub',
                          onPressed: _busy ? null : _logoutGitHub,
                        ),
                ),
                _syncVersionsCard(),
                ShunSection(children: [
                  ShunSectionItem(
                    padding: EdgeInsets.zero,
                    child: GitHubManualConfig(
                        resourceId: resourceId,
                        secret: providerSecret,
                        onSecretChanged: (_) => setState(() {})),
                  )
                ]),
              ],
              ShunSection(
                children: [
                  _BackupFields(children: [
                    ShunSecretField(
                      key: const ValueKey('cloud-master-password'),
                      controller: masterPassword,
                      label: '主密码',
                    ),
                  ]),
                  ShunSwitchRow(
                    key: const ValueKey('cloud-auto-sync'),
                    leading: autoSyncState.syncing
                        ? const SizedBox.square(
                            dimension: 22,
                            child: CircularProgressIndicator(strokeWidth: 2.5),
                          )
                        : const Icon(Icons.sync_outlined),
                    title: '自动备份',
                    hint: '数据变了约 10 秒后备份，启动、回到前台和每 5 分钟也查一次云端。',
                    subtitle: status,
                    value: autoSyncEnabled,
                    onChanged: _busy || _savingAutoSync ? null : _setAutoSync,
                  ),
                ],
              ),
              const SizedBox(height: 20),
              ShunButton(
                key: const ValueKey('cloud-sync-now'),
                icon: Icons.cloud_upload_outlined,
                label: '立即备份',
                onPressed: _busy ? null : _sync,
              ),
              const SizedBox(height: 10),
              ShunButton(
                key: const ValueKey('cloud-restore'),
                kind: ShunButtonKind.tonal,
                icon: Icons.cloud_download_outlined,
                label: '从云端恢复',
                onPressed: _busy ? null : _restore,
              ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(),
                ),
            ],
          ),
        ),
      ),
    );
  }

  List<Object?> _formValues() => [
        provider,
        endpoint.text,
        username.text,
        providerSecret.text,
        resourceId.text,
        s3Region.text,
        s3Bucket.text,
        s3AccessKeyId.text,
        s3SessionToken.text,
        s3Prefix.text,
        s3ForcePathStyle,
        s3AllowInsecure,
        masterPassword.text,
      ];

  /// 先存完再关页面，设置页回来时读到的才是新的。连按两次返回只算一次，不然会把首页也关掉。
  /// 还没读完配置不存：不然打开马上返回，会拿空表单把配置盖掉。
  Future<void> _leave() async {
    if (_leaving) return;
    _leaving = true;
    try {
      if (_loaded && !listEquals(_formValues(), _savedForm)) await _saveEdits();
    } on Object catch (error) {
      _message('$error');
    }
    if (mounted) Navigator.of(context).pop();
  }

  /// 这页一关输入框就没了：填了没点按钮也存下来，不然返回一次就白填。
  ///
  /// 存着一份配置时，只是切到另一个分段再返回不算要换：两边共用地址和密码框，存了的话
  /// 原来的用户名、bucket 就没了，开着自动备份时还会连错地方。要换就点按钮。
  /// 主密码不到 12 位不存：开着自动备份时，存了下一轮就拿它加密上传。
  Future<void> _saveEdits() async {
    final hadConfig = _savedForm[1] != '' || _savedForm[3] != '';
    if (hadConfig && _savedForm.first != provider) {
      _message('存储方式没换，点「立即备份」才算');
      return;
    }
    final password = masterPassword.text;
    final savePassword = password.isEmpty ||
        password.length >= EncryptedVaultFile.minPassphraseLength;
    await _saveSync(savePassword: savePassword);
    if (!savePassword) _message('主密码不到 12 位，没有保存');
  }

  Future<void> _saveSync({bool savePassword = true}) async {
    final connection = SyncConnection(
      type: provider,
      endpoint: endpoint.text.trim(),
      // GitHub 用户名仅用于展示，不参与 API 认证。
      username: provider == SyncProviderType.githubGist
          ? _githubUser
          : provider == SyncProviderType.webdav
              ? username.text.trim()
              : null,
      secret: providerSecret.text,
      resourceId: provider == SyncProviderType.githubGist
          ? resourceId.text.trim()
          : null,
      region: provider == SyncProviderType.s3 ? s3Region.text.trim() : null,
      bucket: provider == SyncProviderType.s3 ? s3Bucket.text.trim() : null,
      accessKeyId:
          provider == SyncProviderType.s3 ? s3AccessKeyId.text.trim() : null,
      sessionToken:
          provider == SyncProviderType.s3 ? s3SessionToken.text.trim() : null,
      prefix: provider == SyncProviderType.s3 ? s3Prefix.text.trim() : null,
      forcePathStyle: s3ForcePathStyle,
      allowInsecure: s3AllowInsecure,
    );
    final repository = ref.read(vaultRepositoryProvider);
    await repository.saveSyncConnection(connection);
    if (savePassword) await repository.saveMasterPassword(masterPassword.text);
    _savedForm = _formValues();
  }

  /// 只写状态：做什么、什么时候做写在 ⓘ 里。关着和没备份过就不写。
  String? _autoSyncStatus(AutoSyncState syncState) {
    if (!syncState.enabled) return null;
    if (syncState.syncing) return '正在备份…';
    if (syncState.lastError != null) {
      if (ShunLocalizations.isEnglish) {
        return 'Last backup failed, will retry: ${syncState.lastError}';
      }
      return '上次失败，会自动重试：${syncState.lastError}';
    }
    final syncedAt = syncState.lastSyncedAt;
    if (syncedAt == null) return null;
    final local = syncedAt.toLocal();
    final hour = local.hour.toString().padLeft(2, '0');
    final minute = local.minute.toString().padLeft(2, '0');
    if (ShunLocalizations.isEnglish) return 'Last backup $hour:$minute';
    return '最近备份 $hour:$minute';
  }

  /// 云端那份文件泄露后能被离线猜口令，和加密备份一个道理。没到 12 位就不往外传。
  bool _masterPasswordStrongEnough() {
    if (masterPassword.text.length >= EncryptedVaultFile.minPassphraseLength) {
      return true;
    }
    _message('主密码至少 12 位');
    return false;
  }

  Future<void> _setAutoSync(bool enabled) async {
    if (enabled && !_masterPasswordStrongEnough()) return;
    setState(() => _savingAutoSync = true);
    try {
      if (enabled) await _saveSync();
      final repository = ref.read(vaultRepositoryProvider);
      final current = await repository.loadSettings();
      await ref.read(settingsControllerProvider.notifier).update(
            current.copyWith(autoSyncEnabled: enabled),
          );
      if (mounted) setState(() => autoSyncEnabled = enabled);
      _message(enabled ? '自动备份已开启' : '自动备份已关闭');
    } on Object catch (error) {
      _message('$error');
    } finally {
      if (mounted) setState(() => _savingAutoSync = false);
    }
  }

  Future<void> _refreshSyncVersions({
    bool saveConfiguration = false,
  }) async {
    if ((provider != SyncProviderType.githubGist &&
            provider != SyncProviderType.s3) ||
        providerSecret.text.isEmpty) {
      return;
    }
    if (mounted) {
      setState(() {
        _checkingSyncVersions = true;
        _syncVersionsError = null;
      });
    }
    try {
      if (saveConfiguration) await _saveSync();
      final repository = ref.read(vaultRepositoryProvider);
      final service = CloudSyncService(
        repository,
        client: ref.read(httpClientProvider),
      );
      final vault = await ref.read(vaultControllerProvider.notifier).ready();
      final versions = await service.inspectVersions(vault);
      final updatedConnection = await repository.loadSyncConnection();
      if (mounted) {
        setState(() {
          _syncVersions = versions;
          resourceId.text = updatedConnection?.resourceId ?? resourceId.text;
        });
      }
    } on Object catch (error) {
      if (mounted) setState(() => _syncVersionsError = error);
    } finally {
      if (mounted) setState(() => _checkingSyncVersions = false);
    }
  }

  Future<void> _testS3Connection() async {
    setState(() => _busy = true);
    try {
      await _saveSync();
      final repository = ref.read(vaultRepositoryProvider);
      final connection = await repository.loadSyncConnection();
      if (connection == null) throw StateError('S3 配置未保存');
      final service = CloudSyncService(
        repository,
        client: ref.read(httpClientProvider),
      );
      await service.testS3Connection(connection);
      _message('S3 连接成功');
      await _refreshSyncVersions();
    } catch (error) {
      _message('$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connectGitHub() async {
    setState(() => _busy = true);
    try {
      final auth = GitHubAuthService(client: ref.read(httpClientProvider));
      final authorization = await auth.start();
      if (!mounted) return;
      final token = await showShunDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _GitHubDeviceFlowDialog(
          authorization: authorization,
          auth: auth,
        ),
      );
      if (token == null || !mounted) return;
      providerSecret.text = token;
      resourceId.clear();
      await _saveSync();
      try {
        final user = await auth.currentUser(token);
        _githubUser = user['login']?.toString();
      } on GitHubAuthNetworkException {
        _githubUser = null;
      }
      await _saveSync();
      if (mounted) setState(() {});
      await _refreshSyncVersions();
      _message('GitHub 登录成功，将自动查找 Gist');
    } catch (error) {
      _message('$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _logoutGitHub() async {
    providerSecret.clear();
    resourceId.clear();
    _githubUser = null;
    await _saveSync();
    if (mounted) {
      setState(() {
        _syncVersions = null;
        _syncVersionsError = null;
      });
    }
    _message('已退出 GitHub');
  }

  Future<void> _sync({bool confirmShrink = false}) async {
    if (!_masterPasswordStrongEnough()) return;
    setState(() => _busy = true);
    try {
      await _saveSync();
      final result = await ref
          .read(autoSyncControllerProvider.notifier)
          .synchronizeNow(confirmShrink: confirmShrink);
      _syncVersions = result.versions;
      final updatedConnection =
          await ref.read(vaultRepositoryProvider).loadSyncConnection();
      resourceId.text = updatedConnection?.resourceId ?? resourceId.text;
      if (mounted) setState(() {});
      _message(result.message);
    } on SyncShrinkException catch (error) {
      if (!mounted) return;
      final confirmed = await showShunDialog<bool>(
        context: context,
        builder: (context) => ShunAlertDialog(
          destructive: true,
          title: '确认大量删除',
          content: Text('$error\n\n仅当你确认这些删除是本人操作时才继续。'),
          actions: [
            ShunButton(
                kind: ShunButtonKind.text,
                onPressed: () => Navigator.pop(context, false),
                label: '取消'),
            ShunButton(
                kind: ShunButtonKind.text,
                onPressed: () => Navigator.pop(context, true),
                label: '确认删除并备份'),
          ],
        ),
      );
      if (confirmed == true && mounted) await _sync(confirmShrink: true);
    } catch (error) {
      _message('$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _syncVersionsCard() {
    final colors = Theme.of(context).colorScheme;
    final versions = _syncVersions;
    // 本地 / 云端版本：一块分组卡片，和设置页同样的底色和圆角。
    return ShunSection(
      children: [
        ShunSectionItem(
          key: const ValueKey('cloud-sync-versions'),
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: _syncVersionMetric(
                      icon: Icons.smartphone_outlined,
                      label: '本地版本',
                      version: versions?.localVersion,
                      pending: versions?.hasLocalChanges == true,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _syncVersionMetric(
                      icon: Icons.cloud_outlined,
                      label: '云端版本',
                      version: versions?.cloudVersion,
                    ),
                  ),
                  if (_loadingSyncVersions)
                    const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2))
                  else
                    ShunBarButton(
                      tooltip: localized('刷新版本'),
                      onPressed: _busy ||
                              !_loaded ||
                              _checkingSyncVersions ||
                              providerSecret.text.isEmpty
                          ? null
                          : () => _refreshSyncVersions(saveConfiguration: true),
                      icon: Icons.refresh,
                    ),
                ],
              ),
              const SizedBox(height: 8),
              LText(
                _syncVersionStatus(),
                style: TextStyle(
                  color: _syncVersionsError == null
                      ? colors.onSurfaceVariant
                      : colors.error,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _syncVersionMetric({
    required IconData icon,
    required String label,
    required int? version,
    bool pending = false,
  }) =>
      Row(
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LText(label, style: const TextStyle(fontSize: 12)),
                Wrap(
                  spacing: 5,
                  runSpacing: 2,
                  children: [
                    ShunPill(version == null ? '—' : 'v$version'),
                    if (pending)
                      const LText('待备份', style: TextStyle(fontSize: 11)),
                  ],
                ),
              ],
            ),
          ),
        ],
      );

  String _syncVersionStatus() {
    if (!_hasProviderSecret) {
      return provider == SyncProviderType.s3
          ? '填写 S3 凭据后查看版本'
          : '登录 GitHub 后查看版本';
    }
    if (_loadingSyncVersions) return '正在读取本地与云端版本…';
    if (_syncVersionsError != null) {
      return '版本信息读取失败：$_syncVersionsError';
    }
    final versions = _syncVersions;
    if (versions == null) return '点按刷新确认版本';
    final base = versions.baseVersion;
    if (base == null) {
      if (versions.cloudVersion > 0 && versions.hasLocalChanges) {
        return '本地与云端尚无共同版本，请立即备份';
      }
      if (versions.cloudVersion > 0) return '云端已有版本，建议立即备份';
      if (versions.hasLocalChanges) return '本地数据等待备份';
      return '尚未备份过';
    }
    final cloudChanged = versions.cloudVersion != base;
    if (cloudChanged && versions.hasLocalChanges) {
      return '本地和云端均有更新，请立即备份';
    }
    if (versions.hasLocalChanges) return '本地有待备份的更改';
    if (versions.cloudVersion > base) return '云端有新版本，建议立即备份';
    if (versions.cloudVersion < base) {
      return '云端版本与上次记录不一致，请立即备份';
    }
    return '本地与云端版本一致';
  }

  /// 只读云端那份，不合并、不写云端；写不写本机由确认框决定，和从文件恢复同一个框。
  Future<void> _restore() async {
    if (!_masterPasswordStrongEnough()) return;
    setState(() => _busy = true);
    try {
      await _saveSync();
      final service = CloudSyncService(
        ref.read(vaultRepositoryProvider),
        client: ref.read(httpClientProvider),
        githubEnabled: ref.read(forkFeaturesProvider).githubSync,
      );
      final imported = await service.downloadBackup();
      final controller = ref.read(vaultControllerProvider.notifier);
      final shown = planVaultImport(imported, await controller.ready());
      if (!mounted) return;
      final mode = await confirmVaultImport(context, shown);
      if (mode == null) return;
      final plan = await controller.importVault(shown, mode);
      _message(vaultImportSummary(plan, mode));
    } on FormatException catch (error) {
      _message(error.message);
    } on Object catch (error) {
      _message('$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _message(String value) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: LText(value)));
    }
  }
}

class _BackupFields extends StatelessWidget {
  const _BackupFields({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final item = ShunSectionItem(
        child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children));
    // 单独一块时没有分组给它首尾位置，要自己包一层才有圆角。
    if (prism.ItemPositionProvider.of(context) != null) return item;
    return prism.generateGroup([item]);
  }
}

class _GitHubDeviceFlowDialog extends StatefulWidget {
  const _GitHubDeviceFlowDialog({
    required this.authorization,
    required this.auth,
  });

  final GitHubDeviceAuthorization authorization;
  final GitHubAuthService auth;

  @override
  State<_GitHubDeviceFlowDialog> createState() =>
      _GitHubDeviceFlowDialogState();
}

class _GitHubDeviceFlowDialogState extends State<_GitHubDeviceFlowDialog> {
  Object? error;
  GitHubAuthPollState state = GitHubAuthPollState.waitingForAuthorization;
  bool cancelled = false;

  @override
  void initState() {
    super.initState();
    unawaited(Clipboard.setData(
      ClipboardData(text: widget.authorization.userCode),
    ));
    unawaited(_openGitHub());
    unawaited(_poll());
  }

  @override
  void dispose() {
    cancelled = true;
    super.dispose();
  }

  Future<void> _poll() async {
    try {
      final token = await widget.auth.poll(
        widget.authorization,
        isCancelled: () => cancelled,
        onStateChanged: (value) {
          if (mounted) setState(() => state = value);
        },
      );
      if (mounted) Navigator.pop(context, token);
    } on GitHubAuthCancelledException {
      // Closing the dialog intentionally stops the pending device flow.
    } on Object catch (value) {
      if (mounted) setState(() => error = value);
    }
  }

  Future<void> _openGitHub() => launchUrl(
        widget.authorization.verificationUri,
        mode: LaunchMode.externalApplication,
      );

  @override
  Widget build(BuildContext context) => ShunAlertDialog(
        title: '登录 GitHub',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const LText('验证码已复制。请在浏览器中登录 GitHub 并确认授权。'),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
              decoration: ShapeDecoration(
                color: prism.SurfaceLevel.floatingOf(
                        prism.Theme.of(context).colorScheme)
                    .next
                    .colorOf(prism.Theme.of(context).colorScheme),
                shape: prism.AppShape.md,
              ),
              child: LSelectableText(
                widget.authorization.userCode,
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      letterSpacing: 3,
                      fontWeight: FontWeight.bold,
                    ),
              ),
            ),
            const SizedBox(height: 16),
            if (error == null) ...[
              const LinearProgressIndicator(),
              const SizedBox(height: 8),
              LText(
                state == GitHubAuthPollState.retryingNetwork
                    ? '网络连接发生变化，正在自动重试…'
                    : '正在等待 GitHub 授权…',
                textAlign: TextAlign.center,
              ),
            ] else
              LText(
                '$error',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
        actions: [
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context),
            label: '取消',
          ),
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: _openGitHub,
            icon: Icons.open_in_browser,
            label: '打开 GitHub',
          ),
        ],
      );
}
