part of 'index.dart';

final _searchWorkers = Expando<_DesktopSearchClient>();

class DesktopSearchResult {
  const DesktopSearchResult({
    required this.total,
    required this.offset,
    required this.rows,
    this.cancelled = false,
    this.stale = false,
  });

  const DesktopSearchResult._cancelled()
    : total = 0,
      offset = 0,
      rows = const [],
      stale = false,
      cancelled = true;

  final int total;
  final int offset;
  final List<DesktopEntry> rows;
  final bool cancelled;
  final bool stale;
  bool get hasMore => !cancelled && !stale && offset + rows.length < total;
}

class _DesktopSearchClient {
  Isolate? _isolate;
  ReceivePort? _receiver;
  SendPort? _commands;
  Future<void>? _starting;
  Completer<SendPort>? _connection;
  int _serial = 0;
  bool _seeded = false;
  bool _disposed = false;
  (int, int, int, Completer<DesktopSearchResult>)? _pending;

  // Read replies on the UI isolate, but keep only a weak link to the index.
  // An active worker is therefore never part of a snapshot sent to an isolate.
  WeakReference<DesktopIndex>? _index;

  Future<DesktopSearchResult> request(
    DesktopIndex index,
    DesktopSearch search,
    int offset,
    int limit,
  ) {
    _index ??= WeakReference(index);
    _cancelPending();
    final id = ++_serial;
    final revision = index.contentRevision;
    final response = Completer<DesktopSearchResult>();
    _pending = (id, revision, offset, response);
    unawaited(_submit(index, id, search, offset, limit));
    return response.future;
  }

  Future<void> _submit(
    DesktopIndex index,
    int id,
    DesktopSearch search,
    int offset,
    int limit,
  ) async {
    try {
      await (_starting ??= _start(index));
      if (_pending?.$1 != id || _disposed) return;
      final revision = index.contentRevision;
      _pending = (id, revision, offset, _pending!.$4);
      _commands!.send(('query', id, revision, search, offset, limit));
    } catch (error, trace) {
      final pending = _pending;
      if (pending?.$1 == id) {
        _pending = null;
        pending!.$4.completeError(error, trace);
      }
      if (identical(_searchWorkers[index], this)) index.disposeSearch();
    }
  }

  bool get isAlive => !_disposed;

  Future<void> _start(DesktopIndex index) async {
    final receiver = _receiver = ReceivePort();
    final connection = _connection = Completer<SendPort>();
    receiver.listen(_receive);
    final isolate = await Isolate.spawn(
      _runDesktopSearch,
      receiver.sendPort,
      onExit: receiver.sendPort,
      onError: receiver.sendPort,
      debugName: 'ViewFile desktop search',
    );
    if (_disposed) {
      isolate.kill(priority: Isolate.immediate);
      return;
    }
    _isolate = isolate;
    final port = await connection.future;
    if (_disposed) return;
    _commands = port;

    // Limit each synchronous send/copy so the UI can keep accepting keys while
    // a newly opened index is seeded. Later queries send only filters and IDs.
    while (!_disposed) {
      final revision = index.contentRevision;
      port.send(('seed', revision));
      final cursor = index._rows.values.iterator;
      var hasNext = true;
      while (hasNext && !_disposed && revision == index.contentRevision) {
        final batch = <DesktopEntry>[];
        while (batch.length < 4096 && (hasNext = cursor.moveNext())) {
          batch.add(cursor.current);
        }
        if (batch.isNotEmpty) port.send(('rows', batch));
        if (hasNext) await Future<void>.delayed(Duration.zero);
      }
      if (!_disposed && index.contentRevision == revision) {
        _seeded = true;
        port.send(('ready', revision));
        return;
      }
    }
  }

  void apply(int revision, Map<int, DesktopEntry?> changes) {
    if (_seeded && !_disposed) _commands!.send(('delta', revision, changes));
  }

  void _receive(Object? message) {
    switch (message) {
      case final SendPort port:
        final connection = _connection;
        if (connection != null && !connection.isCompleted) {
          connection.complete(port);
        }
      case (
        'page',
        int id,
        int revision,
        int total,
        final List<DesktopEntry> rows,
      ):
        final current = _pending;
        if (current?.$1 != id) return;
        final index = _index?.target;
        if (index == null || revision < current!.$2) {
          _cancelPending();
          return;
        }
        final stale = index.contentRevision != revision;
        _pending = null;
        current.$4.complete(
          DesktopSearchResult(
            total: total,
            offset: current.$3,
            stale: stale,
            rows: [
              for (final old in rows)
                if (index.entries[old.id] case final now?)
                  if (!stale ||
                      (old.parentId == now.parentId &&
                          old.name == now.name &&
                          old.isDirectory == now.isDirectory))
                    now,
            ],
          ),
        );
      case ('error', int id, String problem):
        final current = _pending;
        if (current?.$1 != id) return;
        _pending = null;
        current!.$4.completeError(FormatException(problem));
      case ('cancelled', int id):
        if (_pending?.$1 == id) _cancelPending();
      case null || List<Object?>():
        final current = _pending;
        _pending = null;
        if (current != null) {
          current.$4.completeError(StateError('搜索后台已停止，请重新搜索。'));
        }
        dispose();
    }
  }

