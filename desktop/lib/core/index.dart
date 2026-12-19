import 'diagnostic_log.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'snapshots.dart' show DesktopChange;

part 'export.dart';
part 'search_query.dart';
part 'search_worker.dart';

class DesktopEntry {
  const DesktopEntry(
    this.id,
    this.parentId,
    this.name,
    this.isDirectory,
    this.size,
    this.mtimeMs,
  );

  final int id;
  final int parentId;
  final String name;
  final bool isDirectory;
  final int size;
  final int mtimeMs;

  factory DesktopEntry.fromRecord(List<Object?> record) {
    if (record.length != 6 ||
        record[0] is! int ||
        record[1] is! int ||
        record[2] is! String ||
        record[3] is! bool ||
        record[4] is! int ||
        record[5] is! int) {
      throw const FormatException('索引条目格式有误。');
    }
    final id = record[0] as int;
    final parent = record[1] as int;
    final name = record[2] as String;
    final directory = record[3] as bool;
    final bytes = record[4] as int;
    if (id <= 0 ||
        parent < 0 ||
        parent == id ||
        name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\u0000') ||
        bytes < 0) {
      throw const FormatException('索引包含无效路径或大小。');
    }
    return DesktopEntry(
      id,
      parent,
      name,
      directory,
      directory ? 0 : bytes,
      record[5] as int,
    );
  }

  List<Object> toRecord() => [id, parentId, name, isDirectory, size, mtimeMs];
}

