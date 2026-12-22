import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../application/vault/vault_controller.dart';
import '../../domain/models/host.dart';
import '../../domain/vault/security_key.dart';
import '../../domain/vault/ssh_key_type.dart';
import '../../infrastructure/ssh/ssh_identity.dart';
import '../../infrastructure/storage/picked_files.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../ui/form_gap.dart';
import '../ui/no_intrinsics.dart';
import '../ui/secret_content.dart';

Future<SshKeyProfile?> importSshKey(BuildContext context, WidgetRef ref,
    {bool paste = false}) async {
  final file = paste ? null : await _pickKey(context);
  if (!context.mounted || !paste && file == null) return null;
  final key = await showShunDialog<SshKeyProfile>(
      context: context, builder: (_) => _KeyImportDialog(file: file));
  if (key == null || !context.mounted) return null;
  try {
    await ref.read(vaultControllerProvider.notifier).addSshKey(key);
    return key;
  } on Object {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: LText('私钥保存失败，请重试')));
    }
    return null;
  }
}

Future<(String, String)?> _pickKey(BuildContext context) async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.any,
    withData: true,
  );
  if (result == null) return null;
  final file = result.files.single;
  final List<int> bytes;
  try {
    bytes = file.bytes ?? await File(file.path!).readAsBytes();
  } finally {
    // 选择器在 App 缓存里复制了一份私钥明文，读完就删；用户后面取消导入也不留。
    await discardPickedCopy(file);
  }
  final privateKey = utf8.decode(bytes);
  if (!privateKey.contains('PRIVATE KEY')) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: LText('所选文件不是受支持的私钥')));
    }
    return null;
  }
  return (file.name, privateKey);
}

// 口令解密和自验可能耗时；失败时只传已脱敏的错误，不带解析器的原文。
String? _validatePastedKey(SshKeyProfile key) {
  try {
    parseSshKeyPairs(key);
    return null;
  } on SshIdentityException catch (error) {
    return error.message;
  }
}

class _KeyImportDialog extends StatefulWidget {
  const _KeyImportDialog({required this.file});
  final (String, String)? file;
  @override
  State<_KeyImportDialog> createState() => _KeyImportDialogState();
}

class _KeyImportDialogState extends State<_KeyImportDialog> {
  late final label = TextEditingController(text: widget.file?.$1);
  final contents = TextEditingController();
  final passphrase = TextEditingController();
  bool busy = false;
  bool readingClipboard = false;
  String? error;

  @override
  void dispose() {
    label.dispose();
    contents.dispose();
    passphrase.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    if (busy || readingClipboard) return;
    final before = contents.text;
    setState(() => readingClipboard = true);
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      // 系统可能先弹授权框：晚到的结果不能覆盖这期间手填的私钥。
      if (!mounted ||
          ModalRoute.of(context)?.isCurrent != true ||
          contents.text != before) {
        return;
      }
      final text = data?.text;
      if (text == null || text.trim().isEmpty) {
        error = '剪贴板没有文本';
        return;
      }
      contents.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      error = null;
    } on PlatformException {
      error = '无法读取剪贴板，请手动粘贴';
    } finally {
      if (mounted) setState(() => readingClipboard = false);
    }
  }

  Future<void> _confirm() async {
    if (busy || readingClipboard) return;
    final privateKey =
        widget.file?.$2 ?? contents.text.trim().replaceAll('\r\n', '\n');
    if (label.text.trim().isEmpty) {
      setState(() => error = '请填写名称');
      return;
    }
    if (!privateKey.contains('PRIVATE KEY')) {
      setState(() => error = '请粘贴完整私钥');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final type = sshKeyTypeOf(privateKey);
      final draft = SshKeyProfile({
        'id': const Uuid().v4(),
        'label': label.text.trim(),
        if (type != null) 'type': type,
        'privateKey': privateKey,
        'passphrase': passphrase.text,
        'savePassphrase': true,
        'source': 'imported',
        'category': 'key',
        'created': DateTime.now().millisecondsSinceEpoch,
      });
      // 原来的文件入口也用于硬件安全密钥的存根；它不含可供自签的私钥。
      final issue =
          widget.file == null ? await compute(_validatePastedKey, draft) : null;
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (issue != null) {
        setState(() {
          error = issue;
          busy = false;
        });
        return;
      }
      final publicKey = SecurityKeyStub.publicKeyLineOf(privateKey) ??
          publicKeyLineOfSshKey(draft);
      final key = publicKey == null
          ? draft
          : SshKeyProfile({...draft.data, 'publicKey': publicKey});
      Navigator.pop(context, key);
    } on Object {
      if (mounted) {
        setState(() {
          error = '私钥无法解析：格式不对，或者口令不对';
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => SecretContent(
          child: ShunAlertDialog(
        hasFields: true,
        title: widget.file == null ? '粘贴私钥内容' : '导入 SSH 私钥',
        content: NoIntrinsics(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
          ShunTextField(
              key: const ValueKey('ssh-key-import-label'),
              enabled: !busy,
              controller: label,
              label: '名称'),
          const FormGap(),
          if (widget.file == null) ...[
            ShunTextField(
                key: const ValueKey('ssh-key-import-content'),
                controller: contents,
                enabled: !busy,
                enableSuggestions: false,
                autocorrect: false,
                keyboardType: TextInputType.multiline,
                minLines: 4,
                maxLines: 8,
                smartDashesType: SmartDashesType.disabled,
                smartQuotesType: SmartQuotesType.disabled,
                style: const TextStyle(fontFamily: 'monospace'),
                label: '私钥内容'),
            Align(
              alignment: Alignment.centerLeft,
              child: ShunButton(
                key: const ValueKey('key-import-clipboard'),
                kind: ShunButtonKind.text,
                icon: Icons.content_paste,
                label: '从剪贴板粘贴',
                busy: readingClipboard,
                onPressed: busy ? null : _paste,
              ),
            ),
            const FormGap(),
          ],
          KeyedSubtree(
              key: const ValueKey('ssh-key-import-passphrase'),
              child: ShunSecretField(
                  key: const ValueKey('key-import-passphrase'),
                  enabled: !busy,
                  controller: passphrase,
                  label: '口令（可选）')),
          if (error != null)
            Semantics(
                liveRegion: true,
                child: LText(error!,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error))),
        ])),
        actions: [
          ShunButton(
              key: const ValueKey('ssh-key-import-cancel'),
              kind: ShunButtonKind.text,
              onPressed: () => Navigator.pop(context),
              label: '取消'),
          ShunButton(
              key: const ValueKey('ssh-key-import-confirm'),
              busy: busy,
              onPressed: readingClipboard ? null : _confirm,
              label: '导入'),
        ],
      ));
}

/// 在手机上直接生成 Ed25519 SSH 密钥对，存进安全存储后立即弹出公钥供一键复制。
Future<SshKeyProfile?> generateSshKey(
  BuildContext context,
  WidgetRef ref,
) async {
  final key = await showShunDialog<SshKeyProfile>(
    context: context,
    builder: (_) => const _KeyGenerateDialog(),
  );
  if (key == null || !context.mounted) return null;
  try {
    await ref.read(vaultControllerProvider.notifier).addSshKey(key);
  } on Object {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: LText('私钥保存失败，请重试')));
    }
    return null;
  }
  final line = publicKeyLineOfSshKey(key);
  if (line != null && context.mounted) {
    await _showGeneratedPublicKey(context, line);
  }
  return key;
}

