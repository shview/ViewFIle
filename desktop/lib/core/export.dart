part of 'index.dart';

/// Pins the current index at invocation and writes every match off the UI isolate.
Future<int> exportSearchCsv(
  DesktopIndex index,
  DesktopSearch request,
  String destination, {
  void Function(int written, int total)? onProgress,
  bool Function()? isCancelled,
}) async {
  _checkCsvCancellation(isCancelled);
  return _writeCsv(
    List<DesktopEntry>.of(index.entries.values, growable: false),
    destination,
    search: request,
    onProgress: onProgress,
    isCancelled: isCancelled,
  );
}

/// Exports all differences in the order presented by the comparison.
Future<int> exportSnapshotDiffCsv(
  List<DesktopChange> changes,
  String destination, {
  void Function(int written, int total)? onProgress,
  bool Function()? isCancelled,
}) async {
  _checkCsvCancellation(isCancelled);
  return _writeCsv(
    List<DesktopChange>.of(changes, growable: false),
    destination,
    onProgress: onProgress,
    isCancelled: isCancelled,
  );
}

class DesktopCsvExportCancelled implements Exception {
  const DesktopCsvExportCancelled();

  @override
  String toString() => '已取消 CSV 导出。';
}

void _checkCsvCancellation(bool Function()? isCancelled) {
  if (isCancelled?.call() == true) throw const DesktopCsvExportCancelled();
}

Future<void> _verifyCsvDestination(File file) async {
  // Dart on Windows can remove a directory link before moving a file.
  final type = await FileSystemEntity.type(file.path, followLinks: false);
  if (type != FileSystemEntityType.notFound &&
      type != FileSystemEntityType.file) {
    throw FileSystemException('目标必须是普通文件。', file.path);
  }
}

Future<int> _writeCsv<T extends Object>(
  List<T> rows,
  String destination, {
  DesktopSearch? search,
  void Function(int written, int total)? onProgress,
  bool Function()? isCancelled,
}) async {
  final queryTime = DateTime.now();
  final target = File(destination).absolute;
  await _verifyCsvDestination(target);
  _checkCsvCancellation(isCancelled);
  final temporary = File(
    '${target.parent.path}${Platform.pathSeparator}'
    '.viewfile-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}.tmp',
  );
  try {
    await temporary.create(exclusive: true);
  } on FileSystemException {
    throw StateError(_csvTargetBlocked);
  }

  final replies = ReceivePort();
  final incoming = StreamIterator<Object?>(replies);
  Isolate? isolate;
  Timer? monitor;
  try {
    isolate = await Isolate.spawn(
      _csvWorker,
      (replies.sendPort, temporary.path, search, queryTime),
      onError: replies.sendPort,
      onExit: replies.sendPort,
      debugName: 'ViewFile CSV export',
    );
    final commands = await _csvMessage(incoming);
    if (commands is! SendPort) throw StateError('无法启动 CSV 导出。');
    for (var offset = 0; offset < rows.length; offset += 4096) {
      _checkCsvCancellation(isCancelled);
      commands.send(rows.sublist(offset, min(offset + 4096, rows.length)));
      if (await _csvMessage(incoming) != 'ready') {
        throw StateError('CSV 导出未收到完整索引。');
      }
    }
    _checkCsvCancellation(isCancelled);
    if (isCancelled != null) {
      monitor = Timer.periodic(const Duration(milliseconds: 100), (timer) {
        if (isCancelled()) {
          timer.cancel();
          commands.send('cancel');
        }
      });
    }
    commands.send('write');
    while (true) {
      final message = await _csvMessage(incoming);
      if (message case ('progress', int finished, int total)) {
        onProgress?.call(finished, total);
      } else if (message case ('done', int total)) {
        _checkCsvCancellation(isCancelled);
        await _verifyCsvDestination(target);
        _checkCsvCancellation(isCancelled);
        try {
          await temporary.rename(target.path);
        } on FileSystemException {
          // Typically open in another program. A rename replaces the old
          // file in one step or not at all, so that file is untouched.
          throw StateError(_csvTargetBlocked);
        }
        return total;
      } else {
        throw StateError('CSV 导出返回了未知状态。');
      }
    }
  } finally {
    monitor?.cancel();
    isolate?.kill(priority: Isolate.immediate);
    await incoming.cancel();
    replies.close();
    // The partial file never takes the target's place.
    if (await temporary.exists()) await temporary.delete();
  }
}

/// Said when the target cannot be written, for example while Excel has it
/// open.
const _csvTargetBlocked = '目标文件被占用或无法写入。';

Future<Object?> _csvMessage(StreamIterator<Object?> incoming) async {
  if (!await incoming.moveNext()) throw StateError('CSV 导出意外中断。');
  final message = incoming.current;
  return switch (message) {
    'cancelled' => throw const DesktopCsvExportCancelled(),
    'writeError' => throw StateError(_csvTargetBlocked),
    ('formatError', String detail) => throw FormatException(detail),
    ('error', String detail) => throw StateError(detail),
    [final error, _] => throw StateError('CSV 导出失败。$error'),
    null => throw StateError('CSV 导出意外中断。'),
    _ => message,
  };
}

