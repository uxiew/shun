import 'package:flutter/foundation.dart' show immutable;

/// R50 输入建议类别：拼写纠正、本机命令历史、命令名补全（远端 compgen + 内置常用命令）。
enum CommandSuggestionKind {
  typoCorrection,
  history,
  command,
}

@immutable
class CommandSuggestion {
  const CommandSuggestion({
    required this.kind,
    required this.value,
    required this.replaceStart,
    required this.replaceEnd,
    this.originalToken,
    this.appendSpace = false,
  });

  final CommandSuggestionKind kind;

  /// 点击后写入替换区间的文本（不含自动附加的尾部空格）。
  final String value;

  /// 在整段输入框文本中的替换起点（含）。
  final int replaceStart;

  /// 在整段输入框文本中的替换终点（不含）。
  final int replaceEnd;

  /// [CommandSuggestionKind.typoCorrection] 对应的原错拼词（如 `suod`）。
  final String? originalToken;

  /// 替换区间后尚未紧跟空白时，是否顺带补一个空格以便继续输入参数。
  final bool appendSpace;

  @override
  bool operator ==(Object other) =>
      other is CommandSuggestion &&
      other.kind == kind &&
      other.value == value &&
      other.replaceStart == replaceStart &&
      other.replaceEnd == replaceEnd &&
      other.originalToken == originalToken &&
      other.appendSpace == appendSpace;

  @override
  int get hashCode => Object.hash(
        kind,
        value,
        replaceStart,
        replaceEnd,
        originalToken,
        appendSpace,
      );
}

/// 内置常用 POSIX / Linux / 运维命令集合：
/// 当远端登录 shell 不支持 `compgen`（如 dash / zsh / fish）或非 SSH 会话时兜底提供基础补全与纠错词表。
const builtInCommonCommands = <String>{
  'apk',
  'apt',
  'apt-cache',
  'apt-get',
  'awk',
  'basename',
  'bash',
  'bat',
  'brew',
  'btop',
  'caddy',
  'cargo',
  'cat',
  'cd',
  'chmod',
  'chown',
  'clear',
  'cmake',
  'cp',
  'crontab',
  'curl',
  'cut',
  'date',
  'dd',
  'df',
  'diff',
  'dig',
  'dirname',
  'dmesg',
  'dnf',
  'docker',
  'dpkg',
  'du',
  'echo',
  'env',
  'exit',
  'export',
  'fd',
  'ffmpeg',
  'file',
  'find',
  'free',
  'git',
  'go',
  'grep',
  'gunzip',
  'gzip',
  'head',
  'helm',
  'history',
  'hostname',
  'htop',
  'id',
  'incus',
  'ip',
  'iptables',
  'journalctl',
  'jq',
  'kill',
  'killall',
  'kubectl',
  'less',
  'ln',
  'ls',
  'lsblk',
  'lsof',
  'lxc',
  'make',
  'man',
  'mkdir',
  'mount',
  'mv',
  'mysql',
  'nano',
  'nc',
  'nerdctl',
  'netstat',
  'nginx',
  'node',
  'nohup',
  'npm',
  'nslookup',
  'openssl',
  'pacman',
  'ping',
  'pip',
  'pip3',
  'pkill',
  'pnpm',
  'podman',
  'printf',
  'ps',
  'psql',
  'pwd',
  'python',
  'python3',
  'redis-cli',
  'rg',
  'rm',
  'rmdir',
  'rsync',
  'scp',
  'screen',
  'sed',
  'service',
  'sftp',
  'sh',
  'sleep',
  'sort',
  'sqlite3',
  'ss',
  'ssh',
  'stat',
  'strace',
  'su',
  'sudo',
  'systemctl',
  'tail',
  'tailscale',
  'tar',
  'tee',
  'time',
  ' timedatectl',
  'tmux',
  'top',
  'touch',
  'tr',
  'traceroute',
  'tree',
  'ufw',
  'umount',
  'uname',
  'uniq',
  'unzip',
  'uptime',
  'useradd',
  'usermod',
  'vi',
  'vim',
  'watch',
  'wc',
  'wget',
  'which',
  'whoami',
  'xargs',
  'yq',
  'yum',
  'zip',
  'zsh',
};

