import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'adb.dart';
import 'index.dart';

class DesktopSnapshotSummary {
  const DesktopSnapshotSummary({
    required this.path,
    required this.name,
    required this.serial,
    required this.model,
    required this.created,
    required this.entries,
    required this.bytes,
    this.rootPath = '/',
  });

  final String path;
  final String name;
  final String serial;
  final String model;
  final DateTime created;
  final int entries;
  final int bytes;
  final String rootPath;
}

class DesktopChange {
  const DesktopChange(this.kind, this.path, this.before, this.after);
  final String kind;
  final String path;
  final DesktopEntry? before;
  final DesktopEntry? after;
}

class DesktopSnapshot {
  const DesktopSnapshot(this.summary, this.index);
  final DesktopSnapshotSummary summary;
  final DesktopIndex index;

  static Future<List<DesktopChange>> compare(
    DesktopSnapshot a,
    DesktopSnapshot b,
  ) async {
    if (a.summary.serial != b.summary.serial) {
      throw StateError('请选择同一台设备的快照。');
    }
    if (a.summary.rootPath != b.summary.rootPath) {
      throw StateError('请选择扫描范围相同的快照。');
    }
    return Isolate.run(() => _compareSnapshots(a, b));
  }
}

List<DesktopChange> _compareSnapshots(DesktopSnapshot a, DesktopSnapshot b) {
  final after = <String, DesktopEntry>{
    for (final row in b.index.entries.values) b.index.pathOf(row.id): row,
  };
  final changes = <DesktopChange>[];
  for (final row in a.index.entries.values) {
    final path = a.index.pathOf(row.id);
    final updated = after.remove(path);
    if (updated == null) {
      changes.add(DesktopChange('removed', path, row, null));
    } else if (row.isDirectory != updated.isDirectory ||
        row.size != updated.size ||
        row.mtimeMs != updated.mtimeMs) {
      changes.add(DesktopChange('changed', path, row, updated));
    }
  }
  for (final pair in after.entries) {
    changes.add(DesktopChange('added', pair.key, null, pair.value));
  }
  return changes..sort((left, right) => left.path.compareTo(right.path));
}

class DesktopBookmark {
  const DesktopBookmark({
    required this.name,
    this.query = '',
    this.path = '/',
    this.recursive = true,
    this.type = 'all',
    this.minimumBytes = 0,
    this.maximumBytes,
    this.fromMs,
    this.beforeMs,
    this.category,
    this.caseSensitive = false,
    this.showHidden = false,
    this.sort = 'name',
    this.descending,
    this.target = 'name',
  });

  final String name;
  final String query;
  final String path;
  final bool recursive;
  final String type;
  final int minimumBytes;
  final int? maximumBytes;
  final int? fromMs;
  final int? beforeMs;
  final String? category;
  final bool caseSensitive;
  final bool showHidden;
  final String sort;
  final bool? descending;
  final String target;

  Map<String, Object> toJson() => {
    'name': name,
    'query': query,
    'path': path,
    'recursive': recursive,
    'type': type,
    'minimumBytes': minimumBytes,
    'maximumBytes': ?maximumBytes,
    'fromMs': ?fromMs,
    'beforeMs': ?beforeMs,
    'category': ?category,
    'caseSensitive': caseSensitive,
    'showHidden': showHidden,
    'sort': sort,
    'descending': ?descending,
    'target': target,
  };

  factory DesktopBookmark.fromJson(Map<String, dynamic> data) {
    return DesktopBookmark(
      name: data['name'] as String,
      query: data['query'] as String? ?? '',
      path: data['path'] as String? ?? data['folder'] as String? ?? '/',
      recursive: data['recursive'] as bool? ?? true,
      type: data['type'] as String? ?? 'all',
      minimumBytes:
          data['minimumBytes'] as int? ??
          _legacySize(data['size'] as String? ?? ''),
      maximumBytes: data['maximumBytes'] as int?,
      fromMs: data['fromMs'] as int?,
      beforeMs: data['beforeMs'] as int?,
      category: data['category'] as String?,
      caseSensitive: data['caseSensitive'] as bool? ?? false,
      showHidden: data['showHidden'] as bool? ?? true,
      sort: data['sort'] as String? ?? 'name',
      descending: data['descending'] as bool?,
      target: data['target'] as String? ?? 'path',
    );
  }

  static int _legacySize(String value) {
    final input = RegExp(
      r'^\s*(\d+(?:\.\d+)?)\s*([kmgt]?(?:i?b)?)\s*$',
      caseSensitive: false,
    ).firstMatch(value);
    if (input == null) return 0;
    final power =
        ['k', 'm', 'g', 't'].indexWhere(
          (suffix) => input.group(2)!.toLowerCase().startsWith(suffix),
        ) +
        1;
    return (double.parse(input.group(1)!) * pow(1024, power)).ceil();
  }
}