  void _cancelPending() {
    final current = _pending;
    _pending = null;
    if (current != null) {
      current.$4.complete(const DesktopSearchResult._cancelled());
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelPending();
    final connection = _connection;
    if (connection != null && !connection.isCompleted) {
      // _start checks the disposed flag again after unblocking the handshake.
      final port = ReceivePort();
      connection.complete(port.sendPort);
      port.close();
    }
    _receiver?.close();
    _isolate?.kill(priority: Isolate.immediate);
  }
}

void _runDesktopSearch(SendPort replies) {
  final receiver = ReceivePort();
  replies.send(receiver.sendPort);
  final server = _DesktopSearchServer(replies);
  receiver.listen(server.receive);
}

class _DesktopSearchDataset {
  final rows = <int, DesktopEntry>{};
  final _children = <int, Set<int>>{};
  final _foldedNames = <String, String>{};
  final _folderPaths = <int, String>{0: ''};
  final _foldedFolders = <int, String>{0: ''};

  void update(int id, DesktopEntry? row) {
    final previous = rows[id];
    if (previous != null && previous.parentId != row?.parentId) {
      final children = _children[previous.parentId]!;
      children.remove(id);
      if (children.isEmpty) _children.remove(previous.parentId);
    }
    if (row == null) {
      rows.remove(id);
      return;
    }
    rows[id] = row;
    if (previous?.parentId != row.parentId) {
      (_children[row.parentId] ??= <int>{}).add(id);
    }
  }

  String lowerName(String name) {
    final cached = _foldedNames[name];
    if (cached != null) return cached;
    final folded = name.toLowerCase();
    if (_foldedNames.length < 120000) _foldedNames[name] = folded;
    return folded;
  }

  void invalidatePaths() {
    _folderPaths
      ..clear()
      ..[0] = '';
    _foldedFolders
      ..clear()
      ..[0] = '';
  }

  String folderPath(int folder) {
    final cached = _folderPaths[folder];
    if (cached != null) return cached;
    final pending = <DesktopEntry>[];
    while (!_folderPaths.containsKey(folder)) {
      final row = rows[folder]!;
      pending.add(row);
      folder = row.parentId;
    }
    var parent = _folderPaths[folder]!;
    for (final row in pending.reversed) {
      parent = _folderPaths[row.id] = '$parent/${row.name}';
    }
    return parent;
  }

  String foldedFolderPath(int folder) => _foldedFolders.putIfAbsent(
    folder,
    () => folderPath(folder).toLowerCase(),
  );
  Iterable<DesktopEntry> scope(int folder, bool recursive) sync* {
    if (folder == 0 && recursive) {
      yield* rows.values;
      return;
    }
    if (folder != 0 && rows[folder]?.isDirectory != true) return;
    final pending = <int>[folder];
    while (pending.isNotEmpty) {
      final ids = _children[pending.removeLast()];
      if (ids == null) continue;
      for (final id in ids) {
        final row = rows[id]!;
        yield row;
        if (recursive && row.isDirectory) pending.add(id);
      }
    }
  }

  String pathOf(DesktopEntry row) => '${folderPath(row.parentId)}/${row.name}';
}

typedef _SearchJob = (int, int, DesktopSearch, int, int);

class _DesktopSearchServer {
  _DesktopSearchServer(this.replies);
  final SendPort replies;
  var _dataset = _DesktopSearchDataset();
  int _revision = -1;
  int? _wanted;
  _SearchJob? _queued;
  final _updates = <(int, Map<int, DesktopEntry?>)>[];
  bool _busy = false;
  Completer<void>? _idleWaiters;
  (Object, List<DesktopEntry>)? _cache;
  (bool, List<int>)? _nameOrder;

