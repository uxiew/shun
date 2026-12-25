import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/terminal/command_suggestions.dart';

/// R50 本机命令建议历史的独立存储键：
/// 只落在当前设备的 SharedPreferences，不进入 VaultData、加密备份导出、云同步、局域网互传与连接诊断日志。
const localCommandHistoryStorageKey = 'shun.local_command_history.v1';

const maxLocalCommandHistoryEntries = 200;

class LocalCommandHistoryStore {
  const LocalCommandHistoryStore(this._preferences);

  final SharedPreferences _preferences;

  static Future<LocalCommandHistoryStore?> open() async {
    try {
      return LocalCommandHistoryStore(await SharedPreferences.getInstance());
    } on Object {
      return null;
    }
  }

  List<String> load() {
    final raw = _preferences.getString(localCommandHistoryStorageKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final seen = <String>{};
      final items = <String>[];
      for (final entry in decoded) {
        if (entry is! String) continue;
        final trimmed = entry.trim();
        if (trimmed.isEmpty ||
            trimmed.contains('\n') ||
            trimmed.contains('\r') ||
            trimmed.length > 256) {
          continue;
        }
        if (seen.add(trimmed)) {
          items.add(trimmed);
          if (items.length >= maxLocalCommandHistoryEntries) break;
        }
      }
      return List<String>.unmodifiable(items);
    } on FormatException {
      return const [];
    }
  }

  Future<void> save(List<String> commands) async {
    if (commands.isEmpty) {
      await _preferences.remove(localCommandHistoryStorageKey);
      return;
    }
    final capped = commands.take(maxLocalCommandHistoryEntries).toList();
    await _preferences.setString(
      localCommandHistoryStorageKey,
      jsonEncode(capped),
    );
  }

  Future<void> clear() => _preferences.remove(localCommandHistoryStorageKey);
}

final localCommandHistoryProvider =
    StateNotifierProvider<LocalCommandHistoryController, List<String>>((ref) {
  final controller = LocalCommandHistoryController();
  unawaited(controller.load());
  return controller;
});

class LocalCommandHistoryController extends StateNotifier<List<String>> {
  LocalCommandHistoryController({LocalCommandHistoryStore? store})
      : _injectedStore = store,
        super(store?.load() ?? const []);

  final LocalCommandHistoryStore? _injectedStore;
  LocalCommandHistoryStore? _openedStore;

  Future<LocalCommandHistoryStore?> _store() async {
    if (_injectedStore != null) return _injectedStore;
    return _openedStore ??= await LocalCommandHistoryStore.open();
  }

  Future<void> load() async {
    final store = await _store();
    if (store == null || !mounted) return;
    state = store.load();
  }

  /// 记录用户已明确发送的单行命令（最近使用的排在最前，去重，上限 200 条）。
  Future<void> record(
    String rawText, {
    required bool secureKeyboard,
  }) async {
    if (!shouldRecordCommandInLocalHistory(
      rawText,
      secureKeyboard: secureKeyboard,
    )) {
      return;
    }
    final command = rawText.trim();
    final next = <String>[
      command,
      for (final existing in state)
        if (existing != command) existing,
    ];
    final capped = next.length <= maxLocalCommandHistoryEntries
        ? List<String>.unmodifiable(next)
        : List<String>.unmodifiable(
            next.sublist(0, maxLocalCommandHistoryEntries),
          );
    state = capped;
    final store = await _store();
    await store?.save(capped);
  }

  Future<void> clear() async {
    state = const [];
    final store = await _store();
    await store?.clear();
  }
}
