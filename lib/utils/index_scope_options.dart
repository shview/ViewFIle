import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

class IndexScopeOptions {
  const IndexScopeOptions({
    this.sharedRoots = const [],
    this.excludedDirectories = const [],
    this.excludedExtensions = const [],
  });

  static const _key = 'indexScopeConfig';
  final List<String> sharedRoots;
  final List<String> excludedDirectories;
  final List<String> excludedExtensions;

  factory IndexScopeOptions.fromPrefs(SharedPreferences prefs) {
    final saved = prefs.getString(_key);
    if (saved != null) {
      try {
        final data = jsonDecode(saved) as Map<String, dynamic>;
        return IndexScopeOptions(
          sharedRoots: _readList(data['sharedRoots']),
          excludedDirectories: _readList(data['excludedDirectories']),
          excludedExtensions: _readList(data['excludedExtensions']),
        );
      } catch (_) {
        // An incomplete legacy preference falls back to the default scope.
      }
    }
    return const IndexScopeOptions();
  }

  static List<String> _readList(Object? value) =>
      value is List ? List.unmodifiable(value.whereType<String>()) : const [];

  static Future<IndexScopeOptions> load() async =>
      IndexScopeOptions.fromPrefs(await SharedPreferences.getInstance());

  Map<String, List<String>> toChannel() => {
    'sharedRoots': sharedRoots,
    'excludedDirectories': excludedDirectories,
    'excludedExtensions': excludedExtensions,
  };

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setString(_key, jsonEncode(toChannel()))) {
      throw StateError('无法保存索引范围');
    }
  }
}
