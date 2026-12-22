import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Ed25519;
import 'package:dartssh2/dartssh2.dart';
// 自签自验要用各类型公钥的 verify，dartssh2 没有公开导出这几个类。
// 这些是 dartssh2 的内部路径，升级时按 plan/v3/docs/12 重跑 test/ssh_identity_test.dart。
// ignore: implementation_imports
import 'package:dartssh2/src/hostkey/hostkey_ecdsa.dart';
// ignore: implementation_imports
import 'package:dartssh2/src/hostkey/hostkey_ed25519.dart';
// ignore: implementation_imports
import 'package:dartssh2/src/hostkey/hostkey_rsa.dart';
// ignore: implementation_imports
import 'package:dartssh2/src/ssh_message.dart';
// 解带口令的安全密钥文件要用：dartssh2 的解密和解析绑在一起，解完遇到 sk 类型就抛错。
// ignore: implementation_imports
import 'package:dartssh2/src/utils/bcrypt.dart';

import '../../domain/connection/connection_route.dart';
import '../../domain/models/host.dart';
import '../../domain/vault/security_key.dart';
import '../../domain/connection/tailscale_ssh.dart';

/// 私钥读不出来、口令不对、被删了或内容坏了。[message] 是给人看的一句话，不含任何私钥内容。
class SshIdentityException implements Exception {
  const SshIdentityException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 在拨号之前把这一跳的登录私钥解析好。
///
/// 返回 null 表示这一跳不用私钥（没配、或主机设成只用密码）。出错一律抛 [SshIdentityException]，
/// 调用方此时还没有连任何网络：口令错、私钥被删、内容坏了都不该先去连服务器、
/// 再拿一句「登录被拒绝」糊弄过去（SEC06）。
///
/// 安全密钥要 [securityKeySigner] 才能签名；没给（自动恢复时）就在签名那一步报 [SecurityKeyNeedsUser]。
List<SSHIdentity>? loadHopIdentities(
  RouteHop hop, {
  SecurityKeySigner? securityKeySigner,
}) {
  final host = hop.host;
  // Tailscale SSH 不发私钥，也就不解密它：口令错了、私钥删了都和这次登录无关。
  if (sshLoginModeOf(host) == SshLoginMode.tailscale) return null;
  if (host.authMethod == HostAuthMethod.password) return null;
  final key = hop.key;
  if (key == null || key.privateKey.isEmpty) {
    if (host.authMethod == HostAuthMethod.key) {
      // 设成只用私钥，私钥却没了：以前会带着空身份去连，被服务器拒后只报「用户名、密码或私钥不对」。
      throw const SshIdentityException('设置为用私钥登录，但引用的私钥不存在（可能已被删除）');
    }
    return null;
  }
  if (SecurityKeyStub.isStubPem(key.privateKey)) {
    return [_securityKeyIdentity(hop, key, securityKeySigner)];
  }
  return parseSshKeyPairs(key);
}

/// 粘贴导入与连接前共用解析和自验，避免把无效私钥保存到保险库。
List<SSHKeyPair> parseSshKeyPairs(SshKeyProfile key) {
  final List<SSHKeyPair> pairs;
  try {
    final passphrase = key.passphrase;
    pairs = SSHKeyPair.fromPem(
      key.privateKey,
      passphrase == null || passphrase.isEmpty ? null : passphrase,
    );
  } on SSHKeyDecryptError catch (error) {
    throw SshIdentityException(
      error.message.contains('encrypted') ? '私钥有口令保护，但没有保存口令' : '私钥口令不对',
    );
  } on SSHKeyDecodeError {
    // 传统 PEM 格式的 RSA 私钥口令不对时，dartssh2 报的也是解码失败，分不出来。
    throw const SshIdentityException('私钥无法解析：格式不对，或者口令不对');
  } on Object {
    // 不带原始异常文本：解析错误可能把私钥片段带进消息里。
    throw const SshIdentityException('私钥无法解析：不是支持的私钥格式');
  }
  if (pairs.isEmpty) {
    throw const SshIdentityException('私钥文件里没有可用的私钥');
  }
  for (final pair in pairs) {
    if (!keyPairSelfCheck(pair)) {
      throw const SshIdentityException('私钥内容已损坏：解出来的私钥和它的公钥对不上，可能被改动过');
    }
  }
  return pairs;
}

/// 安全密钥的登录身份。私钥在钥匙里，所以没有自签自验：签一次就要人碰一次钥匙。
///
/// `shouldProbe` 是先问服务器认不认这把公钥，认了才来签。不探测的话，每连一台不认这把钥匙的服务器都要白碰一次。
SSHIdentity _securityKeyIdentity(
  RouteHop hop,
  SshKeyProfile key,
  SecurityKeySigner? signer,
) {
  final passphrase = key.passphrase;
  final SecurityKeyStub stub;
  try {
    stub = SecurityKeyStub.parse(
      key.privateKey,
      passphrase: passphrase,
      decrypt: _decryptStub,
    );
  } on SecurityKeyStubException catch (error) {
    throw SshIdentityException(error.message);
  }
  return SSHIdentity.custom(
    type: stub.type,
    publicKey: SSHRawHostKey(stub.publicKey),
    comment: stub.comment,
    shouldProbe: true,
    signer: (data) async {
      if (signer == null) throw const SecurityKeyNeedsUser();
      final assertion = await signer(
        SecurityKeySignRequest(
          key: stub,
          data: data,
          hostLabel: hop.host.label,
          username: hop.host.username,
        ),
      );
      return SSHRawSignature(encodeSecurityKeySignature(stub, assertion));
    },
  );
}

/// 和 dartssh2 解普通 OpenSSH 私钥同一个算法（`OpenSSHKeyPairs._decryptPrivateKeyBlob`）。
Uint8List _decryptStub({
  required String cipher,
  required String kdf,
  required Uint8List kdfOptions,
  required Uint8List blob,
  required String passphrase,
}) {
  final type = SSHCipherType.fromName(cipher);
  if (type == null || kdf != 'bcrypt') {
    throw const SecurityKeyStubException('不支持这个文件的口令加密方式');
  }
  // kdfOptions：string salt + uint32 rounds。
  final options = ByteData.sublistView(kdfOptions);
  final saltLength = options.getUint32(0);
  final salt = Uint8List.sublistView(kdfOptions, 4, 4 + saltLength);
  final rounds = options.getUint32(4 + saltLength);
  final derived = Uint8List(type.keySize + type.ivSize);
  final secret = Uint8List.fromList(utf8.encode(passphrase));
  final status = bcrypt_pbkdf(
    secret,
    secret.lengthInBytes,
    salt,
    salt.lengthInBytes,
    derived,
    derived.lengthInBytes,
    rounds,
  );
  if (status != 0) throw const SecurityKeyStubException('安全密钥文件的口令不对');
  final block = type.createCipher(
    Uint8List.sublistView(derived, 0, type.keySize),
    Uint8List.sublistView(derived, type.keySize),
    forEncryption: false,
  );
  final plain = Uint8List(blob.length);
  for (var offset = 0; offset < blob.length; offset += block.blockSize) {
    block.processBlock(blob, offset, plain, offset);
  }
  return plain;
}

/// 用这把私钥签一段固定数据，再用它自己的公钥验签。
///
/// OpenSSH 新格式私钥用 aes256-ctr 加密、没有完整性校验：密文被改了一个字节照样能「解密成功」，
/// 得到的是一把坏钥匙，要到服务器拒绝登录时才暴露，报错还指向「密码或私钥不对」。实测翻转一个字节就是这样。
/// 认不出的密钥类型不拦，交给服务器验。
bool keyPairSelfCheck(SSHKeyPair pair) {
  final message = Uint8List.fromList(utf8.encode('shun identity self-check'));
  try {
    final signature = pair.sign(message);
    return switch ((pair.toPublicKey(), signature)) {
      (SSHEd25519PublicKey key, SSHEd25519Signature sig) =>
        key.verify(message, sig),
      (SSHRsaPublicKey key, SSHRsaSignature sig) => key.verify(message, sig),
      (SSHEcdsaPublicKey key, SSHEcdsaSignature sig) =>
        key.verify(message, sig),
      _ => true,
    };
  } on Object {
    return false;
  }
}

/// 供 `compute` 调用的同步编码入口：把 32 字节公钥和 64 字节私钥编码为 OpenSSH 私钥 PEM。
String encodeEd25519OpenSshPem(
  ({
    Uint8List publicKey,
    Uint8List privateKey,
    String comment,
    String? passphrase,
    int rounds,
  }) args,
) {
  final pair =
      OpenSSHEd25519KeyPair(args.publicKey, args.privateKey, args.comment);
  if (!keyPairSelfCheck(pair)) {
    throw const SshIdentityException('密钥自检未通过，请重试');
  }
  return pair.toPem(passphrase: args.passphrase, rounds: args.rounds);
}

/// 在手机本地生成一把标准 OpenSSH 格式的 Ed25519 密钥材料与可直接贴进服务器 `~/.ssh/authorized_keys` 的公钥行。
Future<
    ({
      Uint8List publicKey,
      Uint8List privateKey,
      String cleanComment,
      String publicKeyLine,
    })> createEd25519KeyMaterial({required String comment}) async {
  final keyPair = await Ed25519().newKeyPair();
  final extracted = await keyPair.extract();
  final seed = Uint8List.fromList(extracted.bytes);
  final pub = Uint8List.fromList(extracted.publicKey.bytes);
  final expanded = Uint8List(64)
    ..setRange(0, 32, seed)
    ..setRange(32, 64, pub);
  final cleanComment = comment.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  final pair = OpenSSHEd25519KeyPair(pub, expanded, cleanComment);
  if (!keyPairSelfCheck(pair)) {
    throw const SshIdentityException('密钥自检未通过，请重试');
  }
  return (
    publicKey: pub,
    privateKey: expanded,
    cleanComment: cleanComment,
    publicKeyLine:
        _formatOpenSshPublicKeyLine(pair.toPublicKey().encode(), cleanComment),
  );
}

/// 一步生成 Ed25519 OpenSSH 私钥 PEM 与公钥行。
Future<({String privateKeyPem, String publicKeyLine})> generateEd25519SshKey({
  required String comment,
  String? passphrase,
  int rounds = OpenSSHKeyPairs.defaultBcryptRounds,
}) async {
  final material = await createEd25519KeyMaterial(comment: comment);
  final pem = encodeEd25519OpenSshPem((
    publicKey: material.publicKey,
    privateKey: material.privateKey,
    comment: material.cleanComment,
    passphrase: passphrase,
    rounds: rounds,
  ));
  return (privateKeyPem: pem, publicKeyLine: material.publicKeyLine);
}

/// 提取任意已保存 SSH 密钥（安全密钥、本机生成或外部导入的 OpenSSH / PEM 私钥）的 `authorized_keys` 公钥行。
///
/// OpenSSH `openssh-key-v1` 容器把公钥明文存在外层，即使私钥带口令且尚未解密，也能安全导出公钥行；
/// 内容为空或不是有效密钥时返回 null。
String? publicKeyLineOfSshKey(SshKeyProfile key) {
  if (SecurityKeyStub.publicKeyLineOf(key.privateKey) case final skLine?) {
    return skLine;
  }
  final stored = key.data['publicKey']?.toString().trim();
  if (stored != null && stored.isNotEmpty) return stored;
  if (key.privateKey.trim().isEmpty) return null;
  try {
    final pem = SSHPem.decode(key.privateKey);
    if (pem.type == 'OPENSSH PRIVATE KEY') {
      final container = OpenSSHKeyPairs.decode(pem.content);
      if (container.publicKeys.isEmpty) return null;
      String? comment;
      if (!container.isEncrypted) {
        try {
          comment = container.getPrivateKeys().firstOrNull?.comment;
        } on Object {
          comment = null;
        }
      }
      final label = (comment != null && comment.trim().isNotEmpty)
          ? comment
          : key.label.trim();
      return _formatOpenSshPublicKeyLine(container.publicKeys.first, label);
    }
    final first = parseSshKeyPairs(key).firstOrNull;
    if (first == null) return null;
    return _formatOpenSshPublicKeyLine(
      first.toPublicKey().encode(),
      key.label.trim(),
    );
  } on Object {
    return null;
  }
}

String _formatOpenSshPublicKeyLine(Uint8List blob, [String? comment]) {
  final type = SSHMessageReader(blob).readUtf8();
  if (type.isEmpty) throw const FormatException('empty ssh key type');
  final encoded = base64.encode(blob);
  final tail = comment?.replaceAll(RegExp(r'[\r\n]+'), ' ').trim() ?? '';
  return tail.isEmpty ? '$type $encoded' : '$type $encoded $tail';
}

final _passwordPrompt = RegExp(r'password|密码', caseSensitive: false);
// 中文部分依次是「新密码」「验证码」「动态」。写成转义是因为本地化覆盖测试会把源码里
// 所有中文字面量当界面文字查英文翻译，而这不是界面文字。
final _notThePassword = RegExp(
  r'new|verif|code|otp|one[- ]?time|token|pin\b'
  '|\u65b0\u5bc6\u7801|\u9a8c\u8bc1\u7801|\u52a8\u6001',
  caseSensitive: false,
);

/// 没有交互界面时（测试、以后的后台探测）怎么回答 keyboard-interactive 的提问。
///
/// 只在「恰好一个不回显的提问、问的就是密码、不是新密码或验证码」时填保存的密码，
/// 而且一次连接只填一次（[alreadyAnswered]）；其他情况返回 null，放弃这种认证方式。
///
/// 以前对每个不回显的提问都填密码：服务器问一次性验证码、PIN 或「新密码」时，收到的都是你的登录密码。
List<String>? savedPasswordAnswer(
  List<({String text, bool echo})> prompts,
  String? password, {
  required bool alreadyAnswered,
}) {
  // 零个提问的请求（PAM 常在最后一轮发）要回空列表，回 null 会把本来能成的登录中止掉。
  if (prompts.isEmpty) return const [];
  if (alreadyAnswered || password == null || password.isEmpty) return null;
  if (prompts.length != 1) return null;
  final prompt = prompts.single;
  if (prompt.echo) return null;
  if (!_passwordPrompt.hasMatch(prompt.text)) return null;
  if (_notThePassword.hasMatch(prompt.text)) return null;
  return [password];
}