/// 常见高频命令拼写错误直映射表（docs/20：`suod -> sudo` 等）。
const commonCommandTypos = <String, String>{
  'caaddy': 'caddy',
  'caht': 'cat',
  'celar': 'clear',
  'chomd': 'chmod',
  'chonw': 'chown',
  'clera': 'clear',
  'crul': 'curl',
  'dcoker': 'docker',
  'dokcer': 'docker',
  'exti': 'exit',
  'gerp': 'grep',
  'grpe': 'grep',
  'gti': 'git',
  'htpo': 'htop',
  'igt': 'git',
  'journalclt': 'journalctl',
  'kubcetl': 'kubectl',
  'kubetcl': 'kubectl',
  'mkidr': 'mkdir',
  'ngnix': 'nginx',
  'pdman': 'podman',
  'pyhton': 'python3',
  'pyton': 'python3',
  'rsnyc': 'rsync',
  'scpp': 'scp',
  'sduo': 'sudo',
  'sl': 'ls',
  'sssh': 'ssh',
  'suod': 'sudo',
  'systemclt': 'systemctl',
  'sytemctl': 'systemctl',
  'tailscael': 'tailscale',
  'tarm': 'tar',
  'tmxu': 'tmux',
  'tumx': 'tmux',
  'usdo': 'sudo',
  'wgte': 'wget',
  'whomi': 'whoami',
};

const _commandWrappers = <String>{
  'builtin',
  'command',
  'env',
  'exec',
  'nohup',
  'sudo',
  'time',
  'watch',
};

final _validCommandToken = RegExp(r'^[A-Za-z0-9._+-]{2,64}$');
final _envAssignment = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*=');
final _sensitiveCommandPattern = RegExp(
  r'(?:^|\s)(?:sshpass\b|--(?:password|passwd|pass|token|secret|api[-_]?key)\b|'
  r'[A-Za-z0-9_]*(?:PASSWORD|PASSWD|TOKEN|SECRET|API_KEY|PRIVATE_KEY)\s*=)',
  caseSensitive: false,
);

/// 判断已发送命令是否允许记入本机建议历史（R50）：
/// - 开启「系统安全键盘」时不记；
/// - 前导空格（遵循 `HISTCONTROL=ignorespace` 习惯）、空行、多行脚本或超长行不记；
/// - 含显式口令/令牌参数或环境变量赋值时不记。
bool shouldRecordCommandInLocalHistory(
  String rawText, {
  required bool secureKeyboard,
  int maxLength = 256,
}) {
  if (secureKeyboard || rawText.isEmpty) return false;
  if (rawText.startsWith(' ') || rawText.startsWith('\t')) return false;
  final trimmed = rawText.trim();
  if (trimmed.isEmpty || trimmed.length > maxLength) return false;
  if (trimmed.contains('\n') || trimmed.contains('\r')) return false;
  if (_sensitiveCommandPattern.hasMatch(trimmed)) return false;
  return true;
}

/// 将用户点选的一条 [suggestion] 应用到当前输入文本上，只更新草稿文本与光标位置，绝不自动发送。
({String text, int cursorOffset}) applyCommandSuggestion({
  required String text,
  required CommandSuggestion suggestion,
  int? currentCursorOffset,
}) {
  final start = suggestion.replaceStart.clamp(0, text.length);
  final end = suggestion.replaceEnd.clamp(start, text.length);
  final needsSpace = suggestion.appendSpace &&
      (end >= text.length || !_isHorizontalWhitespace(text.codeUnitAt(end)));
  final inserted = needsSpace ? '${suggestion.value} ' : suggestion.value;
  final updated = text.replaceRange(start, end, inserted);
  final cursor = currentCursorOffset;
  final nextCursor = cursor != null && cursor > end
      ? (cursor + inserted.length - (end - start)).clamp(0, updated.length)
      : (start + inserted.length).clamp(0, updated.length);
  return (text: updated, cursorOffset: nextCursor);
}

