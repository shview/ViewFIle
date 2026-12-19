import 'dart:async';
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
      throw StateError('请选择相同扫描范围的快照。');
    }
    // 以前是 `Isolate.run(() => _compareSnapshots(a, b))`：两份索引会被整体复制进
    // 后台 isolate，44 万条时那是几百 MB 的瞬时开销、界面要顿一下。改成在主 isolate
    // 上分片比对，每 2 万条让出一次事件循环，结果与原来逐行一致。
    return _compareCooperatively(a, b);
  }
}

/// 分片比对：算法与原来的 `_compareSnapshots` 一样（按路径建索引再求差），
/// 只是每处理 [_compareChunk] 条让出一次事件循环，界面不会整段卡住。
Future<List<DesktopChange>> _compareCooperatively(
  DesktopSnapshot a,
  DesktopSnapshot b,
) async {
  final after = <String, DesktopEntry>{};
  var seen = 0;
  for (final row in b.index.entries.values) {
    after[b.index.pathOf(row.id)] = row;
    if (++seen % _compareChunk == 0) await _yield();
  }
  final changes = <DesktopChange>[];
  seen = 0;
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
    if (++seen % _compareChunk == 0) await _yield();
  }
  for (final pair in after.entries) {
    changes.add(DesktopChange('added', pair.key, null, pair.value));
  }
  await _yield();
  return changes..sort((left, right) => left.path.compareTo(right.path));
}

const int _compareChunk = 20000;

Future<void> _yield() => Future<void>.delayed(Duration.zero);

String _sizeText(int bytes) {
  if (bytes >= 1 << 30) {
    return '${(bytes / (1 << 30)).toStringAsFixed(1)} GB';
  }
  if (bytes >= 1 << 20) return '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';
  return '${(bytes / 1024).toStringAsFixed(1)} KB';
}

/// 读之前查体积：文件不存在或读不到时给出比系统异常更明确的中文说明。
Future<int> _lengthOf(String path) async {
  try {
    final file = File(path);
    if (!await file.exists()) throw const FormatException('找不到这份快照文件。');
    return await file.length();
  } on FileSystemException {
    throw const FormatException('无法读取这份快照文件。');
  }
}


/// 打开/导入快照时的取消信号：界面在切换快照、回到实时索引或关闭面板时调用 [cancel]。
///
/// 读取快照是逐行推进的（见 `_readSnapshot`），每一行都会检查这个标记，所以取消
/// 能在几十毫秒内生效；取消后不会留下半份结果——[DesktopSnapshotStore.open] 抛
/// [SnapshotCancelledException]，调用方什么也不拿到。
class SnapshotCancellation {
  final Completer<void> _done = Completer<void>();

  bool get isCancelled => _done.isCompleted;

  void cancel() {
    if (!_done.isCompleted) _done.complete();
  }
}

/// 快照读取的上限。数字的依据（2026-12 实测，不是估计）：
///
/// * 写盘格式是每行 `jsonEncode([id, parentId, name, isDirectory, size, mtimeMs])`：
///   实测 10.0 万行（中文文件名的普通目录树）压成 **1,018,634 字节 = 10.19 字节/行**；
/// * 现网最大的真实索引是主力机上的 **44.3 万条**（手机端日志 `index loaded: 443k`），
///   按 10.19 字节/行约 4.5 MB；手机端报告过的上限规模是 135 万条、约 13.8 MB；
/// * 所以 [maxFileBytes] 定 2 GiB：按实测每行 10 字节算约 2.1 亿行，是现网最大快照的
///   200 倍以上——正常快照永远碰不到，只有陌生或畸形文件才会撞上；
/// * [maxEntries] 定 500 万：约为 44 万条的 11 倍、135 万条的 3.7 倍。内存里每条约
///   120 字节（对象 + Map 槽 + 名字），500 万条约 600 MB，是这台机器能接受的上限；
/// * 压缩文件可以解压出成百上千倍的内容（gzip 炸弹），所以解压流上另有两道闸：
///   单行 [maxLineChars] 8 Mi 字符（正常一行 60–120 字符），以及解压后累计
///   [maxDecodedChars] 约 10 亿字符（500 万行 × 约 120 字符 ≈ 6 亿，留 1.8 倍余量）。
class SnapshotLimits {
  const SnapshotLimits({
    this.maxFileBytes = 2 << 30,
    this.maxEntries = 5000000,
    this.maxLineChars = 8 << 20,
    this.maxDecodedChars = 1 << 30,
  });