class DesktopSnapshotStore {
  DesktopSnapshotStore({String? directory})
    : _root = directory ?? _defaultDirectory();
  final String _root;
  String get settingsDirectory => _root;
  String get _history => _join(_root, 'Snapshots');
  String get _bookmarks => _join(_root, 'Searches.json');
  String get _appearance => _join(_root, 'Appearance.json');

  static String _defaultDirectory() {
    final env = Platform.environment;
    return _join(
      env['LOCALAPPDATA'] ??
          env['XDG_DATA_HOME'] ??
          env['HOME'] ??
          Directory.systemTemp.path,
      'ViewFile Desktop',
    );
  }

  Future<List<DesktopSnapshotSummary>> list() async {
    final folder = Directory(_history);
    if (!await folder.exists()) return [];
    final summaries = <DesktopSnapshotSummary>[];
    await for (final entity in folder.list(followLinks: false)) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.vfsnap')) {
        continue;
      }
      try {
        final first = await _lines(entity.path).first;
        summaries.add(_summary(entity.path, _object(jsonDecode(first))));
      } catch (_) {
        // An empty, truncated or foreign file must not hide the other
        // snapshots. A cut-off gzip stream fails outside the typed errors.
        continue;
      }
    }
    return summaries..sort((a, b) => b.created.compareTo(a.created));
  }

  Future<DesktopSnapshotSummary> save(
    DesktopIndex index,
    DesktopDevice device, {
    String? name,
  }) async {
    final created = DateTime.now().toUtc();
    final path = _join(
      _history,
      '${created.microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 30)}.vfsnap',
    );
    // The live model can be updated during disk I/O. Keep immutable rows from
    // this generation before yielding to the event loop.
    final entries = index.entries.values.toList(growable: false);
    final epoch = index.epoch;
    final revision = index.revision;
    return _saveIsolated(
      path,
      name ?? device.model,
      device.serial,
      device.model,
      created,
      epoch,
      revision,
      entries,
    );
  }

  Future<DesktopSnapshot> open(String path) =>
      Isolate.run(() => _readSnapshot(path));

  Future<DesktopSnapshotSummary> importFile(String path) async {
    final data = await open(path);
    final directory = Directory(_history);
    await directory.create(recursive: true);
    final source = File(path);
    if (source.absolute.parent.path == directory.absolute.path) {
      return data.summary;
    }
    final output = _join(
      _history,
      '${data.summary.created.microsecondsSinceEpoch}-import-${Random.secure().nextInt(1 << 30)}.vfsnap',
    );
    final temp = '$output.tmp';
    try {
      await source.copy(temp);
      await File(temp).rename(output);
      return DesktopSnapshotSummary(
        path: output,
        name: data.summary.name,
        serial: data.summary.serial,
        model: data.summary.model,
        created: data.summary.created,
        entries: data.summary.entries,
        bytes: data.summary.bytes,
        rootPath: data.summary.rootPath,
      );
    } finally {
      if (await File(temp).exists()) await File(temp).delete();
    }
  }

  Future<List<DesktopBookmark>> loadBookmarks() async {
    final file = File(_bookmarks);
    if (!await file.exists()) return [];
    final data = jsonDecode(await file.readAsString());
    if (data is! List<Object?>) throw const FormatException('搜索书签格式有误。');
    return data.map((row) => DesktopBookmark.fromJson(_object(row))).toList();
  }

  Future<void> saveBookmarks(List<DesktopBookmark> bookmarks) =>
      _writeSetting(_bookmarks, bookmarks.map((row) => row.toJson()).toList());

  Future<String?> loadAppearance() async {
    final file = File(_appearance);
    if (!await file.exists()) return null;
    final value = jsonDecode(await file.readAsString());
    return value is String && const {'system', 'light', 'dark'}.contains(value)
        ? value
        : null;
  }

  Future<void> saveAppearance(String value) {
    if (!const {'system', 'light', 'dark'}.contains(value)) {
      throw ArgumentError.value(value, 'value', '未知显示主题');
    }
    return _writeSetting(_appearance, value);
  }

  Future<void> _writeSetting(String target, Object value) async {
    await Directory(_root).create(recursive: true);
    final path = '$target.${Random.secure().nextInt(1 << 30)}.tmp';
    final file = File(path);
    try {
      await file.writeAsString(jsonEncode(value));
      await file.rename(target);
    } finally {
      if (await file.exists()) await file.delete();
    }
  }
}

String _join(String base, String child) =>
    '$base${Platform.pathSeparator}$child';

Stream<String> _lines(String path) => File(path)
    .openRead()
    .transform(gzip.decoder)
    .transform(utf8.decoder)
    .transform(const LineSplitter());

Map<String, dynamic> _object(Object? input) {
  if (input is! Map<String, dynamic>) throw const FormatException('快照格式有误。');
  return input;
}