/// 根据当前草稿、光标位置、本机历史与远端 `compgen` 命令表生成待确认建议（R50）。
List<CommandSuggestion> buildCommandSuggestions({
  required String text,
  int? cursorOffset,
  List<String> localHistory = const [],
  Iterable<String> remoteCommands = const [],
  int limit = 8,
}) {
  if (text.isEmpty || limit <= 0) return const [];
  final cursor = (cursorOffset ?? text.length).clamp(0, text.length);

  // 定位光标所在行 [lineStart, lineEnd)。
  var lineStart = cursor;
  while (lineStart > 0 && !_isLineBreak(text.codeUnitAt(lineStart - 1))) {
    lineStart--;
  }
  var lineEnd = cursor;
  while (lineEnd < text.length && !_isLineBreak(text.codeUnitAt(lineEnd))) {
    lineEnd++;
  }

  var lineContentStart = lineStart;
  while (lineContentStart < lineEnd &&
      _isHorizontalWhitespace(text.codeUnitAt(lineContentStart))) {
    lineContentStart++;
  }
  if (lineContentStart >= lineEnd) return const [];

  final lineTrimmedRight = text.substring(lineContentStart, lineEnd).trimRight();
  if (lineTrimmedRight.isEmpty || lineTrimmedRight.startsWith('#')) {
    return const [];
  }

  final normalizedBuiltIns = <String>{
    for (final cmd in builtInCommonCommands)
      if (_validCommandToken.hasMatch(cmd.trim())) cmd.trim(),
  };
  final remoteSet = <String>{
    for (final cmd in remoteCommands)
      if (_validCommandToken.hasMatch(cmd)) cmd,
  };
  final historyHeads = <String>{};
  for (final item in localHistory) {
    final head = _firstCommandHead(item);
    if (head != null) historyHeads.add(head);
  }
  final knownCommands = <String>{
    ...normalizedBuiltIns,
    ...remoteSet,
    ...historyHeads,
  };

  final results = <CommandSuggestion>[];
  final seenValues = <String>{};

  // 解析光标所在管道/逻辑分段（|、&&、||、;）中的主命令词位置。
  final segmentStart = _activeSegmentStart(text, lineContentStart, cursor);
  final activeCommand = _extractActiveCommandToken(
    text,
    segmentStart: segmentStart,
    lineEnd: lineEnd,
    cursor: cursor,
  );

  // 1. 拼写纠正：即使光标已经敲完空格继续输参数（如 `suod apt update`），仍能一键纠正命令词。
  if (activeCommand != null) {
    final token = activeCommand.token;
    final lower = token.toLowerCase();
    final cursorPastToken = cursor > activeCommand.end;
    String? fixed = commonCommandTypos[lower];
    if (fixed != null) {
      // 用户自己历史里明确用过该命令（除经典错拼 `sl` 外）或该词本身就是已知常规命令时不误纠。
      if (historyHeads.contains(token) ||
          (lower != 'sl' && knownCommands.contains(token))) {
        fixed = null;
      }
    } else if (token.length >= 4 &&
        !token.contains('/') &&
        !knownCommands.contains(token) &&
        !knownCommands.contains(lower)) {
      final hasPrefixCandidate = !cursorPastToken &&
          knownCommands.any(
            (candidate) =>
                candidate.startsWith(token) ||
                candidate.toLowerCase().startsWith(lower),
          );
      if (!hasPrefixCandidate) {
        fixed = _closestDamerauDistanceOne(
          lower,
          prioritized: normalizedBuiltIns,
          secondary: remoteSet,
        );
      }
    }
    if (fixed != null && fixed != token) {
      seenValues.add('typo:$fixed');
      results.add(CommandSuggestion(
        kind: CommandSuggestionKind.typoCorrection,
        value: fixed,
        originalToken: token,
        replaceStart: activeCommand.start,
        replaceEnd: activeCommand.end,
        appendSpace: activeCommand.end >= lineEnd,
      ));
    }
  }

  // 2. 本机历史前缀建议：仅在整行尚未带注释且当前行是历史条目的前缀时给出。
  final lowerLine = lineTrimmedRight.toLowerCase();
  for (final entry in localHistory) {
    if (results.length >= limit) break;
    final candidate = entry.trim();
    if (candidate.isEmpty || candidate == lineTrimmedRight) continue;
    if (candidate.startsWith(lineTrimmedRight) ||
        candidate.toLowerCase().startsWith(lowerLine)) {
      if (seenValues.add('line:$candidate')) {
        results.add(CommandSuggestion(
          kind: CommandSuggestionKind.history,
          value: candidate,
          replaceStart: lineContentStart,
          replaceEnd: lineEnd,
        ));
      }
    }
  }

  // 3. 命令名补全：光标仍停在当前命令词上（尚未越过空格进入参数区）时匹配远端 compgen 与内置命令。
  if (activeCommand != null &&
      cursor >= activeCommand.start &&
      cursor <= activeCommand.end &&
      !activeCommand.token.contains('/')) {
    final prefix = activeCommand.token;
    final lowerPrefix = prefix.toLowerCase();
    final exactMatches = <String>[];
    final caseInsensitiveMatches = <String>[];

    for (final candidate in knownCommands) {
      if (candidate == prefix) continue;
      if (candidate.startsWith(prefix)) {
        exactMatches.add(candidate);
      } else if (candidate.toLowerCase().startsWith(lowerPrefix)) {
        caseInsensitiveMatches.add(candidate);
      }
    }

    int rankOf(String cmd) {
      var score = 0;
      if (historyHeads.contains(cmd)) score -= 100;
      if (normalizedBuiltIns.contains(cmd)) score -= 40;
      if (remoteSet.contains(cmd)) score -= 10;
      return score;
    }

    int compareCandidates(String a, String b) {
      final r = rankOf(a).compareTo(rankOf(b));
      if (r != 0) return r;
      final len = a.length.compareTo(b.length);
      if (len != 0) return len;
      return a.compareTo(b);
    }

    exactMatches.sort(compareCandidates);
    caseInsensitiveMatches.sort(compareCandidates);

    for (final candidate in [...exactMatches, ...caseInsensitiveMatches]) {
      if (results.length >= limit) break;
      // 如果本机历史已经有一条完全只含这个单词，不重复塞两个一样的胶囊。
      if (seenValues.contains('line:$candidate') ||
          seenValues.contains('typo:$candidate')) {
        continue;
      }
      if (seenValues.add('cmd:$candidate')) {
        results.add(CommandSuggestion(
          kind: CommandSuggestionKind.command,
          value: candidate,
          replaceStart: activeCommand.start,
          replaceEnd: activeCommand.end,
          appendSpace: true,
        ));
      }
    }
  }

  return List<CommandSuggestion>.unmodifiable(results);
}

