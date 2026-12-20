import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../application/vault_controller.dart';
import '../../domain/models/host.dart';
import '../../domain/security_key.dart';
import '../../domain/ssh_key_type.dart';
import '../../infrastructure/ssh/ssh_identity.dart';
import '../../infrastructure/storage/picked_files.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import 'credential_field.dart' show CredentialFields;
import 'form_gap.dart';
import 'no_intrinsics.dart';
import 'secret_content.dart';

Future<SshKeyProfile?> importSshKey(BuildContext context, WidgetRef ref,
    {bool paste = false}) async {
  final file = paste ? null : await _pickKey(context);
  if (!context.mounted || !paste && file == null) return null;
  final key = await showDialog<SshKeyProfile>(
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
      final publicKey = SecurityKeyStub.publicKeyLineOf(privateKey);
      final key = SshKeyProfile({
        'id': const Uuid().v4(),
        'label': label.text.trim(),
        if (type != null) 'type': type,
        'privateKey': privateKey,
        if (publicKey != null) 'publicKey': publicKey,
        'passphrase': passphrase.text,
        'savePassphrase': true,
        'source': 'imported',
        'category': 'key',
        'created': DateTime.now().millisecondsSinceEpoch,
      });
      // 原来的文件入口也用于硬件安全密钥的存根；它不含可供自签的私钥。
      final issue =
          widget.file == null ? await compute(_validatePastedKey, key) : null;
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (issue != null) {
        setState(() {
          error = issue;
          busy = false;
        });
        return;
      }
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
          child: AlertDialog(
        title: LText(widget.file == null ? '粘贴私钥内容' : '导入 SSH 私钥'),
        scrollable: true,
        content: NoIntrinsics(
            child: CredentialFields(
                inDialog: true,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  TextField(
                      key: const ValueKey('ssh-key-import-label'),
                      enabled: !busy,
                      controller: label,
                      decoration: LInputDecoration(labelText: '名称')),
                  const FormGap(),
                  if (widget.file == null) ...[
                    TextField(
                        key: const ValueKey('ssh-key-import-content'),
                        controller: contents,
                        enabled: !busy,
                        enableIMEPersonalizedLearning: false,
                        enableSuggestions: false,
                        autocorrect: false,
                        keyboardType: TextInputType.multiline,
                        minLines: 4,
                        maxLines: 8,
                        smartDashesType: SmartDashesType.disabled,
                        smartQuotesType: SmartQuotesType.disabled,
                        style: const TextStyle(fontFamily: 'monospace'),
                        decoration: LInputDecoration(labelText: '私钥内容')),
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
                            style: TextStyle(
                                color: Theme.of(context).colorScheme.error))),
                ]))),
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