typedef _CsvSettings = (SendPort, String, DesktopSearch?, DateTime);

void _csvWorker(_CsvSettings settings) {
  final receiver = ReceivePort();
  settings.$1.send(receiver.sendPort);
  final worker = _DesktopCsvWorker(settings, receiver);
  receiver.listen(worker.receive);
}

class _DesktopCsvWorker {
  _DesktopCsvWorker(this._settings, this._receiver);

  final _CsvSettings _settings;
  final ReceivePort _receiver;
  final _dataset = _DesktopSearchDataset();
  final _differences = <DesktopChange>[];
  bool _cancelled = false;

  void receive(Object? message) {
    switch (message) {
      case final List<DesktopEntry> entries:
        for (final row in entries) {
          _dataset.update(row.id, row);
        }
        _settings.$1.send('ready');
      case final List<DesktopChange> changes:
        _differences.addAll(changes);
        _settings.$1.send('ready');
      case 'write':
        unawaited(_save());
      case 'cancel':
        _cancelled = true;
    }
  }

  Future<void> _save() async {
    final (reply, filename, search, queryTime) = _settings;
    try {
      final Iterable<List<Object?>> rows;
      final int total;
      final String header;
      if (search == null) {
        rows = _differences.map(_diffFields);
        total = _differences.length;
        header = '差异,路径,原类型,新类型,原大小(字节),新大小(字节),原修改时间,新修改时间';
      } else {
        final hits = await _findRows(search, queryTime);
        rows = hits.map(_searchFields);
        total = hits.length;
        header = '名称,路径,类型,大小(字节),修改时间';
      }
      reply.send(('progress', 0, total));
      _checkCsvCancellation(() => _cancelled);
      final file = await File(filename).open(mode: FileMode.writeOnly);
      try {
        await file.writeString('\uFEFF$header\r\n');
        final buffer = StringBuffer();
        var written = 0;
        for (final fields in rows) {
          buffer
            ..write(fields.map(_escapeCsv).join(','))
            ..write('\r\n');
          if (++written % 512 == 0) {
            _checkCsvCancellation(() => _cancelled);
            await file.writeString(buffer.toString());
            buffer.clear();
            if (written % 4096 == 0) reply.send(('progress', written, total));
          }
        }
        _checkCsvCancellation(() => _cancelled);
        if (buffer.isNotEmpty) await file.writeString(buffer.toString());
        await file.flush();
      } finally {
        await file.close();
      }
      reply.send(('progress', total, total));
      reply.send(('done', total));
    } on DesktopCsvExportCancelled {
      reply.send('cancelled');
    } on FormatException catch (error) {
      reply.send(('formatError', error.message));
    } on FileSystemException {
      reply.send('writeError');
    } catch (error) {
      reply.send(('error', error.toString()));
    } finally {
      _receiver.close();
    }
  }

  Future<List<DesktopEntry>> _findRows(
    DesktopSearch search,
    DateTime queryTime,
  ) async {
    final match = _SearchParser(search, queryTime).compile();
    final hits = <DesktopEntry>[];
    final pathKeys = <int, String>{};
    final row = _SearchRow(_dataset);
    var scanned = 0;
    for (final entry in _dataset.scope(search.folderId, search.recursive)) {
      if (++scanned % 32768 == 0) {
        await Future<void>.delayed(Duration.zero);
        _checkCsvCancellation(() => _cancelled);
      }
      row.use(entry);
      if (!match(row)) continue;
      if (search.sort == 'path') pathKeys[entry.id] = row.lowerPath;
      hits.add(entry);
    }
    _checkCsvCancellation(() => _cancelled);
    _sortSearchRows(hits, search, _dataset, pathKeys);
    return hits;
  }

  List<Object?> _searchFields(DesktopEntry entry) => [
    entry.name,
    _dataset.pathOf(entry),
    _csvType(entry),
    entry.size,
    _csvTime(entry),
  ];

  List<Object?> _diffFields(DesktopChange change) => [
    switch (change.kind) {
      'added' => '新增',
      'removed' => '删除',
      _ => '修改',
    },
    change.path,
    _csvType(change.before),
    _csvType(change.after),
    change.before?.size,
    change.after?.size,
    _csvTime(change.before),
    _csvTime(change.after),
  ];
}

String _csvType(DesktopEntry? entry) => entry == null
    ? ''
    : entry.isDirectory
    ? '目录'
    : '文件';

String _csvTime(DesktopEntry? entry) {
  final millis = entry?.mtimeMs;
  if (millis == null || millis == 0) return '';
  if (millis < -8640000000000000 || millis > 8640000000000000) {
    return millis.toString();
  }
  return DateTime.fromMillisecondsSinceEpoch(
    millis,
    isUtc: true,
  ).toIso8601String();
}

final _csvQuote = RegExp(r'[",\r\n]');
final _csvFormula = RegExp(r'^[\s\p{Cc}\p{Cf}]*[=+@-]', unicode: true);

String _escapeCsv(Object? field) {
  final value = switch (field) {
    String text when _csvFormula.hasMatch(text) => "'$text",
    _ => field?.toString() ?? '',
  };
  return _csvQuote.hasMatch(value) ? '"${value.replaceAll('"', '""')}"' : value;
}