bool _isLineBreak(int codeUnit) => codeUnit == 0x0A || codeUnit == 0x0D;

bool _isHorizontalWhitespace(int codeUnit) =>
    codeUnit == 0x20 || codeUnit == 0x09;

int _activeSegmentStart(String text, int lineStart, int cursor) {
  var segmentStart = lineStart;
  var inSingle = false;
  var inDouble = false;
  for (var i = lineStart; i < cursor; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x5C /* \ */ && !inSingle && i + 1 < cursor) {
      i++;
      continue;
    }
    if (c == 0x27 /* ' */ && !inDouble) {
      inSingle = !inSingle;
      continue;
    }
    if (c == 0x22 /* " */ && !inSingle) {
      inDouble = !inDouble;
      continue;
    }
    if (inSingle || inDouble) continue;
    if (c == 0x3B /* ; */) {
      segmentStart = i + 1;
    } else if (c == 0x7C /* | */) {
      if (i + 1 < cursor && text.codeUnitAt(i + 1) == 0x7C) i++;
      segmentStart = i + 1;
    } else if (c == 0x26 /* & */ &&
        i + 1 < cursor &&
        text.codeUnitAt(i + 1) == 0x26) {
      i++;
      segmentStart = i + 1;
    }
  }
  return segmentStart;
}