Future<void> _showGeneratedPublicKey(BuildContext context, String line) =>
    showShunDialog<void>(
      context: context,
      builder: (context) => ShunAlertDialog(
        title: '公钥',
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LText('把这一行加到服务器的 ~/.ssh/authorized_keys'),
            const SizedBox(height: 8),
            ShunSectionItem(
              child: SelectableText(
                line,
                key: const ValueKey('security-key-public-key'),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(fontFamily: 'monospace'),
              ),
            ),
          ],
        ),
        actions: [
          ShunButton(
            key: const ValueKey('security-key-close-public-key'),
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context),
            label: '关闭',
          ),
          ShunButton(
            key: const ValueKey('security-key-copy-public-key'),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: line));
              if (context.mounted) Navigator.pop(context);
            },
            label: '复制',
          ),
        ],
      ),
    );

class _KeyGenerateDialog extends StatefulWidget {
  const _KeyGenerateDialog();

  @override
  State<_KeyGenerateDialog> createState() => _KeyGenerateDialogState();
}

class _KeyGenerateDialogState extends State<_KeyGenerateDialog> {
  final label = TextEditingController();
  final passphrase = TextEditingController();
  bool busy = false;
  String? error;

  @override
  void dispose() {
    label.dispose();
    passphrase.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    if (busy) return;
    final cleanLabel = label.text.trim();
    if (cleanLabel.isEmpty) {
      setState(() => error = '请填写名称');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final secret = passphrase.text;
      final material = await createEd25519KeyMaterial(comment: cleanLabel);
      final args = (
        publicKey: material.publicKey,
        privateKey: material.privateKey,
        comment: material.cleanComment,
        passphrase: secret.isEmpty ? null : secret,
        rounds: 24,
      );
      final privateKey = secret.isEmpty
          ? encodeEd25519OpenSshPem(args)
          : await compute(encodeEd25519OpenSshPem, args);
      final key = SshKeyProfile({
        'id': const Uuid().v4(),
        'label': cleanLabel,
        'type': 'ED25519',
        'privateKey': privateKey,
        'publicKey': material.publicKeyLine,
        'passphrase': secret,
        'savePassphrase': true,
        'source': 'generated',
        'category': 'key',
        'created': DateTime.now().millisecondsSinceEpoch,
      });
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      Navigator.pop(context, key);
    } on SshIdentityException catch (failure) {
      if (mounted) {
        setState(() {
          error = failure.message;
          busy = false;
        });
      }
    } on Object {
      if (mounted) {
        setState(() {
          error = '密钥自检未通过，请重试';
          busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => SecretContent(
        child: ShunAlertDialog(
          hasFields: true,
          title: '生成 Ed25519 密钥',
          content: NoIntrinsics(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ShunTextField(
                  key: const ValueKey('ssh-key-generate-label'),
                  enabled: !busy,
                  controller: label,
                  label: '名称',
                  hintText: '例如手机密钥',
                ),
                const FormGap(),
                ShunSecretField(
                  key: const ValueKey('ssh-key-generate-passphrase'),
                  enabled: !busy,
                  controller: passphrase,
                  label: '口令（可选）',
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Semantics(
                      liveRegion: true,
                      child: LText(
                        error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            ShunButton(
              key: const ValueKey('ssh-key-generate-cancel'),
              kind: ShunButtonKind.text,
              onPressed: busy ? null : () => Navigator.pop(context),
              label: '取消',
            ),
            ShunButton(
              key: const ValueKey('ssh-key-generate-confirm'),
              busy: busy,
              onPressed: _confirm,
              label: '生成',
            ),
          ],
        ),
      );
}