  void receive(Object? message) {
    switch (message) {
      case ('seed', int _):
        _dataset = _DesktopSearchDataset();
        _reset();
      case ('rows', final List<DesktopEntry> rows):
        for (final row in rows) {
          _dataset.update(row.id, row);
        }
      case ('ready', int revision):
        _revision = revision;
        unawaited(_warmUp(_dataset, revision));
      case ('delta', int revision, final Map<int, DesktopEntry?> delta):
        _updates.add((revision, delta));
        if (!_busy) _applyUpdates();
      case (
        'query',
        int id,
        int revision,
        DesktopSearch query,
        int offset,
        int limit,
      ):
        if (revision != (_updates.lastOrNull?.$1 ?? _revision)) {
          replies.send(('cancelled', id));
          return;
        }
        if (_queued case (int previous, _, _, _, _)) {
          replies.send(('cancelled', previous));
        }
        _queued = (id, revision, query, offset, limit);
        _wanted = id;
        if (!_busy) unawaited(_pump());
    }
  }

  void _reset() {
    _revision = -1;
    _updates.clear();
    _cache = null;
    _nameOrder = null;
    _wanted = null;
    if (_queued case (int id, _, _, _, _)) {
      replies.send(('cancelled', id));
      _queued = null;
    }
  }

  void _applyUpdates() {
    for (final (revision, delta) in _updates) {
      _cache = null;
      var nameOrderChanged = false;
      var folderPathsChanged = false;
      for (final change in delta.entries) {
        final previous = _dataset.rows[change.key];
        final next = change.value;
        nameOrderChanged |= previous?.name != next?.name;
        if (previous?.isDirectory == true || next?.isDirectory == true) {
          folderPathsChanged |=
              previous?.name != next?.name ||
              previous?.parentId != next?.parentId ||
              previous?.isDirectory != next?.isDirectory;
        }
        _dataset.update(change.key, next);
      }
      if (nameOrderChanged) _nameOrder = null;
      if (folderPathsChanged) _dataset.invalidatePaths();
      _revision = revision;
    }
    _updates.clear();
  }

  Future<void> _pump() async {
    _busy = true;
    try {
      while (true) {
        _applyUpdates();
        final queued = _queued;
        if (queued == null) break;
        _queued = null;
        final (id, _, search, offset, limit) = queued;
        final job = (id, _revision, search, offset, limit);
        try {
          await _search(job);
        } on FormatException catch (error) {
          replies.send(('error', job.$1, error.message));
        }
      }
    } finally {
      _busy = false;
      _idleWaiters?.complete();
      _idleWaiters = null;
    }
  }

  /// 排队的查询都处理完之后再继续；闲着的时候就是下一个事件循环。
  Future<void> _whenIdle() {
    if (!_busy && _queued == null) return Future<void>.value();
    return (_idleWaiters ??= Completer<void>()).future;
  }

  /// 预排每个小步之后让出到事件队列：已经在路上的查询先被处理，
  /// 有查询排队或正在处理时等它结束。不能用已完成的 Future——那样续体走微任务，
  /// 会抢在查询消息前面把整段预排跑完。
  Future<void> _yieldToQueries() async {
    await Future<void>.delayed(Duration.zero);
    if (_busy || _queued != null) await _whenIdle();
  }

  /// 索引到了就在后台把全局名称顺序排好：否则第一条范围大的搜索要把全部条目现排一次
  /// （三十多万行约 1.5 秒）。有查询就让路，处理完再续上；数据换了或者顺序已经
  /// 有人排好就停。小索引第一次搜索本来就快，不值得。
  Future<void> _warmUp(_DesktopSearchDataset dataset, int revision) async {
    if (dataset.rows.length < 50000) return;
    var seen = 0;
    for (final row in dataset.rows.values) {
      dataset.lowerName(row.name);
      if (++seen % 32768 == 0) {
        await _yieldToQueries();
        if (!identical(dataset, _dataset) || _revision != revision) return;
      }
    }
    await _yieldToQueries();
    if (!identical(dataset, _dataset) ||
        _revision != revision ||
        _nameOrder != null) {
      return;
    }
    final all = dataset.rows.values.toList(growable: false);
    _sortRowsByName(all, dataset, descending: false, foldersFirst: false);
    _nameOrder = (false, [for (final row in all) row.id]);
  }