({String token, int start, int end})? _extractActiveCommandToken(
  String text, {
  required int segmentStart,
  required int lineEnd,
  required int cursor,
}) {
  var pos = segmentStart;
  while (pos < lineEnd) {
    while (pos < lineEnd && _isHorizontalWhitespace(text.codeUnitAt(pos))) {
      pos++;
    }
    if (pos >= lineEnd) return null;
    final tokenStart = pos;
    while (pos < lineEnd &&
        !_isHorizontalWhitespace(text.codeUnitAt(pos)) &&
        text.codeUnitAt(pos) != 0x3B &&
        text.codeUnitAt(pos) != 0x7C) {
      pos++;
    }
    final tokenEnd = pos;
    final word = text.substring(tokenStart, tokenEnd);
    if (word.isEmpty) return null;

    // 光标还在当前包装词或变量赋值词本身上面（如正在敲 `sud`）时，就补全这个词本身。
    final cursorPassedWord = cursor > tokenEnd;
    if (cursorPassedWord &&
        (_envAssignment.hasMatch(word) || _commandWrappers.contains(word))) {
      continue;
    }
    return (token: word, start: tokenStart, end: tokenEnd);
  }
  return null;
}

String? _firstCommandHead(String commandLine) {
  final trimmed = commandLine.trim();
  if (trimmed.isEmpty) return null;
  for (final rawPart in trimmed.split(RegExp(r'\s+'))) {
    if (rawPart.isEmpty) continue;
    if (_envAssignment.hasMatch(rawPart) || _commandWrappers.contains(rawPart)) {
      continue;
    }
    if (_validCommandToken.hasMatch(rawPart)) return rawPart;
    return null;
  }
  return null;
}

String? _closestDamerauDistanceOne(
  String lowerToken, {
  required Set<String> prioritized,
  required Set<String> secondary,
}) {
  if (lowerToken.length < 4) return null;
  final firstCode = lowerToken.codeUnitAt(0);

  String? bestIn(Iterable<String> pool) {
    String? best;
    for (final candidate in pool) {
      if (candidate.isEmpty) continue;
      final lowerCandidate = candidate.toLowerCase();
      if (lowerCandidate.codeUnitAt(0) != firstCode) continue;
      if ((lowerCandidate.length - lowerToken.length).abs() > 1) continue;
      if (_isDamerauDistanceOne(lowerToken, lowerCandidate)) {
        if (best == null ||
            candidate.length < best.length ||
            (candidate.length == best.length &&
                candidate.compareTo(best) < 0)) {
          best = candidate;
        }
      }
    }
    return best;
  }

  return bestIn(prioritized) ?? bestIn(secondary);
}

/// 严格判断两个不等字符串之间的 Damerau-Levenshtein 编辑距离是否恰好为 1
/// （单字符替换、插入、删除或相邻两字符交换）。
bool _isDamerauDistanceOne(String a, String b) {
  if (a == b) return false;
  final la = a.length;
  final lb = b.length;
  if ((la - lb).abs() > 1) return false;

  if (la == lb) {
    var diffIndex = -1;
    for (var i = 0; i < la; i++) {
      if (a.codeUnitAt(i) != b.codeUnitAt(i)) {
        diffIndex = i;
        break;
      }
    }
    if (diffIndex < 0) return false;
    // 情况 1：单字符替换，其余全部相等。
    if (a.substring(diffIndex + 1) == b.substring(diffIndex + 1)) {
      return true;
    }
    // 情况 2：相邻两字符对调。
    if (diffIndex + 1 < la &&
        a.codeUnitAt(diffIndex) == b.codeUnitAt(diffIndex + 1) &&
        a.codeUnitAt(diffIndex + 1) == b.codeUnitAt(diffIndex) &&
        a.substring(diffIndex + 2) == b.substring(diffIndex + 2)) {
      return true;
    }
    return false;
  }

  final shorter = la < lb ? a : b;
  final longer = la < lb ? b : a;
  var i = 0;
  var j = 0;
  var skipped = false;
  while (i < shorter.length && j < longer.length) {
    if (shorter.codeUnitAt(i) == longer.codeUnitAt(j)) {
      i++;
      j++;
    } else {
      if (skipped) return false;
      skipped = true;
      j++;
    }
  }
  return true;
}
