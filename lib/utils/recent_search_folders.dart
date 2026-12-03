import 'package:shared_preferences/shared_preferences.dart';

import 'archive_support.dart';

class RecentSearchFolders {
  static const _key = 'recentSearchFolders';
  static const _limit = 12;

  static bool isFolderPath(String path) =>
      path.startsWith('/') && !VFArchives.isVirtual(path);

  static String? parentOf(String path) {
    if (!isFolderPath(path) || path == '/') return null;
    final split = path.lastIndexOf('/');
    return split == 0 ? '/' : path.substring(0, split);
  }

  static String nameOf(String path) =>
      path == '/' ? path : path.substring(path.lastIndexOf('/') + 1);

  static Future<List<String>> load() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_key) ?? const [])
        .where(isFolderPath)
        .take(_limit)
        .toList();
  }

  static Future<void> remember(String path) async {
    if (!isFolderPath(path)) return;
    final prefs = await SharedPreferences.getInstance();
    final old = prefs.getStringList(_key) ?? const <String>[];
    final paths = {path, ...old.where(isFolderPath)}.take(_limit).toList();
    await prefs.setStringList(_key, paths);
  }
}