  Future<void> _search(_SearchJob job) async {
    final (id, revision, request, offset, limit) = job;
    final now = DateTime.now();
    final key = (request._key, now.year, now.month, now.day);
    final cached = _cache;
    final List<DesktopEntry> hits;
    if (cached != null && cached.$1 == key) {
      hits = cached.$2;
    } else {
      final match = _SearchParser(request, now).compile();
      final dataset = _dataset;
      final row = _SearchRow(dataset);
      hits = <DesktopEntry>[];
      final pathKeys = <int, String>{};
      final globalNames =
          request.folderId == 0 &&
          request.recursive &&
          request.sort == 'name' &&
          !_plainBrowse(request);
      final descending = request.descending ?? false;
      final ordered = globalNames ? _nameOrder : null;
      final source = ordered == null
          ? dataset.scope(request.folderId, request.recursive)
          : (ordered.$1 == descending ? ordered.$2 : ordered.$2.reversed).map(
              (id) => dataset.rows[id]!,
            );
      var visited = 0;
      for (final entry in source) {
        if (++visited % 32768 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (_wanted != id || _revision != revision) return;
        }
        row.use(entry);
        if (!match(row)) continue;
        if (request.sort == 'path') pathKeys[entry.id] = row.lowerPath;
        hits.add(entry);
      }
      if (ordered == null) {
        await Future<void>.delayed(Duration.zero);
        if (_wanted != id || _revision != revision) return;
        // A dense first search establishes a reusable name order across all
        // later terms. Narrow first queries sort just the hits immediately.
        if (globalNames &&
            hits.length >= 50000 &&
            hits.length * 2 >= dataset.rows.length) {
          final all = hits.length == dataset.rows.length
              ? hits
              : dataset.rows.values.toList(growable: false);
          _sortSearchRows(all, request, dataset, pathKeys);
          if (!identical(all, hits)) {
            hits.clear();
            for (final entry in all) {
              row.use(entry);
              if (match(row)) hits.add(entry);
            }
          }
          _nameOrder = (descending, [for (final row in all) row.id]);
        } else {
          _sortSearchRows(hits, request, dataset, pathKeys);
        }
        await Future<void>.delayed(Duration.zero);
        if (_wanted != id || _revision != revision) return;
      }
      _cache = (key, hits);
    }
    final end = min(offset + limit, hits.length);
    replies.send((
      'page',
      id,
      revision,
      hits.length,
      [for (var i = offset; i < end; i++) hits[i]],
    ));
  }
}

bool _plainBrowse(DesktopSearch request) =>
    request.query.trim().isEmpty &&
    request.type == 'all' &&
    request.category == null &&
    request.minimumBytes == 0 &&
    request.maximumBytes == null &&
    request.fromMs == null &&
    request.beforeMs == null;
void _sortSearchRows(
  List<DesktopEntry> hits,
  DesktopSearch request,
  _DesktopSearchDataset dataset,
  Map<int, String> pathKeys,
) {
  final descending =
      request.descending ?? (request.sort == 'size' || request.sort == 'time');
  final browse = _plainBrowse(request);
  int? compareFolder(DesktopEntry a, DesktopEntry b) =>
      browse && a.isDirectory != b.isDirectory
      ? (a.isDirectory ? -1 : 1)
      : null;
  int compareValue(int value, DesktopEntry a, DesktopEntry b) => value == 0
      ? (descending ? b.id.compareTo(a.id) : a.id.compareTo(b.id))
      : (descending ? -value : value);
  switch (request.sort) {
    case 'size':
      hits.sort(
        (a, b) =>
            compareFolder(a, b) ?? compareValue(a.size.compareTo(b.size), a, b),
      );
    case 'time':
      hits.sort(
        (a, b) =>
            compareFolder(a, b) ??
            compareValue(a.mtimeMs.compareTo(b.mtimeMs), a, b),
      );
    case 'path':
      hits.sort(
        (a, b) =>
            compareFolder(a, b) ??
            compareValue(pathKeys[a.id]!.compareTo(pathKeys[b.id]!), a, b),
      );
    default:
      _sortRowsByName(
        hits,
        dataset,
        descending: descending,
        foldersFirst: browse,
      );
  }
}

/// 按折叠后的名字排序，平局按 id；[foldersFirst] 只在纯浏览（没有任何筛选条件）时用。
void _sortRowsByName(
  List<DesktopEntry> rows,
  _DesktopSearchDataset dataset, {
  required bool descending,
  required bool foldersFirst,
}) {
  final named = [
    for (final row in rows) (dataset.lowerName(row.name), row),
  ];
  named.sort((a, b) {
    if (foldersFirst && a.$2.isDirectory != b.$2.isDirectory) {
      return a.$2.isDirectory ? -1 : 1;
    }
    final order = a.$1.compareTo(b.$1);
    if (order != 0) return descending ? -order : order;
    return descending ? b.$2.id.compareTo(a.$2.id) : a.$2.id.compareTo(b.$2.id);
  });
  for (var i = 0; i < named.length; i++) {
    rows[i] = named[i].$2;
  }
}
