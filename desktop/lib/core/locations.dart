import 'dart:convert';
import 'dart:io';
import 'dart:math';

class DesktopLocationStore {
  DesktopLocationStore(String directory)
    : _file = File('$directory${Platform.pathSeparator}Locations.json');

  final File _file;

  Future<Map<String, List<String>>> load() async {
    if (!await _file.exists()) return {};
    final raw = jsonDecode(await _file.readAsString());
    if (raw is! Map<String, dynamic>) {
      throw const FormatException('固定目录格式有误。');
    }
    return {
      for (final MapEntry(:key, :value) in raw.entries)
        if (value is List<Object?>)
          key: value
              .whereType<String>()
              .where((path) => path.startsWith('/'))
              .toSet()
              .toList(),
    };
  }

  Future<Map<String, List<String>>> setPinned(
    String scope,
    String path,
    bool pinned,
  ) async {
    final locations = await load();
    final paths = locations.putIfAbsent(scope, () => []);
    if (pinned ? paths.contains(path) : !paths.contains(path)) return locations;
    if (pinned) {
      paths.add(path);
    } else {
      paths.remove(path);
      if (paths.isEmpty) locations.remove(scope);
    }

    await _file.parent.create(recursive: true);
    final temp = File('${_file.path}.${Random.secure().nextInt(1 << 30)}.tmp');
    try {
      await temp.writeAsString(jsonEncode(locations), flush: true);
      await temp.rename(_file.path);
      return locations;
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }
}

String? indexedAbsolutePath(String input) {
  final path = input.trimLeft();
  if (!path.startsWith('/') || path.contains('\u0000')) return null;
  final parts = <String>[];
  for (final segment in path.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (parts.isNotEmpty) parts.removeLast();
    } else {
      parts.add(segment);
    }
  }
  return '/${parts.join('/')}';
}

/// Stores paths because a fresh index can assign different IDs to directories.
class LocationHistory {
  final _paths = <String>[];
  int _position = -1;

  String? get current => _position < 0 ? null : _paths[_position];

  void visit(String path) {
    if (current == path) return;
    _paths.removeRange(_position + 1, _paths.length);
    _paths.add(path);
    if (_paths.length > 80) _paths.removeAt(0);
    _position = _paths.length - 1;
  }

  int? adjacent(int step, int? Function(String) resolve, {bool move = false}) {
    for (var i = _position + step; i >= 0 && i < _paths.length; i += step) {
      if (_paths[i] == current) continue;
      final directory = resolve(_paths[i]);
      if (directory == null) continue;
      if (move) _position = i;
      return directory;
    }
    return null;
  }
}