  /// 磁盘上 `.vfsnap` 文件的字节上限（压缩后的体积）。
  final int maxFileBytes;

  /// 条目数上限：这是内存的真正约束（每条约 120 字节）。
  final int maxEntries;

  /// 单行字符数上限：一条正常的条目行只有 40–120 字符。
  final int maxLineChars;

  /// 解压后累计字符数上限：防止压缩文件解压出远超其体积的内容。
  final int maxDecodedChars;
}

/// 快照超过上限：明确告诉用户是哪个维度超了、上限是多少，不进入解析。
class SnapshotTooLargeException implements Exception {
  const SnapshotTooLargeException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 用户取消了打开/导入快照。
class SnapshotCancelledException implements Exception {
  const SnapshotCancelledException();

  @override
  String toString() => '已取消打开快照。';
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
  DesktopSnapshotStore({
    String? directory,
    this.limits = const SnapshotLimits(),
  }) : _root = directory ?? _defaultDirectory();
  final String _root;

  /// 读快照时的上限；测试用它把上限调到很小。
  final SnapshotLimits limits;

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
        // 头部行也要先查体积：几 GB 的陌生文件不该在这条列表里被解压。
        if (await entity.length() > limits.maxFileBytes) continue;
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

  /// 读一份快照。给了 [cancellation] 就在主 isolate 上逐行推进（每行都检查取消，
  /// 每一行都会让出事件循环），没给就放到后台 isolate 里读、界面完全不参与。
  ///
  /// 体积在解析之前先查一次：超限直接给出明确的错误，不分配大缓冲、也不解压。
  Future<DesktopSnapshot> open(
    String path, {
    SnapshotCancellation? cancellation,
  }) async {
    // 先看取消：已经作废的请求连文件都不该去碰。
    if (cancellation?.isCancelled ?? false) {
      throw const SnapshotCancelledException();
    }
    final length = await _lengthOf(path);
    if (length > limits.maxFileBytes) {
      throw SnapshotTooLargeException(
        '快照文件 ${_sizeText(length)} 超过上限 ${_sizeText(limits.maxFileBytes)}，已拒绝读取。',
      );
    }
    if (cancellation?.isCancelled ?? false) {
      throw const SnapshotCancelledException();
    }
    if (cancellation == null) return Isolate.run(() => _readSnapshot(path, limits));
    return _readSnapshot(
      path,
      limits,
      () => cancellation.isCancelled,
    );
  }

  Future<DesktopSnapshotSummary> importFile(
    String path, {
    SnapshotCancellation? cancellation,
  }) async {
    final data = await open(path, cancellation: cancellation);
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

Future<DesktopSnapshot> _readSnapshot(
  String path,
  SnapshotLimits limits, [
  bool Function()? isCancelled,
]) async {
  DesktopSnapshotSummary? summary;
  final rows = <int, DesktopEntry>{};
  final parentIds = <String, int>{'/': 0};
  var actual = 0;
  var bytes = 0;
  var decoded = 0;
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
    // 每一行都查一次：小对象的判断，成本可以忽略，取消才能在行之间立刻生效。
    if (isCancelled?.call() ?? false) throw const SnapshotCancelledException();
    decoded += line.length;
    if (line.length > limits.maxLineChars) {
      throw SnapshotTooLargeException(
        '快照里有一行 ${line.length} 个字符，超过上限 ${limits.maxLineChars}，已停止读取。',
      );
    }
    if (decoded > limits.maxDecodedChars) {
      throw SnapshotTooLargeException(
        '快照解压后超过 ${limits.maxDecodedChars} 个字符，已停止读取。',
      );
    }
    final data = jsonDecode(line);
    if (summary == null) {
      final header = _object(data);
      final headerSummary = _summary(path, header);
      summary = headerSummary;
      if (headerSummary.entries > limits.maxEntries) {
        throw SnapshotTooLargeException(
          '快照声明 ${headerSummary.entries} 个条目，超过上限 ${limits.maxEntries}，已拒绝读取。',
        );
      }
      legacy = header['version'] == 1;
      epoch = header['epoch'] as String? ?? 'legacy-snapshot';
      revision = header['revision'] as int? ?? 0;
      continue;
    }
    if (++actual > summary.entries) throw const FormatException('快照的条目数有误。');
    if (actual > limits.maxEntries) {
      throw SnapshotTooLargeException(
        '快照条目数超过上限 ${limits.maxEntries}，已停止读取。',
      );
    }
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
