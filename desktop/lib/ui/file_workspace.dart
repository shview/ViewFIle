import 'dart:async';
import 'dart:isolate';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/locations.dart';
import '../core/viewfile_core.dart';
import 'csv_export_dialog.dart';
import 'design.dart';
import 'kit.dart';
import 'preview_pane.dart';

class FileWorkspace extends StatefulWidget {
  const FileWorkspace({
    super.key,
    required this.index,
    required this.source,
    required this.revision,
    required this.folder,
    required this.adb,
    required this.device,
    required this.store,
    required this.onFolderChanged,
    required this.onSpace,
    required this.onChanged,
    this.locationSerial,
    this.onPinnedPathsChanged,
    this.requestedPinnedPath,
    this.pinnedPathRequest = 0,
    this.enabled = true,
  });

  final DesktopIndex index;
  final Object source;
  final int revision;
  final int folder;
  final DesktopAdb adb;
  final DesktopDevice? device;
  final DesktopSnapshotStore store;
  final ValueChanged<int> onFolderChanged;
  final ValueChanged<int> onSpace;
  final VoidCallback onChanged;
  final String? locationSerial;
  final ValueChanged<List<String>>? onPinnedPathsChanged;
  final String? requestedPinnedPath;
  final int pinnedPathRequest;
  final bool enabled;

  @override
  FileWorkspaceState createState() => FileWorkspaceState();
}

enum _ResultAction { parent, copy, analyze, searchHere, pin }

/// One visible row of the folder tree. [share] is the row's share of its
/// parent's size, drawn as a faint bar behind the size.
typedef _TreeRow = ({
  int depth,
  bool expandable,
  bool expanded,
  int? total,
  double? share,
});

/// What an isolate needs to sort the children of one folder: the rows, the
/// sort column and direction, and the sizes of the folders among them.
typedef _TreeSort = (List<DesktopEntry>, String, bool?, Map<int, int>);

class FileWorkspaceState extends State<FileWorkspace> {
  static const _detailsDockWidth = 795.0;
  static const _rowHeight = 32.0;
  static const _detailsWidth = 280.0;
  static const _timeWidth = 124.0;
  static const _sizeWidth = 84.0;
  // 占比列：短条 + 「100.0%」这类数字，数字给固定宽度，宁可缩短短条也不让数字被省略号吃掉。
  static const _shareWidth = 108.0;
  static const _shareLabelWidth = 52.0;
  static const _shareTrackWidth = 22.0;