class DesktopSearch {
  const DesktopSearch({
    this.query = '',
    this.folderId = 0,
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

  final String query;
  final int folderId;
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

  Object get _key => (
    query,
    folderId,
    recursive,
    type,
    minimumBytes,
    maximumBytes,
    fromMs,
    beforeMs,
    category,
    caseSensitive,
    showHidden,
    sort,
    descending,
    target,
  );
}

class DesktopSpaceRow {
  const DesktopSpaceRow(this.entry, this.direct, this.total, this.files);

  final DesktopEntry entry;
  final int direct;
  final int total;
  final int files;
}

class DesktopSpace {
  const DesktopSpace({
    required this.folderId,
    required this.direct,
    required this.total,
    required this.parentTotal,
    required this.files,
    required this.children,
  });

  final int folderId;
  final int direct;
  final int total;
  final int? parentTotal;
  final int files;
  final List<DesktopSpaceRow> children;
}

class DesktopIndex {
  DesktopIndex(this.epoch, int revision, Map<int, DesktopEntry> rows)
    : _revision = revision,
      _contentRevision = revision,
      _rows = Map<int, DesktopEntry>.of(rows) {
    entries = UnmodifiableMapView(_rows);
    for (final row in _rows.values) {
      (_children[row.parentId] ??= <int>{}).add(row.id);
    }
    if (_rows.isNotEmpty) {
      _verifyFullTree();
    }
  }

  final String epoch;
  final Map<int, DesktopEntry> _rows;
  final _children = <int, Set<int>>{};
  late final Map<int, DesktopEntry> entries;
  int _revision;
  int _contentRevision;
  Map<int, _SpaceTotals>? _spaceCache;
  (int, Future<Map<int, _SpaceTotals>>)? _spacePending;

  int get revision => _revision;
  int get contentRevision => _contentRevision;
  int get length => _rows.length;

  Iterable<DesktopEntry> childrenOf(int id) =>
      (_children[id] ?? const <int>{}).map((child) => _rows[child]!);

  String pathOf(int id) {
    if (id == 0) return '/';
    final components = <String>[];
    while (id != 0) {
      final row = _rows[id];
      if (row == null) throw StateError('索引中没有这个路径。');
      components.add(row.name);
      id = row.parentId;
    }
    return '/${components.reversed.join('/')}';
  }

  int? idOfPath(String path) {
    if (path == '/') return 0;
    if (!path.startsWith('/')) return null;
    var id = 0;
    for (final segment in path.substring(1).split('/')) {
      final next = childrenOf(
        id,
      ).where((row) => row.name == segment).firstOrNull;
      if (next == null) return null;
      id = next.id;
    }
    return id;
  }

  void _verifyFullTree() {
    final pending = <int>[0];
    var seen = 0;
    for (var i = 0; i < pending.length; i++) {
      final names = <String>{};
      for (final row in childrenOf(pending[i])) {
        if (!names.add(row.name)) {
          DesktopLog.error(
            'index import: duplicate name',
            'parent=${pending[i]} name=${row.name} id=${row.id}',
          );
          throw const FormatException('索引包含重名路径。');
        }
        seen++;
        if (row.isDirectory) pending.add(row.id);
      }
    }
    if (seen != _rows.length) {
      DesktopLog.error(
        'index import: rows unreachable',
        'seen=$seen rows=${_rows.length}',
      );
      throw const FormatException('索引中存在父级缺失或循环。');
    }
  }

  void apply(int revision, int total, Map<int, DesktopEntry?> changes) {
    if (revision <= _revision) {
      throw const FormatException('增量版本无效。');
    }
    var count = _rows.length;
    final affectedParents = <int, Map<String, int>>{};
    DesktopEntry? candidate(int id) =>
        changes.containsKey(id) ? changes[id] : _rows[id];
    for (final change in changes.entries) {
      final old = _rows[change.key];
      final row = change.value;
      if (old == null && row == null) {
        // A row can be added and removed between two polls.
        continue;
      }
      if (old == null) count++;
      if (row == null) count--;
      if (old?.isDirectory == true && row?.isDirectory != true) {
        for (final childId in _children[old!.id] ?? const <int>{}) {
          if (candidate(childId)?.parentId == old.id) {
            throw const FormatException('增量包含失去父级的条目。');
          }
        }
      }
      if (row == null) continue;
      // No stable path is stored in a row, so moving a folder updates every
      // descendant's path without copying or rewriting those descendants.
      var parent = row.parentId;
      final ancestors = <int>{row.id};
      while (parent != 0) {
        final ancestor = candidate(parent);
        if (ancestor == null ||
            !ancestor.isDirectory ||
            !ancestors.add(parent)) {
          throw const FormatException('增量包含无效父级。');
        }
        parent = ancestor.parentId;
      }
      if (row.parentId == old?.parentId && row.name == old?.name) continue;
      final names = affectedParents.putIfAbsent(row.parentId, () {
        return {
          for (final id in _children[row.parentId] ?? const <int>{})
            if (!changes.containsKey(id)) _rows[id]!.name: id,
        };
      });
      if (names.containsKey(row.name)) {
        throw const FormatException('增量包含重名路径。');
      }
      names[row.name] = row.id;
    }
    if (count != total) throw const FormatException('增量条目数与手机索引不符。');
    // Parents with new or renamed children must also be checked against
    // updated rows that retained their original names.
    for (final change in changes.entries) {
      final row = change.value;
      final old = _rows[change.key];
      if (row == null ||
          row.parentId != old?.parentId ||
          row.name != old?.name) {
        continue;
      }
      final claimed = affectedParents[row.parentId]?[row.name];
      if (claimed != null && claimed != row.id) {
        throw const FormatException('增量包含重名路径。');
      }
    }
    final effectiveChanges = <int, DesktopEntry?>{};
    for (final change in changes.entries) {
      final old = _rows[change.key];
      final row = change.value;
      if (_sameRow(old, row)) continue;
      effectiveChanges[change.key] = row;
      if (old != null && old.parentId != row?.parentId) {
        final children = _children[old.parentId]!;
        children.remove(old.id);
        if (children.isEmpty) _children.remove(old.parentId);
      }
      if (row == null) {
        _rows.remove(change.key);
        continue;
      }
      _rows[row.id] = row;
      if (old?.parentId != row.parentId) {
        (_children[row.parentId] ??= <int>{}).add(row.id);
      }
    }
    _revision = revision;
    if (effectiveChanges.isNotEmpty) {
      _contentRevision = revision;
      _spaceCache = null;
      _searchWorkers[this]?.apply(revision, effectiveChanges);
    }
  }

  static bool _sameRow(DesktopEntry? a, DesktopEntry? b) =>
      identical(a, b) ||
      a != null &&
          b != null &&
          a.parentId == b.parentId &&
          a.name == b.name &&
          a.isDirectory == b.isDirectory &&
          a.size == b.size &&
          a.mtimeMs == b.mtimeMs;

  Future<DesktopSearchResult> searchPage(
    DesktopSearch request, {
    int offset = 0,
    int limit = 300,
  }) {
    RangeError.checkNotNegative(offset, 'offset');
    RangeError.checkValueInInterval(limit, 1, 5000, 'limit');
    var worker = _searchWorkers[this];
    if (worker == null || !worker.isAlive) {
      _searchWorkers[this] = worker = _DesktopSearchClient();
    }
    return worker.request(this, request, offset, limit);
  }

  Future<List<DesktopEntry>> search(DesktopSearch request) async {
    final result = <DesktopEntry>[];
    while (true) {
      final page = await searchPage(
        request,
        offset: result.length,
        limit: 1000,
      );
      if (page.cancelled) return [];
      result.addAll(page.rows);
      if (!page.hasMore) return result;
    }
  }

  void disposeSearch() {
    _searchWorkers[this]?.dispose();
    _searchWorkers[this] = null;
  }

  Future<DesktopSpace> space(int folderId) async {
    if (folderId != 0 && _rows[folderId]?.isDirectory != true) {
      throw StateError('目录已从索引移除。');
    }
    final requested = contentRevision;
    final cache = _spaceCache ?? await _spaceTotals(requested);
    if (requested != contentRevision) {
      throw StateError('索引已更新，请重新计算空间。');
    }
    final current = cache[folderId]!;
    final rows = <DesktopSpaceRow>[
      for (final entry in childrenOf(folderId))
        if (entry.isDirectory)
          DesktopSpaceRow(
            entry,
            cache[entry.id]!.direct,
            cache[entry.id]!.total,
            cache[entry.id]!.files,
          ),
    ]..sort((a, b) => b.total.compareTo(a.total));
    return DesktopSpace(
      folderId: folderId,
      direct: current.direct,
      total: current.total,
      parentTotal: folderId == 0
          ? null
          : cache[_rows[folderId]!.parentId]!.total,
      files: current.files,
      children: rows,
    );
  }

  Future<Map<int, _SpaceTotals>> _spaceTotals(int requested) {
    final pending = _spacePending;
    if (pending != null && pending.$1 == requested) return pending.$2;
    final task = _buildSpace(requested);
    _spacePending = (requested, task);
    return task.whenComplete(() {
      if (_spacePending?.$2 == task) _spacePending = null;
    });
  }

  Future<Map<int, _SpaceTotals>> _buildSpace(int revisionAtStart) async {
    final cache = <int, _SpaceTotals>{};
    final folders = <int>[0];
    var visited = 0;
    for (var i = 0; i < folders.length; i++) {
      final size = _SpaceTotals();
      for (final child in childrenOf(folders[i])) {
        if (++visited % 8192 == 0) {
          await Future<void>.delayed(Duration.zero);
          if (revisionAtStart != contentRevision) {
            throw StateError('索引已更新，请重新计算空间。');
          }
        }
        if (child.isDirectory) {
          folders.add(child.id);
        } else {
          size.direct += child.size;
          size.files++;
        }
      }
      size.total = size.direct;
      cache[folders[i]] = size;
    }
    for (var i = folders.length - 1; i > 0; i--) {
      final size = cache[folders[i]]!;
      final parent = cache[_rows[folders[i]]!.parentId]!;
      parent.total += size.total;
      parent.files += size.files;
    }
    return _spaceCache = cache;
  }
}

class _SpaceTotals {
  int direct = 0;
  int total = 0;
  int files = 0;
}