DesktopSnapshotSummary _summary(String path, Map<String, dynamic> header) {
  final legacy = header['version'] == 1 && header['scope'] is Map;
  final created = DateTime.tryParse(header['created'] as String? ?? '');
  if ((!legacy && header['version'] != 2) ||
      created == null ||
      header['entries'] is! int ||
      (header['entries'] as int) < 0 ||
      header['bytes'] is! int ||
      (header['bytes'] as int) < 0 ||
      header['serial'] is! String) {
    throw const FormatException('快照标头或版本有误。');
  }
  return DesktopSnapshotSummary(
    path: path,
    name: header['name'] as String? ?? '手机快照',
    serial: header['serial'] as String,
    model: header['model'] as String? ?? '安卓设备',
    created: created,
    entries: header['entries'] as int,
    bytes: header['bytes'] as int,
    rootPath: legacy ? (_object(header['scope'])['root'] as String) : '/',
  );
}

Future<DesktopSnapshotSummary> _saveIsolated(
  String path,
  String name,
  String serial,
  String model,
  DateTime created,
  String epoch,
  int revision,
  List<DesktopEntry> entries,
) {
  return Isolate.run(() async {
    var bytes = 0;
    for (final row in entries) {
      if (!row.isDirectory) bytes += row.size;
    }
    final summary = DesktopSnapshotSummary(
      path: path,
      name: name,
      serial: serial,
      model: model,
      created: created,
      entries: entries.length,
      bytes: bytes,
    );
    Iterable<String> encode() sync* {
      yield '${jsonEncode({'version': 2, 'name': name, 'serial': serial, 'model': model, 'created': created.toIso8601String(), 'epoch': epoch, 'revision': revision, 'entries': entries.length, 'bytes': bytes})}\n';
      for (final row in entries) {
        yield '${jsonEncode(row.toRecord())}\n';
      }
    }

    final file = File('$path.tmp');
    await file.parent.create(recursive: true);
    try {
      await Stream<String>.fromIterable(
        encode(),
      ).transform(utf8.encoder).transform(gzip.encoder).pipe(file.openWrite());
      await file.rename(path);
    } finally {
      if (await file.exists()) await file.delete();
    }
    return summary;
  });
}

Future<DesktopSnapshot> _readSnapshot(String path) async {
  DesktopSnapshotSummary? summary;
  final rows = <int, DesktopEntry>{};
  final parentIds = <String, int>{'/': 0};
  var actual = 0;
  var bytes = 0;
  var legacy = false;
  var epoch = '';
  var revision = 0;
  int parentIdOf(String path) {
    if (parentIds[path] case final existing?) return existing;
    final slash = path.lastIndexOf('/');
    if (slash < 0) throw const FormatException('快照包含无效路径。');
    final parent = parentIdOf(slash == 0 ? '/' : path.substring(0, slash));
    final id = rows.length + 1;
    parentIds[path] = id;
    rows[id] = DesktopEntry.fromRecord([
      id,
      parent,
      path.substring(slash + 1),
      true,
      0,
      0,
    ]);
    return id;
  }

  await for (final line in _lines(path)) {
    final data = jsonDecode(line);
    if (summary == null) {
      final header = _object(data);
      summary = _summary(path, header);
      legacy = header['version'] == 1;
      epoch = header['epoch'] as String? ?? 'legacy-snapshot';
      revision = header['revision'] as int? ?? 0;
      continue;
    }
    if (++actual > summary.entries) throw const FormatException('快照的条目数有误。');
    if (!legacy) {
      if (data is! List<Object?>) throw const FormatException('快照条目格式有误。');
      final row = DesktopEntry.fromRecord(data);
      if (rows.containsKey(row.id)) throw const FormatException('快照包含重复条目。');
      rows[row.id] = row;
      bytes += row.size;
      continue;
    }
    final old = _object(data);
    final fullPath = old['path'] as String;
    final root = summary.rootPath;
    if (!fullPath.startsWith('/') ||
        (root != '/' && fullPath != root && !fullPath.startsWith('$root/'))) {
      throw const FormatException('快照包含范围之外的路径。');
    }
    if (fullPath == '/') continue;
    final slash = fullPath.lastIndexOf('/');
    final parentId = parentIdOf(
      slash == 0 ? '/' : fullPath.substring(0, slash),
    );
    final id = rows.length + 1;
    final row = DesktopEntry.fromRecord([
      id,
      parentId,
      fullPath.substring(slash + 1),
      old['directory'],
      old['bytes'],
      (old['modified'] as int) * 1000,
    ]);
    rows[id] = row;
    if (row.isDirectory) parentIds[fullPath] = id;
    bytes += row.size;
  }
  if (summary == null || actual != summary.entries || bytes != summary.bytes) {
    throw const FormatException('快照缺失或条目总数不符。');
  }
  return DesktopSnapshot(summary, DesktopIndex(epoch, revision, rows));
}