  static Map<ShortcutActivator, VoidCallback> navigationShortcuts(
    ValueGetter<FileWorkspaceState?> workspace,
  ) => {
    const SingleActivator(LogicalKeyboardKey.keyL, control: true): () =>
        workspace()?._editPath(),
    const SingleActivator(LogicalKeyboardKey.keyD, alt: true): () =>
        workspace()?._editPath(),
    const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): () =>
        workspace()?._moveInHistory(-1),
    const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): () =>
        workspace()?._moveInHistory(1),
    const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () =>
        workspace()?._goUp(),
  };

  WorkspaceColors get p => WorkspaceColors.of(context);
  final _query = TextEditingController();
  final _size = TextEditingController();
  final _maximumSize = TextEditingController();
  final _searchFocus = FocusNode();
  final _pathFocus = FocusNode();
  final _resultsFocus = FocusNode();
  final _path = TextEditingController();
  final _navigation = <Object, LocationHistory>{};
  late DesktopLocationStore _locationStore;
  Map<String, List<String>> _pinned = {};
  int _pinsPublication = 0;
  bool _pinWritePending = false;
  bool _editingPath = false;
  String? _pathError;
  final _results = <DesktopEntry>[];
  final _selected = <int>{};
  (int id, DateTime at)? _lastClick;
  final _scroll = ScrollController();
  Timer? _debounce;
  Timer? _revisionRefresh;
  bool _revisionPending = false;
  var _request = 0;
  var _recursive = true;
  var _global = false;
  var _caseSensitive = false;
  var _showHidden = false;
  bool? _descending;
  int? _fromMs;
  int? _beforeMs;
  String? _category;
  var _target = 'name';
  var _type = 'all';
  var _sort = 'name';
  var _advanced = false;
  var _showDetails = false;
  var _pageLoading = false;
  var _hasMore = false;
  int _total = 0;
  int? _lastPicked;
  int? _focusedResult;
  DesktopSearch? _activeSearch;
  var _loading = false;
  var _working = false;
  var _exportBusy = false;
  String? _error;
  List<DesktopBookmark> _bookmarks = [];

  // Tree browsing: a folder's children stay collapsed until its chevron is
  // opened. [_tree] is aligned with [_results] and is null for search hits.
  final _expanded = <int, Set<int>>{};
  List<_TreeRow>? _tree;
  var _totals = const <int, ({int total, int files})>{};
  int _viewTotal = 0;
  Timer? _totalsTimer;

  // Row order of each large folder from its latest sort off the UI isolate.
  // An order applies to the generation of inputs it was computed for; an
  // older one only stands in until the new sort arrives.
  final _treeOrders = <int, ({int generation, List<int> order})>{};
  final _treeSorting = <int, int>{};
  var _treeGeneration = 0;
  var _sorting = 0;
  static const _isolatedSort = 8000;

  DesktopIndex get _index => widget.index;
  Object get _navigationScope => switch (widget.source) {
    (final String serial, _) => ('device', serial),
    final source => source,
  };
  LocationHistory get _history =>
      _navigation.putIfAbsent(_navigationScope, LocationHistory.new);
  String get _pinScope => _pinScopeFor(widget);

  String _pinScopeFor(FileWorkspace workspace) {
    final serial = workspace.locationSerial ?? workspace.device?.serial;
    if (serial != null && serial.isNotEmpty) return 'device:$serial';
    return switch (workspace.source) {
      (final String liveSerial, _) => 'device:$liveSerial',
      final String snapshot => 'snapshot:$snapshot',
      _ => 'other:${workspace.source}',
    };
  }

  List<String> get _pinnedPaths => _pinned[_pinScope] ?? const [];

  @override
  void initState() {
    super.initState();
    _history.visit(_index.pathOf(widget.folder));
    _locationStore = DesktopLocationStore(widget.store.settingsDirectory);
    _publishPinnedPaths();
    unawaited(_loadPins());
    _scroll.addListener(_loadNextIfNeeded);
    if (widget.enabled) unawaited(_search());
    unawaited(_loadBookmarks());
  }

  @override
  void didUpdateWidget(covariant FileWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.index, widget.index)) {
      oldWidget.index.disposeSearch();
      _treeOrders.clear();
      _treeSorting.clear();
      _treeGeneration++;
    }
    if (!identical(oldWidget.store, widget.store)) {
      _locationStore = DesktopLocationStore(widget.store.settingsDirectory);
      _pinned = {};
      _pinWritePending = false;
      unawaited(_loadPins());
    }
    if (oldWidget.source != widget.source ||
        _pinScopeFor(oldWidget) != _pinScope ||
        !identical(oldWidget.store, widget.store) ||
        (oldWidget.onPinnedPathsChanged == null &&
            widget.onPinnedPathsChanged != null)) {
      _publishPinnedPaths();
    }
    if (oldWidget.pinnedPathRequest != widget.pinnedPathRequest) {
      _handlePinnedPathRequest();
    }
    if (!widget.enabled) _revisionRefresh?.cancel();
    if (oldWidget.source != widget.source ||
        oldWidget.folder != widget.folder) {
      if (oldWidget.source != widget.source) {
        // Expansion state and folder sizes belong to one index.
        _expanded.clear();
        _totals = const {};
        _viewTotal = 0;
      }
      _totalsTimer?.cancel();
      _observeLocation(restore: oldWidget.source != widget.source);
      _editingPath = false;
      _pathError = null;
      _selected.clear();
      _results.clear();
      _tree = null;
      _total = 0;
      _activeSearch = null;
      _lastPicked = null;
      _focusedResult = null;
      _request++;
      if (widget.enabled) unawaited(_search(clear: true));
    } else if (oldWidget.revision != widget.revision || !oldWidget.enabled) {
      _selected.removeWhere((id) => !_index.entries.containsKey(id));
      if (_tree != null) {
        // Names, sizes and times may all have moved.
        _treeGeneration++;
        _tree = _treeRows();
      } else {
        _results.removeWhere((row) => !_index.entries.containsKey(row.id));
      }
      if (widget.enabled) _queueRevisionRefresh();
    }
  }

  void _queueRevisionRefresh() {
    _revisionPending = true;
    if (_revisionRefresh?.isActive == true || !widget.enabled) return;
    _revisionRefresh = Timer(const Duration(milliseconds: 230), () {
      if (!mounted || !widget.enabled || !_revisionPending) return;
      if (_loading || _pageLoading || _debounce?.isActive == true) {
        _queueRevisionRefresh();
      } else {
        unawaited(_search());
      }
    });
  }

  @override
  void dispose() {
    // The search worker belongs to the index last shown here, as in
    // didUpdateWidget; nothing else displays that index afterwards.
    widget.index.disposeSearch();
    _debounce?.cancel();
    _revisionRefresh?.cancel();
    _totalsTimer?.cancel();
    _query.dispose();
    _size.dispose();
    _maximumSize.dispose();
    _path.dispose();
    _pathFocus.dispose();
    _resultsFocus.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  int? _directoryId(String path) {
    final id = _index.idOfPath(path);
    return id == 0 || _index.entries[id]?.isDirectory == true ? id : null;
  }

  void _observeLocation({required bool restore}) {
    final history = _history;
    final previous = history.current;
    if (restore && widget.folder == 0 && previous != null) {
      final target = _directoryId(previous);
      if (target != null && target != 0) {
        final source = widget.source;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.source == source && widget.folder == 0) {
            final currentTarget = _directoryId(previous);
            if (currentTarget != null) widget.onFolderChanged(currentTarget);
          }
        });
        return;
      }
    }
    history.visit(_index.pathOf(widget.folder));
  }

  void _moveInHistory(int step) {
    final target = _history.adjacent(step, _directoryId, move: true);
    if (target != null && target != widget.folder) {
      widget.onFolderChanged(target);
    }
  }

  void _goUp() {
    final parent = _index.entries[widget.folder]?.parentId;
    if (parent != null) widget.onFolderChanged(parent);
  }

  void _editPath() {
    if (!_editingPath) {
      setState(() {
        _editingPath = true;
        _pathError = null;
      });
      _path.text = _index.pathOf(widget.folder);
    }
    _path.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _path.text.length,
    );
    _pathFocus.requestFocus();
  }

  void _closePath() {
    if (!_editingPath) return;
    setState(() {
      _editingPath = false;
      _pathError = null;
    });
  }

  void _jumpToPath(String input) {
    final normalized = indexedAbsolutePath(input);
    final id = normalized == null ? null : _resolveIndexedPath(normalized);
    if (id == null) {
      setState(
        () => _pathError = normalized == null
            ? '请输入以 / 开头的 Android 绝对路径。'
            : '当前索引中找不到此路径。',
      );
      _pathFocus.requestFocus();
      return;
    }
    _openIndexedEntry(id);
  }

  int? _resolveIndexedPath(String path) =>
      _index.idOfPath(path) ?? _index.idOfPath(path.trimRight());

  String _openIndexedEntry(int id) {
    _closePath();
    final entry = _index.entries[id];
    final folder = entry != null && !entry.isDirectory ? entry.parentId : id;
    _browseFolder(folder);
    _resultsFocus.requestFocus();
    return _index.pathOf(folder);
  }

  String openControlPath(String path) {
    final normalized = indexedAbsolutePath(path);
    if (normalized == null) {
      throw const FormatException('请输入以 / 开头的 Android 绝对路径。');
    }
    final id = _resolveIndexedPath(normalized);
    if (id == null) throw StateError('当前索引中找不到此路径。');
    return _openIndexedEntry(id);
  }

  Future<Map<String, Object?>> runControlSearch(String query, int limit) async {
    final index = _index;
    _query.text = query;
    final task = _search(clear: true);
    final request = _request;
    await task;
    if (!mounted ||
        !widget.enabled ||
        request != _request ||
        !identical(index, _index)) {
      throw StateError('搜索已被其他操作替换，请重试。');
    }
    if (_error case final error?) throw StateError(error);
    final search = _activeSearch;
    if (search == null) throw StateError('索引正在更新，请重新搜索。');
    return {
      'query': search.query,
      'scope': index.pathOf(search.folderId),
      'total': _total,
      'rows': [
        for (final row
            in _results
                .where((item) => identical(index.entries[item.id], item))
                .take(limit))
          {
            'name': row.name,
            'path': index.pathOf(row.id),
            'directory': row.isDirectory,
            'sizeBytes': row.size,
            'modifiedMs': row.mtimeMs,
          },
      ],
    };
  }

  Future<void> _loadPins() async {
    final store = _locationStore;
    try {
      final pins = await store.load();
      if (mounted && identical(store, _locationStore) && !_pinWritePending) {
        setState(() => _pinned = pins);
        _publishPinnedPaths();
      }
    } catch (error) {
      _note('无法读取固定目录：$error');
    }
  }

  Future<void> _setPinned(String path, bool pinned) async {
    if (_pinWritePending) return;
    final store = _locationStore;
    final scope = _pinScope;
    setState(() => _pinWritePending = true);
    try {
      final pins = await store.setPinned(scope, path, pinned);
      if (mounted && identical(store, _locationStore)) {
        setState(() => _pinned = pins);
        _publishPinnedPaths();
      }
    } catch (error) {
      _note('无法保存固定目录：$error');
    } finally {
      if (mounted && identical(store, _locationStore)) {
        setState(() => _pinWritePending = false);
      }
    }
  }

  void _publishPinnedPaths() {
    if (widget.onPinnedPathsChanged == null) return;
    final publication = ++_pinsPublication;
    final scope = _pinScope;
    final source = widget.source;
    final paths = List<String>.unmodifiable(_pinnedPaths);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          publication == _pinsPublication &&
          scope == _pinScope &&
          source == widget.source) {
        widget.onPinnedPathsChanged?.call(paths);
      }
    });
  }

  void _handlePinnedPathRequest() {
    final path = widget.requestedPinnedPath;
    if (path == null) return;
    final request = widget.pinnedPathRequest;
    final scope = _pinScope;
    final source = widget.source;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !widget.enabled ||
          request != widget.pinnedPathRequest ||
          scope != _pinScope ||
          source != widget.source ||
          !_pinnedPaths.contains(path)) {
        return;
      }
      final target = _directoryId(path);
      if (target != null) _browseFolder(target);
    });
  }

  void _scheduleSearch() {
    _request++;
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(milliseconds: 140),
      () => _search(clear: true),
    );
  }

  int? _bytes(String text) {
    final mb = double.tryParse(text.trim());
    if (mb == null || !mb.isFinite || mb < 0) return null;
    return (mb.clamp(0, 1024 * 1024 * 1024) * 1024 * 1024).ceil();
  }

  int get _minimum => _bytes(_size.text) ?? 0;
  int? get _maximum =>
      _maximumSize.text.trim().isEmpty ? null : _bytes(_maximumSize.text);

  Future<void> _search({bool clear = false}) async {
    if (!mounted || !widget.enabled) return;
    _debounce?.cancel();
    _revisionRefresh?.cancel();
    _revisionPending = false;
    final request = ++_request;
    // The sort setting or the filters may have changed.
    _treeGeneration++;
    final terms = _query.text.trim();
    final minimum = _minimum;
    final maximum = _maximum;
    if ((_size.text.trim().isNotEmpty && _bytes(_size.text) == null) ||
        (_maximumSize.text.trim().isNotEmpty && maximum == null) ||
        (maximum != null && maximum < minimum) ||
        (_fromMs != null && _beforeMs != null && _fromMs! >= _beforeMs!)) {
      setState(() {
        _error = '请检查大小或日期的起止范围。';
        _loading = false;
        _pageLoading = false;
      });
      return;
    }
    final isFilter =
        terms.isNotEmpty ||
        minimum > 0 ||
        maximum != null ||
        _type != 'all' ||
        _category != null ||
        _fromMs != null ||
        _beforeMs != null;
    final search = DesktopSearch(
      query: terms,
      folderId: _global && isFilter ? 0 : widget.folder,
      recursive: _recursive && isFilter,
      type: _type,
      minimumBytes: minimum,
      maximumBytes: maximum,
      fromMs: _fromMs,
      beforeMs: _beforeMs,
      caseSensitive: _caseSensitive,
      showHidden: _showHidden,
      category: _category,
      descending: _descending,
      target: _target,
      sort: _sort,
    );
    // Without a query the open folder is browsed as a tree: its direct
    // children, and those of every folder expanded below it.
    final tree = isFilter ? null : _treeRows();
    // The listing request stays active in the tree too: "导出 CSV" exports it.
    _activeSearch = tree != null ? search : null;
    setState(() {
      _tree = tree;
      if (tree != null) {
        _total = _results.length;
        _hasMore = false;
      }
      _loading = tree == null;
      _pageLoading = false;
      _error = null;
      if (clear) {
        _selected.clear();
        _lastPicked = null;
      }
    });
    if (clear && _scroll.hasClients) _scroll.jumpTo(0);
    if (tree != null) {
      _scheduleTreeTotals();
      return;
    }
    try {
      final firstPageSize = clear ? 200 : _results.length.clamp(200, 1000);
      final page = await _index.searchPage(search, limit: firstPageSize);
      if (!mounted || request != _request) return;
      if (page.cancelled) {
        setState(() => _loading = false);
        _queueRevisionRefresh();
        return;
      }
      _activeSearch = search;
      setState(() {
        _results
          ..clear()
          ..addAll(page.rows);
        _total = page.total;
        _hasMore = page.hasMore;
        _loading = false;
      });
      if (page.stale || _revisionPending) _queueRevisionRefresh();
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = error.toString();
      });
    }
  }

  void _loadNextIfNeeded() {
    if (!_scroll.hasClients || _scroll.position.extentAfter > 380) return;
    unawaited(_loadNext());
  }

  Future<void> _loadNext() async {
    final search = _activeSearch;
    if (!widget.enabled ||
        search == null ||
        !_hasMore ||
        _loading ||
        _pageLoading) {
      return;
    }
    final request = _request;
    final offset = _results.length;
    setState(() => _pageLoading = true);
    try {
      final page = await _index.searchPage(search, offset: offset, limit: 200);
      if (!mounted ||
          request != _request ||
          !identical(search, _activeSearch)) {
        return;
      }
      setState(() {
        if (!page.cancelled) {
          _results.addAll(page.rows);
          _total = page.total;
          _hasMore = page.hasMore;
        }
        _pageLoading = false;
      });
      if (page.stale || page.cancelled || _revisionPending) {
        _queueRevisionRefresh();
      }
    } catch (error) {
      if (mounted && request == _request) {
        setState(() => _pageLoading = false);
        _note('无法加载更多结果：$error');
      }
    }
  }

  /// Visible rows of the folder tree in display order: the open folder's
  /// children, then those of every folder expanded below it. Also refills
  /// [_results], so every selection and menu keeps working on the tree.
  List<_TreeRow> _treeRows() {
    final tree = <_TreeRow>[];
    final open = _expanded[widget.folder] ?? const <int>{};
    _results.clear();
    void visit(int folder, int depth, int parentTotal) {
      for (final entry in _treeChildren(folder)) {
        final total = entry.isDirectory ? _totals[entry.id]?.total : null;
        final bytes = entry.isDirectory ? (total ?? 0) : entry.size;
        tree.add((
          depth: depth,
          expandable:
              entry.isDirectory && _index.childrenOf(entry.id).isNotEmpty,
          expanded: open.contains(entry.id),
          total: total,
          share: parentTotal <= 0
              ? null
              : (bytes / parentTotal).clamp(0.0, 1.0),
        ));
        _results.add(entry);
        if (entry.isDirectory && open.contains(entry.id)) {
          visit(entry.id, depth + 1, total ?? 0);
        }
      }
    }

    visit(widget.folder, 0, _viewTotal);
    return tree;
  }

  /// Children of [folder] in display order, hidden entries left out unless
  /// asked for. A large folder is sorted off the UI isolate by
  /// [_sortTreeLater]; until that returns, its previous order stands, with
  /// entries it does not know after them in index order.
  List<DesktopEntry> _treeChildren(int folder) {
    final children = [
      for (final entry in _index.childrenOf(folder))
        if (_showHidden || !entry.name.startsWith('.')) entry,
    ];
    if (children.length < _isolatedSort) return children..sort(_treeCompare);
    final sorted = _treeOrders[folder];
    if (sorted == null || sorted.generation != _treeGeneration) {
      unawaited(_sortTreeLater(folder, children));
      // First look: rows are not shown in an order that is about to change.
      if (sorted == null) return const [];
    }
    final seen = <int>{};
    return [
      for (final id in sorted.order)
        if (_index.entries[id] case final entry?)
          if (entry.parentId == folder &&
              seen.add(id) &&
              (_showHidden || !entry.name.startsWith('.')))
            entry,
      for (final entry in children)
        if (seen.add(entry.id)) entry,
    ];
  }

  /// Sorts a large folder away from the UI isolate. The result is dropped if
  /// the sort setting, the index or its revision moved on meanwhile, so a
  /// newer sort always wins.
  Future<void> _sortTreeLater(int folder, List<DesktopEntry> rows) async {
    final generation = _treeGeneration;
    if (_treeSorting[folder] == generation) return;
    _treeSorting[folder] = generation;
    final sort = _sort;
    final descending = _descending;
    final job = (
      rows,
      sort,
      descending,
      sort == 'size'
          ? {
              for (final row in rows)
                if (row.isDirectory) row.id: _totals[row.id]?.total ?? 0,
            }
          : const <int, int>{},
    );
    // _treeRows runs inside build and setState callbacks.
    Future.microtask(() {
      if (mounted) setState(() => _sorting++);
    });
    try {
      final order = await _sortedIds(job);
      if (!mounted || generation != _treeGeneration || _tree == null) return;
      _treeOrders[folder] = (generation: generation, order: order);
      setState(() {
        _tree = _treeRows();
        _total = _results.length;
      });
    } finally {
      if (_treeSorting[folder] == generation) _treeSorting.remove(folder);
      if (mounted) setState(() => _sorting--);
    }
  }

  static Future<List<int>> _sortedIds(_TreeSort job) async {
    try {
      return await Isolate.run(() => _sortTreeRows(job));
    } catch (_) {
      // Without an isolate the sort still has to be made.
      return _sortTreeRows(job);
    }
  }

  /// The order of [_treeCompare] for an isolate: the children and the folder
  /// sizes travel there, and only the resulting order comes back.
  static List<int> _sortTreeRows(_TreeSort job) {
    final (rows, sort, descending, totals) = job;
    rows.sort(
      (a, b) => _treeOrder(
        sort,
        descending,
        (entry) => entry.isDirectory ? totals[entry.id] ?? 0 : entry.size,
        a,
        b,
      ),
    );
    return [for (final row in rows) row.id];
  }

  /// Folders first, then the chosen column, like the search worker's listing.
  int _treeCompare(DesktopEntry a, DesktopEntry b) =>
      _treeOrder(_sort, _descending, _treeBytes, a, b);

  static int _treeOrder(
    String sort,
    bool? descending,
    int Function(DesktopEntry) bytes,
    DesktopEntry a,
    DesktopEntry b,
  ) {
    if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
    final desc = descending ?? (sort == 'size' || sort == 'time');
    final value = switch (sort) {
      'time' => a.mtimeMs.compareTo(b.mtimeMs),
      'size' => bytes(a).compareTo(bytes(b)),
      _ => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    };
    if (value != 0) return desc ? -value : value;
    return desc ? b.id.compareTo(a.id) : a.id.compareTo(b.id);
  }

  int _treeBytes(DesktopEntry entry) =>
      entry.isDirectory ? _totals[entry.id]?.total ?? 0 : entry.size;

  /// In the tree, siblings share a path prefix, so sorting by path is by name.
  String get _viewSort => _tree != null && _sort == 'path' ? 'name' : _sort;

  void _scheduleTreeTotals() {
    _totalsTimer?.cancel();
    _totalsTimer = Timer(const Duration(milliseconds: 250), () {
      if (mounted) unawaited(_loadTreeTotals());
    });
  }

  /// Folder sizes come from the index's space totals, which walk the whole
  /// index once per revision, so they arrive after the rows are on screen.
  Future<void> _loadTreeTotals() async {
    final index = _index;
    final request = _request;
    final totals = <int, ({int total, int files})>{};
    final parents = <int>{widget.folder, ...?_expanded[widget.folder]};
    try {
      var viewTotal = _viewTotal;
      for (final parent in parents) {
        final space = await index.space(parent);
        if (parent == widget.folder) viewTotal = space.total;
        for (final row in space.children) {
          totals[row.entry.id] = (total: row.total, files: row.files);
        }
      }
      if (!mounted || request != _request || !identical(index, _index)) return;
      setState(() {
        // Sizes decide the order of a size-sorted tree.
        if (_sort == 'size' && !mapEquals(_totals, totals)) _treeGeneration++;
        _totals = totals;
        _viewTotal = viewTotal;
        if (_tree != null) {
          _tree = _treeRows();
          _total = _results.length;
        }
      });
    } on StateError {
      // The index moved during the walk; the queued refresh will redo it.
      if (mounted && request == _request) _queueRevisionRefresh();
    }
  }

  void _toggleExpanded(DesktopEntry folder, {required bool expand}) {
    final open = _expanded.putIfAbsent(widget.folder, () => <int>{});
    if (expand ? !open.add(folder.id) : !open.remove(folder.id)) return;
    setState(() {
      if (_tree != null) {
        _tree = _treeRows();
        _total = _results.length;
      }
    });
    _scheduleTreeTotals();
  }

  bool _isOpen(DesktopEntry entry) =>
      _expanded[widget.folder]?.contains(entry.id) ?? false;

  DesktopEntry? get _focusedEntry =>
      _focusedResult == null ? null : _index.entries[_focusedResult];

  /// Left folds the focused folder; right unfolds it or steps onto its child.
  void _collapseFocused() {
    final row = _focusedEntry;
    if (row != null && row.isDirectory && _isOpen(row)) {
      _toggleExpanded(row, expand: false);
    }
  }

  void _expandFocused() {
    final row = _focusedEntry;
    final position = row == null ? -1 : _results.indexOf(row);
    final tree = position < 0 ? null : _tree?[position];
    if (row == null || tree == null || !tree.expandable) return;
    if (!tree.expanded) {
      _toggleExpanded(row, expand: true);
    } else {
      FocusManager.instance.primaryFocus?.nextFocus();
    }
  }

  Future<void> _loadBookmarks() async {
    try {
      final bookmarks = await widget.store.loadBookmarks();
      if (mounted) setState(() => _bookmarks = bookmarks);
    } catch (error) {
      if (mounted) _note('无法读取搜索收藏：$error');
    }
  }

  Future<String?> _input(String title, String label, String initial) async {
    String value = initial;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 390,
          child: TextFormField(
            initialValue: initial,
            autofocus: true,
            onChanged: (text) => value = text,
            onFieldSubmitted: (text) => Navigator.pop(context, text.trim()),
            decoration: InputDecoration(labelText: label),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value.trim()),
            child: Text('确认'),
          ),
        ],
      ),
    );
  }

  Future<bool> _confirm(String title, String text, String action) async {
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(title),
            content: SizedBox(width: 390, child: Text(text)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text('取消'),
              ),
              FilledButton(
                style: action == '删除'
                    ? FilledButton.styleFrom(backgroundColor: p.danger)
                    : null,
                onPressed: () => Navigator.pop(context, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  void _note(String message) {
    if (!mounted) return;
    VfToastHost.show(context, message);
  }

  Future<void> _saveBookmark() async {
    final name = await _input('收藏搜索', '收藏名称', _query.text.trim());
    if (name == null || name.isEmpty || !mounted) return;
    try {
      final bookmark = DesktopBookmark(
        name: name,
        query: _query.text.trim(),
        path: _global ? '/' : _index.pathOf(widget.folder),
        recursive: _recursive,
        type: _type,
        minimumBytes: _minimum,
        maximumBytes: _maximum,
        fromMs: _fromMs,
        beforeMs: _beforeMs,
        caseSensitive: _caseSensitive,
        showHidden: _showHidden,
        category: _category,
        descending: _descending,
        target: _target,
        sort: _sort,
      );
      final next = [
        for (final item in _bookmarks)
          if (item.name != name) item,
        bookmark,
      ];
      await widget.store.saveBookmarks(next);
      if (mounted) setState(() => _bookmarks = next);
    } catch (error) {
      _note('无法保存收藏：$error');
    }
  }

  void _useBookmark(DesktopBookmark bookmark) {
    final folder = _index.idOfPath(bookmark.path);
    if (folder == null ||
        (folder != 0 && _index.entries[folder]?.isDirectory != true)) {
      _note('未找到收藏中的目录 ${bookmark.path}');
      return;
    }
    setState(() {
      _query.text = bookmark.query;
      _size.text = bookmark.minimumBytes == 0
          ? ''
          : (bookmark.minimumBytes / (1024 * 1024)).toString();
      _recursive = bookmark.recursive;
      _global = bookmark.path == '/';
      _type = bookmark.type;
      _sort = bookmark.sort;
      _maximumSize.text = bookmark.maximumBytes == null
          ? ''
          : (bookmark.maximumBytes! / (1024 * 1024)).toString();
      _fromMs = bookmark.fromMs;
      _beforeMs = bookmark.beforeMs;
      _caseSensitive = bookmark.caseSensitive;
      _showHidden = bookmark.showHidden;
      _category = bookmark.category;
      _descending = bookmark.descending;
      _target = bookmark.target;
    });
    if (folder == widget.folder) {
      unawaited(_search(clear: true));
    } else {
      widget.onFolderChanged(folder);
    }
  }

  List<DesktopEntry> get _chosen => [
    for (final id in _selected) ?_index.entries[id],
  ];

  void _toggle(DesktopEntry row) => setState(() {
    if (!_selected.remove(row.id)) _selected.add(row.id);
    _lastPicked = row.id;
  });

  /// One click selects; a second click on the same row within the double-click
  /// time opens it. Detecting that here rather than with an on-double-tap
  /// handler keeps single clicks immediate, and stops a quick double click on
  /// a checkbox or chevron from opening the row underneath.
  void _clickRow(
    DesktopEntry row,
    int position,
    VoidCallback open,
    FocusNode node,
  ) {
    // Focus follows the click, so the arrow keys continue from this row.
    node.requestFocus();
    if (HardwareKeyboard.instance.isControlPressed) {
      _lastClick = null;
      _pick(row, position);
      return;
    }
    final now = DateTime.now();
    final previous = _lastClick;
    final twice =
        previous != null &&
        previous.$1 == row.id &&
        now.difference(previous.$2) < kDoubleTapTimeout;
    _lastClick = twice ? null : (row.id, now);
    if (twice) {
      open();
    } else {
      _pick(row, position);
    }
  }

  void _pick(DesktopEntry row, int position) {
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed) {
      _toggle(row);
      return;
    }
    setState(() {
      final anchor = _lastPicked == null
          ? -1
          : _results.indexWhere((item) => item.id == _lastPicked);
      _selected.clear();
      if (keyboard.isShiftPressed && anchor >= 0) {
        final start = position < anchor ? position : anchor;
        final stop = position > anchor ? position : anchor;
        for (var i = start; i <= stop; i++) {
          _selected.add(_results[i].id);
        }
      } else {
        _selected.add(row.id);
        _lastPicked = row.id;
      }
    });
  }

  void _browseFolder(int folder) {
    setState(() {
      _query.clear();
      _size.clear();
      _maximumSize.clear();
      _category = null;
      _fromMs = null;
      _beforeMs = null;
      _type = 'all';
      _global = false;
    });
    if (folder == widget.folder) {
      unawaited(_search(clear: true));
    } else {
      widget.onFolderChanged(folder);
    }
  }

  void _searchInFolder(int folder) {
    setState(() => _global = false);
    if (folder == widget.folder) {
      unawaited(_search(clear: true));
    } else {
      widget.onFolderChanged(folder);
    }
    _searchFocus.requestFocus();
  }

  void _openParent() {
    final chosen = _chosen;
    if (chosen.length == 1) _browseFolder(chosen.single.parentId);
  }

  void _showKeyboardResultMenu() {
    final row = _selected.isEmpty
        ? _index.entries[_focusedResult] ?? _results.firstOrNull
        : null;
    unawaited(_showResultMenu(clicked: row));
  }

  Future<void> _showResultMenu({
    DesktopEntry? clicked,
    Offset? position,
  }) async {
    if (clicked != null && !_selected.contains(clicked.id)) {
      setState(() {
        _selected
          ..clear()
          ..add(clicked.id);
        _lastPicked = clicked.id;
      });
    }
    final chosen = _chosen;
    if (chosen.isEmpty) return;
    _resultsFocus.requestFocus();
    final scope = widget.source;
    final serial = _pinScope;
    final paths = chosen.map((item) => _index.pathOf(item.id)).toList();
    final row = chosen.length == 1 ? chosen.single : null;
    final anchor =
        Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
    final table = _resultsFocus.context?.findRenderObject() as RenderBox?;
    final globalPosition =
        position ?? table?.localToGlobal(const Offset(24, 67)) ?? Offset.zero;
    final menu = await showMenu<_ResultAction>(
      context: context,
      position: RelativeRect.fromSize(
        anchor.globalToLocal(globalPosition) & const Size(1, 1),
        anchor.size,
      ),
      items: [
        if (row != null)
          _resultItem(
            _ResultAction.parent,
            Icons.folder_open_outlined,
            '打开所在目录',
            shortcut: 'Ctrl+Enter',
          ),
        _resultItem(
          _ResultAction.copy,
          Icons.content_copy_outlined,
          '复制路径',
          shortcut: 'Ctrl+Shift+C',
        ),
        if (row != null) ...[
          _resultItem(_ResultAction.analyze, Icons.grid_view_outlined, '分析空间'),
          _resultItem(
            _ResultAction.searchHere,
            Icons.manage_search_outlined,
            '在此目录搜索',
          ),
          if (row.isDirectory)
            _resultItem(
              _ResultAction.pin,
              Icons.push_pin_outlined,
              _pinnedPaths.contains(paths.single) ? '取消固定目录' : '固定目录',
            ),
        ],
      ],
    );
    if (menu == null ||
        !mounted ||
        !widget.enabled ||
        widget.source != scope ||
        _pinScope != serial) {
      return;
    }
    if (menu == _ResultAction.copy) {
      await _copyPathText(paths.join('\n'));
      return;
    }
    final path = paths.single;
    final id = _index.idOfPath(path);
    final current = _index.entries[id];
    if (current == null) {
      _note('此条目已从当前索引移除。');
      return;
    }
    final folder = current.isDirectory ? current.id : current.parentId;
    switch (menu) {
      case _ResultAction.parent:
        _browseFolder(current.parentId);
      case _ResultAction.analyze:
        widget.onSpace(folder);
      case _ResultAction.searchHere:
        _searchInFolder(folder);
      case _ResultAction.pin:
        if (current.isDirectory) {
          await _setPinned(path, !_pinnedPaths.contains(path));
        }
      case _ResultAction.copy:
        break;
    }
  }

  PopupMenuItem<_ResultAction> _resultItem(
    _ResultAction action,
    IconData icon,
    String label, {
    String? shortcut,
  }) => PopupMenuItem(
    value: action,
    height: 34,
    child: Row(
      children: [
        Icon(icon, size: 16, color: p.secondary),
        const SizedBox(width: 10),
        Expanded(child: Text(label)),
        if (shortcut != null) ...[
          const SizedBox(width: 18),
          Text(shortcut, style: VfText.micro(p.tertiary)),
        ],
      ],
    ),
  );

  Future<void> _operation(
    DesktopDevice device,
    Future<void> Function(DesktopDevice) call,
    String success, {
    bool altersPhone = true,
  }) async {
    if (_working || widget.device?.serial != device.serial) return;
    setState(() => _working = true);
    try {
      await DesktopActivity.instance.run(() => call(device));
      _note(success);
      if (mounted) setState(() => _selected.clear());
    } catch (error) {
      _note(error.toString());
    } finally {
      if (mounted) {
        setState(() => _working = false);
        if (altersPhone) widget.onChanged();
      }
    }
  }

  Future<void> _pull(List<DesktopEntry> chosen) async {
    final source = widget.device;
    if (chosen.isEmpty || source == null) return;
    final entries = [
      for (final entry in chosen)
        (
          path: _index.pathOf(entry.id),
          directory: entry.isDirectory,
          id: entry.id,
          bytes: entry.size,
        ),
    ];
    final local = await getDirectoryPath(confirmButtonText: '保存到此目录');
    if (!mounted || local == null) return;
    await _operation(
      source,
      (device) async {
        for (final entry in entries) {
          var bytes = entry.bytes;
          if (entry.directory) {
            // A folder is allowed time for its recursive size.
            try {
              bytes = (await widget.index.space(entry.id)).total;
            } on StateError {
              // Removed from the index meanwhile, or the index moved on;
              // adb then reports the former and the default time applies.
            }
          }
          await widget.adb.pull(
            device,
            entry.path,
            local,
            directory: entry.directory,
            bytes: bytes,
          );
        }
      },
      '已保存到 $local',
      altersPhone: false,
    );
  }

  Future<void> _push() async {
    final device = widget.device;
    if (device == null) return;
    final folder = _index.pathOf(widget.folder);
    final local = await openFile(confirmButtonText: '上传');
    if (!mounted || local == null) return;
    await _operation(device, (target) async {
      await widget.adb.push(target, local.path, folder);
    }, '已上传到手机');
  }

  Future<void> _rename() async {
    final chosen = _chosen;
    final device = widget.device;
    if (chosen.isEmpty || device == null) return;
    final paths = [
      for (final item in chosen)
        (path: _index.pathOf(item.id), name: item.name),
    ];
    final single = paths.length == 1;
    final value = await _input(
      single ? '重命名' : '批量加前缀',
      single ? '新名称' : '添加到每个名称前',
      single ? paths.single.name : '',
    );
    if (value == null || value.isEmpty || !mounted) return;
    if (value.contains('/') ||
        value == '.' ||
        value == '..' ||
        value.contains('\u0000')) {
      _note('输入有效的文件名。');
      return;
    }
    final plans = [
      for (final item in paths)
        DesktopRename(
          item.path,
          '${item.path.substring(0, item.path.lastIndexOf('/') + 1)}'
          '${single ? value : value + item.name}',
        ),
    ].where((pair) => pair.from != pair.to).toList();
    if (plans.isEmpty) return;
    if (!single &&
        !await _confirm('批量重命名', '为 ${plans.length} 项添加前缀 “$value”。', '重命名')) {
      return;
    }
    if (!mounted) return;
    await _operation(device, (target) async {
      await widget.adb.rename(target, plans);
    }, '已重命名 ${plans.length} 项');
  }

  Future<void> _delete() async {
    final device = widget.device;
    final paths = [
      for (final item in _chosen)
        DesktopDelete(_index.pathOf(item.id), item.isDirectory),
    ];
    if (paths.isEmpty || device == null) return;
    if (!await _confirm('从手机删除', '永久删除所选 ${paths.length} 项及其中的内容。', '删除') ||
        !mounted) {
      return;
    }
    await _operation(device, (target) async {
      await widget.adb.delete(target, paths);
    }, '已删除 ${paths.length} 项');
  }

  List<int> get _trail {
    final ids = <int>[];
    final visited = <int>{};
    var id = widget.folder;
    while (id != 0 && visited.add(id)) {
      final item = _index.entries[id];
      if (item == null) break;
      ids.add(id);
      id = item.parentId;
    }
    return [0, ...ids.reversed];
  }

  int get _filterCount => [
    _global,
    !_recursive,
    _type != 'all',
    _category != null,
    _size.text.trim().isNotEmpty || _maximumSize.text.trim().isNotEmpty,
    _fromMs != null || _beforeMs != null,
    _caseSensitive,
    _showHidden,
    _target != 'name',
  ].where((value) => value).length;

  void _resetFilters() {
    setState(() {
      _recursive = true;
      _global = false;
      _type = 'all';
      _category = null;
      _caseSensitive = false;
      _showHidden = false;
      _target = 'name';
      _sort = 'name';
      _descending = null;
      _size.clear();
      _maximumSize.clear();
      _fromMs = null;
      _beforeMs = null;
    });
    unawaited(_search(clear: true));
  }

  void _searchHelp() {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('搜索语法'),
          content: SizedBox(
            width: 450,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (syntax, explanation) in [
                  ('"工作 日志"', '完整词组'),
                  ('日志 (今日 OR 备份) !ext:tmp', '组合条件与排除扩展名'),
                  ('ext:jpg,png >10mb thismonth', '扩展名、大小和修改时间'),
                  ('path:/Download type:folder', '按路径限定文件夹'),
                  ('name:Report case:yes hidden:yes', '名称、大小写及隐藏文件'),
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(syntax, style: VfText.body(p.ink)),
                        Text(explanation, style: VfText.caption(p.secondary)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _chooseDate(bool start) async {
    final current = start ? _fromMs : _beforeMs;
    final today = DateTime.now();
    final displayed = current == null
        ? today
        : DateTime.fromMillisecondsSinceEpoch(
            current,
          ).subtract(Duration(days: start ? 0 : 1));
    final picked = await showDatePicker(
      context: context,
      initialDate: displayed,
      firstDate: DateTime(1970),
      lastDate: DateTime(2200),
      helpText: start ? '从这一天开始' : '到这一天为止',
    );
    if (!mounted || picked == null) return;
    final bound = DateTime(
      picked.year,
      picked.month,
      picked.day + (start ? 0 : 1),
    );
    setState(() {
      if (start) {
        _fromMs = bound.millisecondsSinceEpoch;
      } else {
        _beforeMs = bound.millisecondsSinceEpoch;
      }
    });
    unawaited(_search(clear: true));
  }

  String? _dateLabel(int? millis, {bool inclusiveEnd = false}) {
    if (millis == null) return null;
    final date = DateTime.fromMillisecondsSinceEpoch(millis);
    final selected = inclusiveEnd
        ? DateTime(date.year, date.month, date.day - 1)
        : date;
    return '${selected.year}-${selected.month.toString().padLeft(2, '0')}-${selected.day.toString().padLeft(2, '0')}';
  }

  static const _categories = {
    'all': '所有文件类别',
    'image': '图片',
    'video': '视频',
    'audio': '音频',
    'doc': '文档',
    'apk': 'APK 安装包',
    'archive': '压缩包',
  };

  /// Mirrors the "is this a query" test in [_search]: a query or any filter
  /// turns the folder listing into results that can span several folders.
  bool get _filtering =>
      _query.text.trim().isNotEmpty ||
      _minimum > 0 ||
      _maximum != null ||
      _type != 'all' ||
      _category != null ||
      _fromMs != null ||
      _beforeMs != null;

  /// Pin actions for the open folder, followed by every pinned folder.
  List<Widget> _pinnedMenuItems() {
    final source = widget.source;
    final current = _index.pathOf(widget.folder);
    final pinned = _pinnedPaths.contains(current);
    // A menu can outlive the index it was built for; drop those requests.
    void run(VoidCallback action) {
      if (mounted && widget.source == source) action();
    }

    void select(String command) {
      if (command.startsWith('@toggle')) {
        final path = command.substring('@toggle'.length);
        final wasPinned = _pinnedPaths.contains(path);
        if (wasPinned || _directoryId(path) != null) {
          run(() => unawaited(_setPinned(path, !wasPinned)));
        }
      } else if (command == '@manage') {
        run(() => unawaited(_managePins()));
      } else {
        final target = _directoryId(command);
        if (target != null) run(() => _browseFolder(target));
      }
    }

    return [
      VfMenuItem<String>(
        autofocus: true,
        label: pinned ? '取消固定当前目录' : '固定当前目录',
        enabled: !_pinWritePending,
        onPressed: () => select('@toggle$current'),
      ),
      if (_pinnedPaths.isNotEmpty) ...[
        const VfMenuDivider(),
        for (final path in _pinnedPaths)
          VfMenuItem<String>(
            label: path == '/' ? '设备根目录' : path,
            enabled: _directoryId(path) != null,
            onPressed: () => select(path),
          ),
        const VfMenuDivider(),
        VfMenuItem<String>(label: '管理固定目录', onPressed: () => select('@manage')),
      ],
    ];
  }

  Future<void> _managePins() async {
    final scope = _pinScope;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final pins = _pinned[scope] ?? const <String>[];
          return AlertDialog(
            title: const Text('固定目录'),
            content: SizedBox(
              width: 440,
              height: 260,
              child: pins.isEmpty
                  ? const Center(child: Text('没有固定的目录'))
                  : ListView.builder(
                      itemCount: pins.length,
                      itemBuilder: (context, i) {
                        final path = pins[i];
                        final missing =
                            _pinScope == scope && _directoryId(path) == null;
                        return ListTile(
                          dense: true,
                          title: Text(
                            path,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: missing ? const Text('当前索引未收录') : null,
                          trailing: VfIconButton(
                            tooltip: '取消固定',
                            icon: Icons.push_pin_outlined,
                            onPressed: _pinWritePending || _pinScope != scope
                                ? null
                                : () async {
                                    final writing = _setPinned(path, false);
                                    setDialogState(() {});
                                    await writing;
                                    if (context.mounted) {
                                      setDialogState(() {});
                                    }
                                  },
                          ),
                        );
                      },
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('完成'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _manageBookmarks() async {
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, dialogState) => AlertDialog(
          title: const Text('搜索收藏'),
          content: SizedBox(
            width: 420,
            height: 300,
            child: ListView.builder(
              itemCount: _bookmarks.length,
              itemBuilder: (context, i) {
                final bookmark = _bookmarks[i];
                return ListTile(
                  dense: true,
                  title: Text(bookmark.name),
                  subtitle: Text(
                    bookmark.query,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: VfIconButton(
                    tooltip: '移除收藏',
                    icon: Icons.close,
                    iconSize: 14,
                    onPressed: () async {
                      final next = _bookmarks
                          .where((item) => item.name != bookmark.name)
                          .toList();
                      try {
                        await widget.store.saveBookmarks(next);
                        if (mounted && context.mounted) {
                          setState(() => _bookmarks = next);
                          dialogState(() {});
                        }
                      } catch (error) {
                        _note('无法更新收藏：$error');
                      }
                    },
                  ),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
  }

  void _sortBy(String column) {
    setState(() {
      if (_sort == column) {
        _descending = !(_descending ?? (column == 'size' || column == 'time'));
      } else {
        _sort = column;
        _descending = null;
      }
    });
    unawaited(_search());
  }

  Future<void> _copyPaths() =>
      _copyPathText(_chosen.map((row) => _index.pathOf(row.id)).join('\n'));

  Future<void> _copyPathText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    _note('已复制路径');
  }

  bool get _canExport {
    final scope = _activeSearch?.folderId;
    return !_exportBusy &&
        !_loading &&
        _error == null &&
        (scope == 0 || _index.entries[scope]?.isDirectory == true) &&
        _debounce?.isActive != true;
  }

  Future<void> _exportResults() async {
    if (!_canExport) return;
    final search = _activeSearch!;
    final source = widget.source;
    final folder = _index.pathOf(search.folderId);
    setState(() => _exportBusy = true);
    try {
      final destination = await chooseCsvDestination('ViewFile-搜索结果.csv');
      if (!mounted || destination == null) return;
      if (!widget.enabled ||
          widget.source != source ||
          _directoryId(folder) != search.folderId) {
        _note('搜索范围已改变，请重新导出。');
        return;
      }
      final count = await DesktopActivity.instance.run(
        () => showCsvExportProgress(
          context,
          title: '导出搜索结果',
          write: (progress, cancelled) => exportSearchCsv(
            _index,
            search,
            destination,
            onProgress: progress,
            isCancelled: () =>
                cancelled() || !mounted || widget.source != source,
          ),
        ),
      );
      if (count != null) _note('已导出 ${countLabel(count)} 项');
    } catch (error) {
      _note('无法导出搜索结果：$error');
    } finally {
      if (mounted) setState(() => _exportBusy = false);
    }
  }

  /// Docks the details panel when there is room; otherwise shows it as a dialog.
  void _toggleDetails(List<DesktopEntry> chosen, bool canAct) {
    if ((context.size?.width ?? 0) >= _detailsDockWidth) {
      setState(() => _showDetails = !_showDetails);
      return;
    }
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => Dialog(
          child: SizedBox(
            width: 320,
            height: 400,
            child: _inspector(
              WorkspaceColors.of(context),
              chosen,
              canAct,
              docked: false,
              onClose: () => Navigator.pop(context),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return const SizedBox.shrink();
    final c = WorkspaceColors.of(context);
    final chosen = _chosen;
    final canWrite = widget.device != null && !_working;
    final canAct =
        canWrite &&
        chosen.isNotEmpty &&
        chosen.every((item) => DesktopAdb.canWrite(_index.pathOf(item.id)));
    final folderPath = _index.pathOf(widget.folder);
    final canPush =
        canWrite &&
        (folderPath == '/storage/emulated/0' ||
            DesktopAdb.canWrite(folderPath));

    return CallbackShortcuts(
      bindings: {
        ...navigationShortcuts(() => this),
        if (_editingPath)
          const SingleActivator(LogicalKeyboardKey.escape): () {
            _closePath();
            _resultsFocus.requestFocus();
          },
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () {
          _closePath();
          _searchFocus.requestFocus();
        },
        const SingleActivator(LogicalKeyboardKey.f2): () {
          if (canAct && !_editingPath) unawaited(_rename());
        },
        if (canAct && !_editingPath)
          const SingleActivator(LogicalKeyboardKey.delete): () {
            if (_resultsFocus.hasFocus) unawaited(_delete());
          },
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: FocusTraversalGroup(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _toolbar(canPush, chosen, canAct),
              if (_pathError case final error?) _pathErrorLine(c, error),
              _searchRow(c, chosen),
              if (_advanced) _filterPanel(c) else const SizedBox(height: 4),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, limits) {
                    final dock =
                        _showDetails && limits.maxWidth >= _detailsDockWidth;
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: CallbackShortcuts(
                            bindings: {
                              if (_tree != null) ...{
                                const SingleActivator(
                                  LogicalKeyboardKey.arrowLeft,
                                ): _collapseFocused,
                                const SingleActivator(
                                  LogicalKeyboardKey.arrowRight,
                                ): _expandFocused,
                              },
                              const SingleActivator(
                                LogicalKeyboardKey.f10,
                                shift: true,
                              ): _showKeyboardResultMenu,
                              const SingleActivator(
                                LogicalKeyboardKey.contextMenu,
                              ): _showKeyboardResultMenu,
                              const SingleActivator(
                                LogicalKeyboardKey.enter,
                                control: true,
                              ): _openParent,
                              const SingleActivator(
                                LogicalKeyboardKey.keyC,
                                control: true,
                                shift: true,
                              ): () {
                                if (_selected.isNotEmpty) {
                                  unawaited(_copyPaths());
                                }
                              },
                            },
                            child: Focus(
                              focusNode: _resultsFocus,
                              skipTraversal: true,
                              child: _table(c, chosen, canAct),
                            ),
                          ),
                        ),
                        if (dock)
                          SizedBox(
                            width: _detailsWidth,
                            child: _inspector(
                              c,
                              chosen,
                              canAct,
                              docked: true,
                              onClose: () =>
                                  setState(() => _showDetails = false),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Path row: history, shortcuts, breadcrumb and the folder-level actions.
  Widget _toolbar(bool canPush, List<DesktopEntry> chosen, bool canAct) {
    final c = WorkspaceColors.of(context);
    final trail = _trail;
    final shortcuts = <(int, String)>[
      (0, '设备根目录'),
      for (final (path, label) in [
        ('/storage/emulated/0', '内部存储'),
        ('/storage/emulated/0/Download', '下载'),
        ('/storage/emulated/0/DCIM', '相机'),
        ('/storage/emulated/0/Documents', '文档'),
      ])
        if (_index.idOfPath(path) case final found?) (found, label),
    ];
    final current = _index.pathOf(widget.folder);
    final pinned = _pinnedPaths.contains(current);
    return SizedBox(
      height: 44,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: LayoutBuilder(
          builder: (context, limits) {
            // Below these widths the path needs the row more than the actions do.
            final iconExport = limits.maxWidth < 600;
            final tight = limits.maxWidth < 440;
            return Row(
              children: [
                VfIconButton(
                  icon: Icons.arrow_back_rounded,
                  tooltip: '后退（Alt+←）',
                  onPressed: _history.adjacent(-1, _directoryId) == null
                      ? null
                      : () => _moveInHistory(-1),
                ),
                VfIconButton(
                  icon: Icons.arrow_forward_rounded,
                  tooltip: '前进（Alt+→）',
                  onPressed: _history.adjacent(1, _directoryId) == null
                      ? null
                      : () => _moveInHistory(1),
                ),
                VfIconButton(
                  icon: Icons.arrow_upward_rounded,
                  tooltip: '上级目录（Alt+↑）',
                  onPressed: trail.length < 2 ? null : _goUp,
                ),
                VfMenuButton(
                  tooltip: '跳转常用位置',
                  icon: Icons.folder_outlined,
                  menuChildren: [
                    for (final (index, (id, label)) in shortcuts.indexed)
                      VfMenuItem<int>(
                        autofocus: index == 0,
                        label: label,
                        onPressed: () => widget.onFolderChanged(id),
                      ),
                  ],
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: _editingPath
                      ? SizedBox(
                          height: 30,
                          child: TextField(
                            key: const ValueKey('desktop-path-editor'),
                            controller: _path,
                            focusNode: _pathFocus,
                            textInputAction: TextInputAction.go,
                            autocorrect: false,
                            enableSuggestions: false,
                            style: VfText.body(c.ink),
                            decoration: InputDecoration(
                              hintText: 'Android 绝对路径',
                              suffixIcon: VfIconButton(
                                icon: Icons.arrow_forward_rounded,
                                iconSize: 14,
                                tooltip: '转到路径（Enter）',
                                onPressed: () => _jumpToPath(_path.text),
                              ),
                              suffixIconConstraints: const BoxConstraints(
                                minWidth: 30,
                                maxHeight: 30,
                              ),
                            ),
                            onChanged: (_) {
                              if (_pathError != null) {
                                setState(() => _pathError = null);
                              }
                            },
                            onSubmitted: _jumpToPath,
                          ),
                        )
                      : Row(
                          children: [
                            Expanded(
                              child: BreadcrumbStrip(
                                child: Row(
                                  children: [
                                    for (final id in trail) ...[
                                      if (id != 0)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 2,
                                          ),
                                          child: Icon(
                                            Icons.chevron_right_rounded,
                                            size: 14,
                                            color: c.tertiary,
                                          ),
                                        ),
                                      _crumb(
                                        id == 0
                                            ? '设备'
                                            : _index.entries[id]!.name,
                                        current: id == widget.folder,
                                        onPressed: id == widget.folder
                                            ? _editPath
                                            : () => widget.onFolderChanged(id),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            VfIconButton(
                              icon: Icons.edit_outlined,
                              iconSize: 14,
                              tooltip: '编辑路径（Ctrl+L）',
                              onPressed: _editPath,
                            ),
                          ],
                        ),
                ),
                const SizedBox(width: 4),
                if (!tight) ...[
                  VfMenuButton(
                    key: const ValueKey('pin-menu'),
                    tooltip: '固定目录',
                    icon: Icons.push_pin_outlined,
                    active: pinned,
                    enabled: !_pinWritePending,
                    menuChildren: _pinnedMenuItems(),
                  ),
                  VfIconButton(
                    icon: Icons.grid_view_outlined,
                    tooltip: '分析当前目录空间',
                    onPressed: () => widget.onSpace(widget.folder),
                  ),
                  VfIconButton(
                    icon: Icons.file_upload_outlined,
                    tooltip: '上传文件到当前目录',
                    onPressed: canPush ? _push : null,
                  ),
                ],
                VfIconButton(
                  icon: Icons.vertical_split_outlined,
                  tooltip: '详情窗格',
                  active: _showDetails,
                  onPressed: () => _toggleDetails(chosen, canAct),
                ),
                const SizedBox(width: 4),
                Tooltip(
                  message: '导出结果为 CSV',
                  child: iconExport
                      ? VfIconButton(
                          icon: Icons.download_outlined,
                          tooltip: '导出 CSV',
                          onPressed: _canExport ? _exportResults : null,
                        )
                      : TextButton.icon(
                          onPressed: _canExport ? _exportResults : null,
                          icon: const Icon(Icons.download_outlined, size: 15),
                          label: const Text('导出 CSV'),
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _crumb(
    String label, {
    required bool current,
    required VoidCallback onPressed,
  }) {
    final c = WorkspaceColors.of(context);
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 26),
        padding: const EdgeInsets.symmetric(horizontal: 5),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: current ? c.ink : c.secondary,
        overlayColor: c.selection,
        textStyle: VfText.body(current ? c.ink : c.secondary).copyWith(
          fontWeight: current ? FontWeight.w500 : FontWeight.w400,
          fontVariations: [FontVariation.weight(current ? 500 : 400)],
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 220),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }

  Widget _pathErrorLine(WorkspaceColors c, String error) => SizedBox(
    key: const ValueKey('path-error'),
    height: 24,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          liveRegion: true,
          child: Text(
            error,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: VfText.caption(c.danger),
          ),
        ),
      ),
    ),
  );

  /// Query field plus the result count, filter toggle, syntax help and bookmarks.
  Widget _searchRow(WorkspaceColors c, List<DesktopEntry> chosen) {
    final count = _results.isEmpty && _sorting > 0
        ? '正在排序…'
        : _loading && _results.isEmpty
        ? '搜索中…'
        : chosen.isEmpty
        ? '${countLabel(_total)} 项'
        : '已选 ${countLabel(chosen.length)} / ${countLabel(_total)} 项';
    final filters = _filterCount;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 8),
      child: Row(
        children: [
          Expanded(
            child: VfSearchField(
              key: const ValueKey('file-search'),
              controller: _query,
              focusNode: _searchFocus,
              hintText: _global ? '搜索整个索引的名称或路径…' : '搜索名称或路径…',
              prefix: Icon(Icons.search_rounded, size: 16, color: c.tertiary),
              trailing: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _query,
                builder: (context, value, _) => value.text.isNotEmpty
                    ? VfIconButton(
                        icon: Icons.close,
                        size: 24,
                        iconSize: 14,
                        tooltip: '清空搜索',
                        onPressed: () {
                          _query.clear();
                          _searchFocus.requestFocus();
                          unawaited(_search(clear: true));
                        },
                      )
                    : const Padding(
                        padding: EdgeInsets.only(right: 8),
                        child: VfKbd('Ctrl F'),
                      ),
              ),
              onChanged: (_) => _scheduleSearch(),
              onSubmitted: (_) => unawaited(_search(clear: true)),
            ),
          ),
          const SizedBox(width: 10),
          VfCount(count),
          const SizedBox(width: 5),
          VfQuietButton(
            open: _advanced,
            tooltip: '高级搜索筛选',
            onPressed: () => setState(() => _advanced = !_advanced),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.tune_rounded, size: 15),
                const SizedBox(width: 5),
                const Text('筛选'),
                if (filters > 0) ...[
                  const SizedBox(width: 5),
                  _filterBadge(c, filters),
                ],
              ],
            ),
          ),
          VfIconButton(
            icon: Icons.help_outline_rounded,
            tooltip: '搜索语法',
            onPressed: _searchHelp,
          ),
          VfMenuButton(
            tooltip: '搜索收藏',
            icon: Icons.bookmark_border_rounded,
            menuChildren: [
              VfMenuItem<int>(
                autofocus: true,
                label: '收藏当前搜索',
                onPressed: () => unawaited(_saveBookmark()),
              ),
              if (_bookmarks.isNotEmpty)
                VfMenuItem<int>(
                  label: '管理收藏',
                  onPressed: () => unawaited(_manageBookmarks()),
                ),
              if (_bookmarks.isNotEmpty) const VfMenuDivider(),
              for (var i = 0; i < _bookmarks.length; i++)
                VfMenuItem<int>(
                  label: _bookmarks[i].name,
                  onPressed: () => _useBookmark(_bookmarks[i]),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _filterBadge(WorkspaceColors c, int count) => Container(
    width: 16,
    height: 16,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: c.interactive,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Text(
      '$count',
      style: VfText.micro(c.onInteractive).copyWith(
        fontSize: 10,
        height: 1,
        fontVariations: const [FontVariation.weight(600)],
      ),
    ),
  );

  Widget _filterPanel(WorkspaceColors c) {
    void apply(VoidCallback change) {
      setState(change);
      unawaited(_search(clear: true));
    }

    Widget dateControl(bool start) {
      final date = _dateLabel(
        start ? _fromMs : _beforeMs,
        inclusiveEnd: !start,
      );
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          VfQuietButton(
            onPressed: () => _chooseDate(start),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.calendar_today_outlined,
                  size: 14,
                  color: c.tertiary,
                ),
                const SizedBox(width: 5),
                Text(date ?? (start ? '开始日期' : '结束日期')),
              ],
            ),
          ),
          if (date != null)
            VfIconButton(
              icon: Icons.close,
              size: 22,
              iconSize: 13,
              tooltip: start ? '清除开始日期' : '清除结束日期',
              onPressed: () => apply(() {
                if (start) {
                  _fromMs = null;
                } else {
                  _beforeMs = null;
                }
              }),
            ),
        ],
      );
    }

    return Container(
      key: const ValueKey('filter-panel'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: c.stripe,
        border: Border(bottom: BorderSide(color: c.line)),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          VfSelect<String>(
            value: _global ? 'all' : 'current',
            prefix: '范围：',
            options: const {'current': '当前目录', 'all': '整个索引'},
            onChanged: (value) => apply(() => _global = value == 'all'),
          ),
          VfSelect<String>(
            value: _target,
            options: const {'name': '按名称匹配', 'path': '按路径匹配'},
            onChanged: (value) => apply(() => _target = value),
          ),
          VfSelect<String>(
            value: _type,
            prefix: '类型：',
            options: const {'all': '所有条目', 'file': '文件', 'folder': '文件夹'},
            onChanged: (value) => apply(() => _type = value),
          ),
          VfSelect<String>(
            value: _category ?? 'all',
            prefix: '类别：',
            options: _categories,
            onChanged: (value) =>
                apply(() => _category = value == 'all' ? null : value),
          ),
          _sizeInput(_size, '最小 MB'),
          _sizeInput(_maximumSize, '最大 MB'),
          dateControl(true),
          dateControl(false),
          VfChipToggle(
            label: '包含子目录',
            selected: _recursive,
            onChanged: (value) => apply(() => _recursive = value),
          ),
          VfChipToggle(
            label: '区分大小写',
            selected: _caseSensitive,
            onChanged: (value) => apply(() => _caseSensitive = value),
          ),
          VfChipToggle(
            label: '显示隐藏项',
            selected: _showHidden,
            onChanged: (value) => apply(() => _showHidden = value),
          ),
          if (_filterCount > 0)
            TextButton(onPressed: _resetFilters, child: const Text('重置筛选')),
        ],
      ),
    );
  }

  Widget _sizeInput(TextEditingController controller, String label) => SizedBox(
    width: 92,
    height: 28,
    child: TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      style: VfText.body(p.ink),
      decoration: InputDecoration(
        hintText: label,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      onChanged: (_) => _scheduleSearch(),
    ),
  );

  /// Column header row with the select-all box and sortable titles.
  Widget _table(WorkspaceColors c, List<DesktopEntry> chosen, bool canAct) {
    return LayoutBuilder(
      builder: (context, limits) {
        final showPath = _filtering && limits.maxWidth >= 640;
        // The share track only means something for rows of the folder tree.
        final showShare = _tree != null && limits.maxWidth >= 640;
        final showTime = limits.maxWidth >= 420;
        // Sorting by path only means something for search hits.
        final otherColumns = !showTime || (!showPath && _tree == null);
        final allChecked =
            _results.isNotEmpty &&
            _results.every((row) => _selected.contains(row.id));
        return Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  height: 32,
                  decoration: BoxDecoration(
                    color: c.stripe,
                    border: Border(
                      top: BorderSide(color: c.line),
                      bottom: BorderSide(color: c.line),
                    ),
                  ),
                  // Line the last title up with the values below it unless the
                  // "other columns" button needs the room.
                  padding: EdgeInsetsDirectional.only(
                    end: otherColumns ? 4 : 14,
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 36,
                        child: Center(
                          child: _results.isEmpty
                              ? null
                              : VfCheckbox(
                                  value: allChecked,
                                  semanticLabel: '全选',
                                  onChanged: (_) => _toggleAll(),
                                ),
                        ),
                      ),
                      Expanded(
                        flex: 3,
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(end: 12),
                          child: _sortTitle('名称', 'name'),
                        ),
                      ),
                      if (showPath)
                        Expanded(
                          flex: 4,
                          child: Padding(
                            padding: const EdgeInsetsDirectional.only(start: 8),
                            child: _sortTitle('路径', 'path'),
                          ),
                        ),
                      if (showShare)
                        SizedBox(width: _shareWidth, child: _headerLabel('占比')),
                      if (showTime)
                        SizedBox(
                          width: _timeWidth,
                          child: _sortTitle('修改时间', 'time', numeric: true),
                        ),
                      SizedBox(
                        width: _sizeWidth,
                        child: _sortTitle('大小', 'size', numeric: true),
                      ),
                      // Sorting by path only means something for search hits.
                      if (otherColumns)
                        VfMenuButton(
                          tooltip: '其他排序列',
                          icon: Icons.sort_rounded,
                          menuChildren: [
                            if (!showPath && _tree == null)
                              VfMenuItem<String>(
                                autofocus: true,
                                label: '按路径排序',
                                selected: _sort == 'path',
                                onPressed: () => _sortBy('path'),
                              ),
                            if (!showTime)
                              VfMenuItem<String>(
                                autofocus: showPath || _tree != null,
                                label: '按修改时间排序',
                                selected: _sort == 'time',
                                onPressed: () => _sortBy('time'),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
                SizedBox(
                  height: 2,
                  child: _loading || _working || _sorting > 0
                      ? const LinearProgressIndicator(minHeight: 2)
                      : ColoredBox(color: c.line),
                ),
                Expanded(
                  child: _error != null
                      ? BlankState(
                          compact: true,
                          icon: Icons.error_outline_rounded,
                          title: '无法读取结果',
                          detail: _error,
                        )
                      : _results.isEmpty && !_loading && _sorting == 0
                      ? (_tree != null
                            ? const BlankState(
                                compact: true,
                                icon: Icons.folder_open_rounded,
                                title: '此目录为空',
                                detail: '没有可显示的条目。',
                              )
                            : const BlankState(
                                compact: true,
                                icon: Icons.search_off_rounded,
                                title: '没有匹配条目',
                                detail: '试试更短的关键词，或放宽筛选条件。',
                              ))
                      : Scrollbar(
                          child: ListView.builder(
                            controller: _scroll,
                            itemExtent: _rowHeight,
                            itemCount: _results.length + (_hasMore ? 1 : 0),
                            itemBuilder: (context, i) {
                              if (i < _results.length) {
                                return _fileRow(
                                  _results[i],
                                  i,
                                  showPath: showPath,
                                  showShare: showShare,
                                  showTime: showTime,
                                  tree: _tree?[i],
                                );
                              }
                              return Center(
                                child: TextButton(
                                  onPressed: _pageLoading ? null : _loadNext,
                                  child: Text(
                                    _pageLoading ? '正在加载更多…' : '加载更多结果',
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                ),
              ],
            ),
            if (chosen.isNotEmpty)
              Positioned(
                left: 0,
                right: 0,
                bottom: 16,
                child: Center(child: _selectionBar(c, chosen, canAct)),
              ),
          ],
        );
      },
    );
  }

  /// Floating actions for the current selection, so the table header stays clean.
  Widget _selectionBar(
    WorkspaceColors c,
    List<DesktopEntry> chosen,
    bool canAct,
  ) {
    return Material(
      color: c.raised,
      elevation: 8,
      shadowColor: c.isDark
          ? Colors.black.withValues(alpha: 0.56)
          : const Color(0x26000000),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: c.line),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '已选 ${countLabel(chosen.length)} 项',
              style: VfText.bodyMedium(c.ink),
            ),
            const SizedBox(width: 10),
            VfQuietButton(
              onPressed: _copyPaths,
              child: const _BarLabel(Icons.content_copy_outlined, '复制路径'),
            ),
            VfQuietButton(
              onPressed: canAct ? () => _pull(chosen) : null,
              tooltip: canAct ? null : '所选条目需位于手机共享存储内',
              child: const _BarLabel(Icons.download_outlined, '下载到电脑'),
            ),
            VfQuietButton(
              onPressed: canAct ? _rename : null,
              tooltip: '重命名（F2）',
              child: const _BarLabel(
                Icons.drive_file_rename_outline_rounded,
                '重命名',
              ),
            ),
            VfQuietButton(
              onPressed: canAct ? _delete : null,
              danger: true,
              tooltip: '删除所选',
              child: const _BarLabel(Icons.delete_outline_rounded, '删除'),
            ),
            VfIconButton(
              icon: Icons.close,
              size: 24,
              iconSize: 14,
              tooltip: '取消选择',
              onPressed: () => setState(() {
                _selected.clear();
                _lastPicked = null;
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sortTitle(String label, String column, {bool numeric = false}) {
    final c = WorkspaceColors.of(context);
    final selected = _viewSort == column;
    final desc = _descending ?? (column == 'size' || column == 'time');
    return InkWell(
      onTap: () => _sortBy(column),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          mainAxisAlignment: numeric
              ? MainAxisAlignment.end
              : MainAxisAlignment.start,
          children: [
            if (numeric && selected) _sortArrow(c, desc),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: VfText.label(selected ? c.ink : c.secondary),
              ),
            ),
            if (!numeric && selected) ...[
              const SizedBox(width: 2),
              _sortArrow(c, desc),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sortArrow(WorkspaceColors c, bool desc) => Icon(
    desc ? Icons.arrow_downward_rounded : Icons.arrow_upward_rounded,
    size: 11,
    color: c.ink,
  );

  void _toggleAll() {
    setState(() {
      if (_results.isNotEmpty && _selected.length >= _results.length) {
        _selected.clear();
        _lastPicked = null;
      } else {
        _selected
          ..clear()
          ..addAll(_results.map((row) => row.id));
        _lastPicked = _results.lastOrNull?.id;
      }
    });
  }

  /// Parent directory shown next to a search hit, relative to the search root
  /// so the informative end of the path survives truncation.
  String _parentLabel(DesktopEntry entry) {
    final parent = _index.pathOf(entry.parentId);
    final root = _global ? '/' : _index.pathOf(widget.folder);
    if (parent == root) return '/';
    if (root != '/' && parent.startsWith('$root/')) {
      return parent.substring(root.length);
    }
    return parent;
  }

  Widget _fileRow(
    DesktopEntry entry,
    int i, {
    required bool showPath,
    required bool showShare,
    required bool showTime,
    _TreeRow? tree,
  }) {
    final c = WorkspaceColors.of(context);
    final path = _index.pathOf(entry.id);
    final checked = _selected.contains(entry.id);
    void open() {
      if (entry.isDirectory) {
        _browseFolder(entry.id);
      } else if (widget.device != null && DesktopAdb.canWrite(path)) {
        unawaited(_pull([entry]));
      }
    }

    return _RowFocus(
      key: ValueKey(entry.id),
      builder: (context, node) => Material(
        color: checked ? c.selection : Colors.transparent,
        child: InkWell(
          focusNode: node,
          onTap: () => _clickRow(entry, i, open, node),
          onFocusChange: (focused) {
            if (focused) _focusedResult = entry.id;
            if (!focused && _focusedResult == entry.id) _focusedResult = null;
          },
          onSecondaryTapUp: (details) => unawaited(
            _showResultMenu(clicked: entry, position: details.globalPosition),
          ),
          focusColor: c.selectionStrong,
          hoverColor: checked ? c.selectionStrong : c.hover,
          child: Stack(
            children: [
              Container(
                height: _rowHeight,
                padding: const EdgeInsetsDirectional.only(end: 14),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: c.line)),
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 36,
                      child: Center(
                        child: VfCheckbox(
                          value: checked,
                          semanticLabel: '选择 ${entry.name}',
                          onChanged: (_) => _toggle(entry),
                        ),
                      ),
                    ),
                    if (tree != null) ...[
                      SizedBox(width: tree.depth * 14.0),
                      SizedBox(
                        width: 20,
                        child: tree.expandable
                            ? _expander(entry, tree.expanded)
                            : null,
                      ),
                    ],
                    Icon(
                      entry.isDirectory
                          ? Icons.folder_rounded
                          : _fileGlyph(entry.name),
                      size: 16,
                      color: entry.isDirectory ? c.folder : c.tertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: Tooltip(
                        message: entry.name,
                        waitDuration: const Duration(milliseconds: 900),
                        child: Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: entry.isDirectory
                              ? VfText.bodyMedium(c.ink)
                              : VfText.body(c.ink),
                        ),
                      ),
                    ),
                    if (showPath)
                      Expanded(
                        flex: 4,
                        child: Padding(
                          padding: const EdgeInsetsDirectional.only(start: 8),
                          child: Tooltip(
                            message: path,
                            waitDuration: const Duration(milliseconds: 900),
                            child: Text(
                              _parentLabel(entry),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: VfText.caption(c.secondary),
                            ),
                          ),
                        ),
                      ),
                    if (showShare)
                      SizedBox(
                        width: _shareWidth,
                        child: _shareBar(tree!.share),
                      ),
                    if (showTime)
                      SizedBox(
                        width: _timeWidth,
                        child: Text(
                          entry.mtimeMs <= 0
                              ? '—'
                              : timeLabel(
                                  DateTime.fromMillisecondsSinceEpoch(
                                    entry.mtimeMs,
                                  ),
                                ),
                          textAlign: TextAlign.right,
                          style: VfText.caption(c.secondary),
                        ),
                      ),
                    _sizeCell(entry, tree),
                  ],
                ),
              ),
              if (checked)
                PositionedDirectional(
                  start: 0,
                  top: 0,
                  bottom: 1,
                  width: 2,
                  child: IgnorePointer(child: ColoredBox(color: c.interactive)),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// Chevron in front of a folder with children; its taps never select the row.
  Widget _expander(DesktopEntry entry, bool expanded) {
    final c = WorkspaceColors.of(context);
    return Tooltip(
      message: expanded ? '折叠（←）' : '展开（→）',
      waitDuration: const Duration(milliseconds: 600),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _toggleExpanded(entry, expand: !expanded),
          child: Center(
            child: Icon(
              expanded
                  ? Icons.keyboard_arrow_down_rounded
                  : Icons.keyboard_arrow_right_rounded,
              size: 16,
              color: c.secondary,
            ),
          ),
        ),
      ),
    );
  }

  /// Right-aligned size. In the tree a folder shows its recursive total.
  Widget _sizeCell(DesktopEntry entry, _TreeRow? tree) {
    final c = WorkspaceColors.of(context);
    final total = entry.isDirectory ? tree?.total : null;
    return SizedBox(
      width: _sizeWidth,
      child: Text(
        entry.isDirectory
            ? (total == null ? '—' : bytesLabel(total))
            : bytesLabel(entry.size),
        textAlign: TextAlign.right,
        style: VfText.caption(
          entry.isDirectory && total == null ? c.tertiary : c.ink,
        ),
      ),
    );
  }

  /// Share of the parent's size: a short track plus the percentage itself.
  ///
  /// A bar alone stays readable where a percentage rounds to "0.0%", so both are
  /// kept; the bar shrinks (not the number) when the window is narrow. [share] is
  /// null when the parent's size is unknown, which reads as "—" rather than 0%.
  Widget _shareBar(double? share) {
    final c = WorkspaceColors.of(context);
    final Widget track = SizedBox(
      width: _shareTrackWidth,
      height: 4,
      child: share == null
          ? null
          : Stack(
              children: [
                // A box without a child takes the smallest allowed size, which
                // in a Stack is zero, so both parts fill explicitly.
                SizedBox.expand(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: c.line,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                if (share > 0)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: FractionallySizedBox(
                      widthFactor: share.clamp(0.07, 1.0),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: c.isDark
                              ? c.secondary
                              : c.ink.withValues(alpha: 0.34),
                          borderRadius: BorderRadius.circular(2),
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
              ],
            ),
    );
    return Tooltip(
      message: share == null ? '父目录大小未知' : '占父目录 ${percentLabel(share)}',
      waitDuration: const Duration(milliseconds: 700),
      // 两段都用 Flexible：窄窗口下先缩短短条、再让数字省略，绝不溢出。
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Flexible(child: Align(alignment: Alignment.centerRight, child: track)),
          const SizedBox(width: 6),
          SizedBox(
            width: _shareLabelWidth,
            child: Text(
              shareLabel(share),
              textAlign: TextAlign.right,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: VfText.caption(c.secondary),
            ),
          ),
        ],
      ),
    );
  }

  /// Column title that cannot be sorted, centered over its column.
  Widget _headerLabel(String label) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Center(
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: VfText.label(p.secondary),
      ),
    ),
  );

  /// Neutral glyph chosen by extension; folders never use it.
  static IconData _fileGlyph(String name) {
    final extension = name.contains('.')
        ? name.split('.').last.toLowerCase()
        : '';
    return switch (extension) {
      'jpg' ||
      'jpeg' ||
      'png' ||
      'gif' ||
      'webp' ||
      'heic' ||
      'bmp' ||
      'svg' => Icons.image_outlined,
      'mp4' ||
      'mkv' ||
      'mov' ||
      'avi' ||
      'webm' ||
      '3gp' => Icons.videocam_outlined,
      'mp3' ||
      'flac' ||
      'aac' ||
      'wav' ||
      'm4a' ||
      'ogg' => Icons.audiotrack_outlined,
      'zip' || 'rar' || '7z' || 'tar' || 'gz' => Icons.folder_zip_outlined,
      'apk' => Icons.android_outlined,
      'pdf' => Icons.picture_as_pdf_outlined,
      'doc' || 'docx' || 'txt' || 'md' || 'rtf' => Icons.description_outlined,
      'xls' || 'xlsx' || 'csv' => Icons.table_view_outlined,
      'ppt' || 'pptx' => Icons.slideshow_outlined,
      _ => Icons.insert_drive_file_outlined,
    };
  }

  /// Side panel for the selection, or for the open folder when nothing is selected.
  Widget _inspector(
    WorkspaceColors c,
    List<DesktopEntry> items,
    bool canAct, {
    required bool docked,
    required VoidCallback onClose,
  }) {
    final item = items.length == 1 ? items.single : null;
    final path = item == null
        ? _index.pathOf(widget.folder)
        : _index.pathOf(item.id);
    final folderName = widget.folder == 0
        ? '设备目录'
        : _index.entries[widget.folder]?.name ?? '目录';
    final title =
        item?.name ?? (items.isEmpty ? folderName : '${items.length} 个条目');
    final kind = item == null
        ? (items.isEmpty ? '当前目录' : '已选择')
        : item.isDirectory
        ? '文件夹'
        : '文件';
    return Container(
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: c.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 44,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 14, end: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text('文件详情', style: VfText.bodyStrong(c.ink)),
                  ),
                  VfIconButton(
                    icon: Icons.close,
                    iconSize: 15,
                    tooltip: '关闭详情',
                    onPressed: onClose,
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 1, thickness: 1, color: c.line),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 16, 14, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: c.stripe,
                      border: Border.all(color: c.line),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      item == null || item.isDirectory
                          ? Icons.folder_rounded
                          : _fileGlyph(item.name),
                      size: 22,
                      color: item == null || item.isDirectory
                          ? c.folder
                          : c.secondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: VfText.title(c.ink),
                  ),
                  const SizedBox(height: 2),
                  Text(kind, style: VfText.caption(c.tertiary)),
                  const SizedBox(height: 16),
                  if (item != null && !item.isDirectory)
                    VfProperty('大小', bytesLabel(item.size)),
                  if (item != null && item.mtimeMs > 0)
                    VfProperty(
                      '修改时间',
                      timeLabel(
                        DateTime.fromMillisecondsSinceEpoch(item.mtimeMs),
                      ),
                    ),
                  if (item != null && !item.isDirectory && items.length == 1)
                    PreviewSection(
                      // 换选中项时 key 跟着变，旧的那份结果会被丢弃、状态从头开始。
                      key: ValueKey('preview-${item.id}-${item.size}-${item.mtimeMs}'),
                      adb: widget.adb,
                      device: widget.device,
                      path: path,
                      name: item.name,
                      size: item.size,
                      mtimeMs: item.mtimeMs,
                    ),
                  if (items.length <= 1)
                    VfProperty('完整路径', path, selectable: true),
                  if (items.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      onPressed: _copyPaths,
                      icon: const Icon(Icons.content_copy_outlined, size: 15),
                      label: const Text('复制路径'),
                    ),
                  ],
                  if (canAct) ...[
                    const SizedBox(height: 6),
                    FilledButton.icon(
                      onPressed: () => _pull(items),
                      icon: const Icon(Icons.download_outlined, size: 16),
                      label: const Text('下载到电脑'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Icon and label of an action in the selection bar.
class _BarLabel extends StatelessWidget {
  const _BarLabel(this.icon, this.label);

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [Icon(icon, size: 15), const SizedBox(width: 6), Text(label)],
  );
}

/// Owns the focus node of one table row, so that a click can focus that row
/// and the arrow keys continue from it. The node dies with the row.
class _RowFocus extends StatefulWidget {
  const _RowFocus({super.key, required this.builder});

  final Widget Function(BuildContext context, FocusNode node) builder;

  @override
  State<_RowFocus> createState() => _RowFocusState();
}

class _RowFocusState extends State<_RowFocus> {
  late final _node = FocusNode();

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _node);
}
