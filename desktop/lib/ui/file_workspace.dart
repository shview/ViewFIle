import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/locations.dart';
import '../core/viewfile_core.dart';
import 'csv_export_dialog.dart';
import 'design.dart';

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

class FileWorkspaceState extends State<FileWorkspace> {
  static const _detailsDockWidth = 795.0;
  static const _fileRowHeight = 34.0;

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
  ButtonStyle get _toolButtonStyle => IconButton.styleFrom(
    minimumSize: const Size.square(32),
    fixedSize: const Size.square(32),
    padding: EdgeInsets.zero,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
  );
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
  var _showDetails = true;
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
      _observeLocation(restore: oldWidget.source != widget.source);
      _editingPath = false;
      _pathError = null;
      _selected.clear();
      _results.clear();
      _total = 0;
      _activeSearch = null;
      _lastPicked = null;
      _focusedResult = null;
      _request++;
      if (widget.enabled) unawaited(_search(clear: true));
    } else if (oldWidget.revision != widget.revision || !oldWidget.enabled) {
      _selected.removeWhere((id) => !_index.entries.containsKey(id));
      _results.removeWhere((row) => !_index.entries.containsKey(row.id));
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
    _debounce?.cancel();
    _revisionRefresh?.cancel();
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
    _activeSearch = null;
    setState(() {
      _loading = true;
      _pageLoading = false;
      _error = null;
      if (clear) {
        _selected.clear();
        _lastPicked = null;
      }
    });
    if (clear && _scroll.hasClients) _scroll.jumpTo(0);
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
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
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
    height: 36,
    child: Row(
      children: [
        Icon(icon, size: 16, color: p.secondary),
        const SizedBox(width: 9),
        Expanded(child: Text(label)),
        if (shortcut != null) ...[
          const SizedBox(width: 18),
          Text(shortcut, style: TextStyle(color: p.secondary, fontSize: 11)),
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
      await call(device);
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
        (path: _index.pathOf(entry.id), directory: entry.isDirectory),
    ];
    final local = await getDirectoryPath(confirmButtonText: '保存到此目录');
    if (!mounted || local == null) return;
    await _operation(
      source,
      (device) async {
        for (final entry in entries) {
          await widget.adb.pull(
            device,
            entry.path,
            local,
            directory: entry.directory,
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
                        SelectableText(
                          syntax,
                          style: TextStyle(
                            fontFamily: 'Consolas',
                            fontSize: 12,
                            color: p.teal,
                          ),
                        ),
                        Text(
                          explanation,
                          style: TextStyle(fontSize: 11, color: p.secondary),
                        ),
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

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return const SizedBox.shrink();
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
              _heading(),
              const SizedBox(height: 14),
              _folderToolbar(canPush),
              if (_pathError case final error?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(9, 4, 9, 0),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      error,
                      style: TextStyle(color: p.danger, fontSize: 12),
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              _searchToolbar(),
              if (_advanced) ...[const SizedBox(height: 6), _filterPanel()],
              const SizedBox(height: 12),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, limits) {
                    final dock =
                        _showDetails && limits.maxWidth >= _detailsDockWidth;
                    return Material(
                      clipBehavior: Clip.antiAlias,
                      color: p.surface,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                        side: BorderSide(color: p.line),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: CallbackShortcuts(
                              bindings: {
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
                                child: _table(chosen, canAct),
                              ),
                            ),
                          ),
                          if (dock)
                            SizedBox(
                              width: 236,
                              child: _inspector(
                                chosen,
                                canAct,
                                docked: true,
                                onClose: () =>
                                    setState(() => _showDetails = false),
                              ),
                            ),
                        ],
                      ),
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

  Widget _heading() => Row(
    children: [
      Expanded(
        child: Text(
          '文件搜索',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: p.ink,
          ),
        ),
      ),
      Tooltip(
        message: '导出结果为 CSV',
        child: OutlinedButton.icon(
          onPressed: _canExport ? _exportResults : null,
          icon: const Icon(Icons.download_outlined, size: 16),
          label: const Text('导出 CSV'),
        ),
      ),
    ],
  );

  Widget _folderToolbar(bool canPush) {
    final names = _trail;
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
    return Row(
      children: [
        IconButton(
          style: _toolButtonStyle,
          icon: const Icon(Icons.arrow_back_rounded, size: 17),
          tooltip: '后退（Alt+←）',
          onPressed: _history.adjacent(-1, _directoryId) == null
              ? null
              : () => _moveInHistory(-1),
        ),
        IconButton(
          style: _toolButtonStyle,
          icon: const Icon(Icons.arrow_forward_rounded, size: 17),
          tooltip: '前进（Alt+→）',
          onPressed: _history.adjacent(1, _directoryId) == null
              ? null
              : () => _moveInHistory(1),
        ),
        IconButton(
          style: _toolButtonStyle,
          icon: const Icon(Icons.arrow_upward_rounded, size: 17),
          tooltip: '上级目录（Alt+↑）',
          onPressed: names.length < 2 ? null : _goUp,
        ),
        PopupMenuButton<int>(
          style: _toolButtonStyle,
          tooltip: '跳转常用位置',
          onSelected: widget.onFolderChanged,
          itemBuilder: (context) => [
            for (final (id, label) in shortcuts)
              PopupMenuItem(value: id, child: Text(label)),
          ],
          icon: const Icon(Icons.folder_outlined, size: 17),
        ),
        const SizedBox(width: 3),
        Expanded(
          child: _editingPath
              ? SizedBox(
                  height: 32,
                  child: TextField(
                    key: const ValueKey('desktop-path-editor'),
                    controller: _path,
                    focusNode: _pathFocus,
                    textInputAction: TextInputAction.go,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: const TextStyle(fontSize: 12),
                    decoration: InputDecoration(
                      hintText: 'Android 绝对路径',
                      suffixIcon: IconButton(
                        icon: const Icon(Icons.arrow_forward_rounded, size: 15),
                        tooltip: '转到路径（Enter）',
                        onPressed: () => _jumpToPath(_path.text),
                      ),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 34,
                        maxHeight: 30,
                      ),
                    ),
                    onChanged: (_) {
                      if (_pathError != null) setState(() => _pathError = null);
                    },
                    onSubmitted: _jumpToPath,
                  ),
                )
              : Container(
                  height: 32,
                  decoration: BoxDecoration(
                    color: p.surface,
                    border: Border.all(color: p.line),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: BreadcrumbStrip(
                          child: Row(
                            children: [
                              for (final id in names) ...[
                                if (id != 0)
                                  Icon(
                                    Icons.chevron_right,
                                    color: p.secondary,
                                    size: 13,
                                  ),
                                TextButton(
                                  onPressed: id == widget.folder
                                      ? _editPath
                                      : () => widget.onFolderChanged(id),
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 170,
                                    ),
                                    child: Text(
                                      id == 0 ? '设备' : _index.entries[id]!.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: id == widget.folder
                                            ? p.ink
                                            : p.secondary,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                      IconButton(
                        style: _toolButtonStyle,
                        tooltip: '编辑路径（Ctrl+L）',
                        icon: const Icon(Icons.edit_outlined, size: 15),
                        onPressed: _editPath,
                      ),
                    ],
                  ),
                ),
        ),
        const SizedBox(width: 7),
        _pinnedMenu(),
        IconButton(
          style: _toolButtonStyle,
          onPressed: () => widget.onSpace(widget.folder),
          icon: const Icon(Icons.grid_view_outlined, size: 17),
          tooltip: '分析当前目录空间',
        ),
        IconButton(
          style: _toolButtonStyle,
          onPressed: canPush ? _push : null,
          icon: const Icon(Icons.file_upload_outlined, size: 18),
          tooltip: '上传文件到当前目录',
        ),
      ],
    );
  }

  Widget _pinnedMenu() {
    final source = widget.source;
    final current = _index.pathOf(widget.folder);
    return PopupMenuButton<(Object, String)>(
      style: _toolButtonStyle,
      tooltip: '固定目录',
      icon: Icon(
        Icons.push_pin_outlined,
        size: 17,
        color: _pinnedPaths.contains(current) ? p.teal : p.secondary,
      ),
      onSelected: (choice) {
        if (choice.$1 != widget.source) return;
        switch (choice.$2) {
          case final command when command.startsWith('@toggle'):
            final path = command.substring('@toggle'.length);
            final pinned = _pinnedPaths.contains(path);
            if (pinned || _directoryId(path) != null) {
              unawaited(_setPinned(path, !pinned));
            }
          case '@manage':
            unawaited(_managePins());
          default:
            final target = _directoryId(choice.$2);
            if (target != null) _browseFolder(target);
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: (source, '@toggle$current'),
          enabled: !_pinWritePending,
          height: 36,
          child: Text(_pinnedPaths.contains(current) ? '取消固定当前目录' : '固定当前目录'),
        ),
        if (_pinnedPaths.isNotEmpty) ...[
          const PopupMenuDivider(),
          for (final path in _pinnedPaths)
            PopupMenuItem(
              value: (source, path),
              enabled: _directoryId(path) != null,
              height: 36,
              child: Tooltip(
                message: path,
                child: Text(
                  path == '/' ? '设备根目录' : path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: (source, '@manage'),
            height: 36,
            child: const Text('管理固定目录'),
          ),
        ],
      ],
    );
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
              width: 435,
              height: 244,
              child: pins.isEmpty
                  ? const Center(child: Text('没有固定的目录'))
                  : ListView.builder(
                      itemCount: pins.length,
                      itemBuilder: (context, i) {
                        final path = pins[i];
                        return ListTile(
                          dense: true,
                          title: Text(
                            path,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle:
                              _pinScope == scope && _directoryId(path) == null
                              ? const Text('当前索引未收录')
                              : null,
                          trailing: IconButton(
                            tooltip: '取消固定',
                            icon: const Icon(Icons.push_pin_outlined, size: 17),
                            onPressed: _pinWritePending || _pinScope != scope
                                ? null
                                : () async {
                                    final writing = _setPinned(path, false);
                                    setDialogState(() {});
                                    await writing;
                                    if (context.mounted) setDialogState(() {});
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

  Widget _searchToolbar() {
    final label = Text(_filterCount == 0 ? '筛选' : '筛选 ($_filterCount)');
    const filterIcon = Icon(Icons.tune, size: 18);
    void toggleFilters() => setState(() => _advanced = !_advanced);
    return Row(
      children: [
        Expanded(
          child: SearchBar(
            controller: _query,
            focusNode: _searchFocus,
            hintText: '搜索文件…',
            leading: Icon(Icons.search, size: 17, color: p.secondary),
            shape: WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
            ),
            constraints: const BoxConstraints(minHeight: 38, maxHeight: 38),
            backgroundColor: WidgetStatePropertyAll(p.raised),
            elevation: const WidgetStatePropertyAll(0),
            padding: const WidgetStatePropertyAll(
              EdgeInsets.symmetric(horizontal: 10),
            ),
            side: WidgetStateProperty.resolveWith(
              (states) => BorderSide(
                color: states.contains(WidgetState.focused) ? p.teal : p.line,
              ),
            ),
            trailing: [
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _query,
                builder: (context, value, _) => value.text.isNotEmpty
                    ? IconButton(
                        style: _toolButtonStyle,
                        icon: const Icon(Icons.close, size: 15),
                        tooltip: '清空搜索',
                        onPressed: () {
                          _query.clear();
                          _searchFocus.requestFocus();
                          unawaited(_search(clear: true));
                        },
                      )
                    : DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(color: p.line),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 2,
                          ),
                          child: Text(
                            'Ctrl F',
                            style: TextStyle(color: p.secondary, fontSize: 10),
                          ),
                        ),
                      ),
              ),
            ],
            onChanged: (_) => _scheduleSearch(),
            onSubmitted: (_) => unawaited(_search(clear: true)),
          ),
        ),
        const SizedBox(width: 7),
        if (_advanced)
          FilledButton.tonalIcon(
            onPressed: toggleFilters,
            icon: filterIcon,
            label: label,
          )
        else
          OutlinedButton.icon(
            onPressed: toggleFilters,
            icon: filterIcon,
            label: label,
          ),
        const SizedBox(width: 5),
        IconButton(
          style: _toolButtonStyle,
          onPressed: _searchHelp,
          icon: const Icon(Icons.help_outline, size: 17),
          tooltip: '搜索语法',
        ),
        PopupMenuButton<int>(
          style: _toolButtonStyle,
          tooltip: '搜索收藏',
          icon: const Icon(Icons.bookmarks_outlined, size: 18),
          onSelected: (i) {
            if (i == -1) {
              unawaited(_saveBookmark());
            } else if (i == -2) {
              unawaited(_manageBookmarks());
            } else {
              _useBookmark(_bookmarks[i]);
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem(value: -1, child: Text('收藏当前搜索')),
            if (_bookmarks.isNotEmpty)
              const PopupMenuItem(value: -2, child: Text('管理收藏')),
            if (_bookmarks.isNotEmpty) const PopupMenuDivider(),
            for (var i = 0; i < _bookmarks.length; i++)
              PopupMenuItem(value: i, child: Text(_bookmarks[i].name)),
          ],
        ),
      ],
    );
  }

  Future<void> _manageBookmarks() async {
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, dialogState) => AlertDialog(
          title: const Text('搜索收藏'),
          content: SizedBox(
            width: 400,
            height: 280,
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
                  trailing: IconButton(
                    tooltip: '移除收藏',
                    icon: const Icon(Icons.close, size: 16),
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

  Widget _filterPanel() {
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
          OutlinedButton(
            onPressed: () => _chooseDate(start),
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            child: Text(date ?? (start ? '开始日期' : '结束日期')),
          ),
          if (date != null)
            IconButton(
              tooltip: start ? '清除开始日期' : '清除结束日期',
              icon: const Icon(Icons.close, size: 14),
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
      padding: const EdgeInsets.fromLTRB(9, 7, 9, 7),
      decoration: BoxDecoration(
        color: p.stripe,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          _choice(
            _global ? 'all' : 'current',
            const {'current': '当前目录', 'all': '整个索引'},
            (value) => apply(() => _global = value == 'all'),
          ),
          _choice(_target, const {
            'name': '按名称匹配',
            'path': '按路径匹配',
          }, (value) => apply(() => _target = value)),
          _choice(_type, const {
            'all': '所有条目',
            'file': '文件',
            'folder': '文件夹',
          }, (value) => apply(() => _type = value)),
          _choice(
            _category ?? 'all',
            _categories,
            (value) => apply(() => _category = value == 'all' ? null : value),
          ),
          _sizeInput(_size, '最小 MB'),
          _sizeInput(_maximumSize, '最大 MB'),
          dateControl(true),
          dateControl(false),
          FilterChip(
            label: const Text('包含子目录'),
            selected: _recursive,
            onSelected: (value) => apply(() => _recursive = value),
          ),
          FilterChip(
            label: const Text('区分大小写'),
            selected: _caseSensitive,
            onSelected: (value) => apply(() => _caseSensitive = value),
          ),
          FilterChip(
            label: const Text('显示隐藏项'),
            selected: _showHidden,
            onSelected: (value) => apply(() => _showHidden = value),
          ),
          if (_filterCount > 0)
            TextButton(onPressed: _resetFilters, child: const Text('重置筛选')),
        ],
      ),
    );
  }

  Widget _sizeInput(TextEditingController controller, String label) => SizedBox(
    width: 68,
    child: TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(
        hintText: label,
        hintStyle: TextStyle(color: p.secondary, fontSize: 11),
        contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      ),
      style: const TextStyle(fontSize: 12),
      onChanged: (_) => _scheduleSearch(),
    ),
  );

  Widget _table(List<DesktopEntry> chosen, bool canAct) => LayoutBuilder(
    builder: (context, limits) => _buildTable(
      chosen,
      canAct,
      showPath: limits.maxWidth >= 475,
      showTime: limits.maxWidth >= 635,
    ),
  );

  Widget _buildTable(
    List<DesktopEntry> chosen,
    bool canAct, {
    required bool showPath,
    required bool showTime,
  }) {
    final resultCount = _loading && _results.isEmpty
        ? '搜索中'
        : '${countLabel(_total)} 项';
    return Column(
      children: [
        SizedBox(
          height: 42,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    '搜索结果',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  chosen.isEmpty
                      ? resultCount
                      : '已选 ${countLabel(chosen.length)} 项',
                  style: metricStyle.copyWith(fontSize: 11, color: p.secondary),
                ),
                if (!showPath || !showTime) ...[
                  const SizedBox(width: 5),
                  PopupMenuButton<String>(
                    style: _toolButtonStyle,
                    tooltip: '其他排序列',
                    icon: const Icon(Icons.sort, size: 16),
                    onSelected: _sortBy,
                    itemBuilder: (context) => [
                      if (!showPath)
                        CheckedPopupMenuItem(
                          checked: _sort == 'path',
                          value: 'path',
                          child: const Text('按路径排序'),
                        ),
                      if (!showTime)
                        CheckedPopupMenuItem(
                          checked: _sort == 'time',
                          value: 'time',
                          child: const Text('按修改时间排序'),
                        ),
                    ],
                  ),
                ],
                if (chosen.isNotEmpty) ...[
                  const SizedBox(width: 5),
                  IconButton(
                    style: _toolButtonStyle,
                    onPressed: _copyPaths,
                    tooltip: '复制路径',
                    icon: const Icon(Icons.content_copy_outlined, size: 15),
                  ),
                  IconButton(
                    style: _toolButtonStyle,
                    tooltip: '下载到电脑',
                    onPressed: canAct ? () => _pull(chosen) : null,
                    icon: const Icon(Icons.download_outlined, size: 17),
                  ),
                  IconButton(
                    style: _toolButtonStyle,
                    tooltip: '重命名（F2）',
                    onPressed: canAct ? _rename : null,
                    icon: const Icon(Icons.drive_file_rename_outline, size: 16),
                  ),
                  IconButton(
                    style: _toolButtonStyle,
                    tooltip: '删除所选',
                    onPressed: canAct ? _delete : null,
                    icon: const Icon(Icons.delete_outline, size: 16),
                  ),
                ],
                IconButton(
                  style: _toolButtonStyle,
                  tooltip: '详情窗格',
                  onPressed: () => _toggleDetails(chosen, canAct),
                  icon: Icon(
                    Icons.vertical_split_outlined,
                    size: 18,
                    color: _showDetails ? p.teal : p.secondary,
                  ),
                ),
              ],
            ),
          ),
        ),
        SizedBox(
          height: 2,
          child: _loading || _working
              ? const LinearProgressIndicator(minHeight: 2)
              : Align(
                  alignment: Alignment.bottomCenter,
                  child: Divider(height: 1, thickness: 1, color: p.rule),
                ),
        ),
        _fileColumns([
          const SizedBox(width: 34),
          Expanded(flex: 5, child: _sortTitle('名称', 'name')),
          if (showPath) Expanded(flex: 4, child: _sortTitle('路径', 'path')),
          if (showTime)
            SizedBox(
              width: 122,
              child: _sortTitle('修改时间', 'time', numeric: true),
            ),
          SizedBox(width: 78, child: _sortTitle('大小', 'size', numeric: true)),
        ], heading: true),
        Expanded(
          child: _error != null
              ? BlankState(
                  icon: Icons.error_outline,
                  title: '无法读取结果',
                  detail: _error,
                )
              : _results.isEmpty && !_loading
              ? const BlankState(
                  icon: Icons.search_off_outlined,
                  title: '没有匹配条目',
                )
              : Scrollbar(
                  child: ListView.builder(
                    controller: _scroll,
                    itemExtent: _fileRowHeight,
                    itemCount: _results.length + (_hasMore ? 1 : 0),
                    itemBuilder: (context, i) {
                      if (i < _results.length) {
                        return _fileRow(
                          _results[i],
                          i,
                          showPath: showPath,
                          showTime: showTime,
                        );
                      }
                      return Center(
                        child: TextButton(
                          onPressed: _pageLoading ? null : _loadNext,
                          child: Text(_pageLoading ? '正在加载更多…' : '加载更多结果'),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  Widget _sortTitle(String label, String column, {bool numeric = false}) {
    final selected = _sort == column;
    final desc = _descending ?? (column == 'size' || column == 'time');
    return InkWell(
      onTap: () => _sortBy(column),
      child: Padding(
        padding: EdgeInsetsDirectional.only(
          start: column == 'path' ? 8 : 0,
          top: 6,
          bottom: 6,
        ),
        child: Row(
          mainAxisAlignment: numeric
              ? MainAxisAlignment.end
              : MainAxisAlignment.start,
          children: [
            if (numeric && selected)
              Icon(
                desc ? Icons.arrow_drop_down : Icons.arrow_drop_up,
                color: p.teal,
                size: 14,
              ),
            Flexible(child: Text(label, overflow: TextOverflow.ellipsis)),
            if (!numeric && selected)
              Icon(
                desc ? Icons.arrow_drop_down : Icons.arrow_drop_up,
                color: p.teal,
                size: 14,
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
      final count = await showCsvExportProgress(
        context,
        title: '导出搜索结果',
        write: (progress, cancelled) => exportSearchCsv(
          _index,
          search,
          destination,
          onProgress: progress,
          isCancelled: () => cancelled() || !mounted || widget.source != source,
        ),
      );
      if (count != null) _note('已导出 ${countLabel(count)} 项');
    } catch (error) {
      _note('无法导出搜索结果：$error');
    } finally {
      if (mounted) setState(() => _exportBusy = false);
    }
  }

  void _toggleDetails(List<DesktopEntry> chosen, bool canAct) {
    if ((context.size?.width ?? 0) >= _detailsDockWidth) {
      setState(() => _showDetails = !_showDetails);
    } else {
      unawaited(
        showDialog<void>(
          context: context,
          builder: (context) => Dialog(
            child: SizedBox(
              width: 315,
              height: 370,
              child: _inspector(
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
  }

  Widget _inspector(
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
    final icon = item == null || item.isDirectory
        ? Icons.folder_outlined
        : Icons.description_outlined;
    return Container(
      decoration: docked
          ? BoxDecoration(
              color: p.raised,
              border: Border(left: BorderSide(color: p.line)),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 42,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(start: 12, end: 9),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '文件详情',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    style: _toolButtonStyle,
                    tooltip: '关闭详情',
                    onPressed: onClose,
                    icon: const Icon(Icons.close, size: 16),
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 1, thickness: 1, color: p.rule),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(13, 15, 13, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Container(
                      decoration: BoxDecoration(
                        color: p.surface,
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(7),
                      ),
                      padding: const EdgeInsets.all(8),
                      child: Icon(icon, size: 20, color: p.teal),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.ink,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  Text(
                    kind,
                    style: TextStyle(color: p.secondary, fontSize: 11),
                  ),
                  const SizedBox(height: 13),
                  if (item != null && !item.isDirectory)
                    _property('大小', bytesLabel(item.size)),
                  if (item != null && item.mtimeMs > 0)
                    _property(
                      '修改时间',
                      timeLabel(
                        DateTime.fromMillisecondsSinceEpoch(item.mtimeMs),
                      ),
                    ),
                  if (items.length <= 1)
                    _property('完整路径', path, selectable: true),
                  if (items.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: _copyPaths,
                      icon: const Icon(Icons.content_copy, size: 14),
                      label: const Text('复制路径'),
                    ),
                  ],
                  if (canAct) ...[
                    const SizedBox(height: 5),
                    FilledButton.tonalIcon(
                      onPressed: () => _pull(items),
                      icon: const Icon(Icons.download_outlined, size: 17),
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

  Widget _property(String key, String value, {bool selectable = false}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(key, style: TextStyle(color: p.secondary, fontSize: 11)),
            if (selectable)
              SelectableText(
                value,
                maxLines: 4,
                style: TextStyle(color: p.ink, fontSize: 11),
              )
            else
              Text(
                value,
                style: metricStyle.copyWith(color: p.ink, fontSize: 12),
              ),
          ],
        ),
      );

  Widget _choice(
    String current,
    Map<String, String> choices,
    ValueChanged<String> changed,
  ) {
    return MenuAnchor(
      builder: (context, controller, child) => OutlinedButton.icon(
        onPressed: () {
          if (controller.isOpen) {
            controller.close();
          } else {
            controller.open();
          }
        },
        icon: const Icon(Icons.arrow_drop_down, size: 18),
        iconAlignment: IconAlignment.end,
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 10),
        ),
        label: Text(choices[current] ?? choices.values.first),
      ),
      menuChildren: [
        for (final item in choices.entries)
          MenuItemButton(
            leadingIcon: item.key == current
                ? const Icon(Icons.check, size: 18)
                : const SizedBox(width: 18),
            onPressed: () => changed(item.key),
            child: Text(item.value),
          ),
      ],
    );
  }

  Widget _fileColumns(List<Widget> children, {bool heading = false}) {
    return Container(
      height: heading ? 32 : _fileRowHeight,
      decoration: BoxDecoration(
        color: heading ? p.raised : null,
        border: Border(bottom: BorderSide(color: heading ? p.line : p.rule)),
      ),
      padding: const EdgeInsetsDirectional.only(end: 13),
      child: DefaultTextStyle(
        style: Theme.of(context).textTheme.bodySmall!.copyWith(
          color: heading ? p.secondary : p.ink,
          fontSize: heading ? 11 : 12,
          fontWeight: heading ? FontWeight.w500 : FontWeight.w400,
        ),
        child: Row(children: children),
      ),
    );
  }

  Widget _fileRow(
    DesktopEntry entry,
    int i, {
    required bool showPath,
    required bool showTime,
  }) {
    final path = _index.pathOf(entry.id);
    final checked = _selected.contains(entry.id);
    void open() {
      if (entry.isDirectory) {
        _browseFolder(entry.id);
      } else if (widget.device != null && DesktopAdb.canWrite(path)) {
        unawaited(_pull([entry]));
      }
    }

    return Material(
      key: ValueKey(entry.id),
      color: checked ? p.selection : p.surface,
      child: InkWell(
        onTap: () {
          if (!_resultsFocus.hasFocus) _resultsFocus.requestFocus();
          _pick(entry, i);
        },
        onDoubleTap: open,
        onFocusChange: (focused) {
          if (focused) _focusedResult = entry.id;
          if (!focused && _focusedResult == entry.id) _focusedResult = null;
        },
        onSecondaryTapUp: (details) => unawaited(
          _showResultMenu(clicked: entry, position: details.globalPosition),
        ),
        focusColor: p.teal.withValues(alpha: .17),
        hoverColor: checked ? p.teal.withValues(alpha: .08) : p.hover,
        child: Stack(
          children: [
            _fileColumns([
              SizedBox(
                width: 34,
                child: Checkbox(
                  value: checked,
                  semanticLabel: '选择 ${entry.name}',
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: (_) => _toggle(entry),
                ),
              ),
              Expanded(
                flex: 5,
                child: Row(
                  children: [
                    Icon(
                      entry.isDirectory
                          ? Icons.folder_outlined
                          : Icons.description_outlined,
                      size: 16,
                      color: checked || entry.isDirectory
                          ? p.teal
                          : p.secondary,
                    ),
                    SizedBox(width: 6),
                    Expanded(
                      child: Tooltip(
                        message: entry.name,
                        child: Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (showPath)
                Expanded(
                  flex: 4,
                  child: Tooltip(
                    message: path,
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: p.secondary),
                      ),
                    ),
                  ),
                ),
              if (showTime)
                SizedBox(
                  width: 122,
                  child: Text(
                    entry.mtimeMs <= 0
                        ? '—'
                        : timeLabel(
                            DateTime.fromMillisecondsSinceEpoch(entry.mtimeMs),
                          ),
                    textAlign: TextAlign.right,
                    style: metricStyle.copyWith(color: p.secondary),
                  ),
                ),
              SizedBox(
                width: 78,
                child: Text(
                  entry.isDirectory ? '—' : bytesLabel(entry.size),
                  textAlign: TextAlign.right,
                  style: metricStyle,
                ),
              ),
            ]),
            if (checked)
              PositionedDirectional(
                start: 0,
                top: 0,
                bottom: 1,
                width: 2,
                child: IgnorePointer(child: ColoredBox(color: p.teal)),
              ),
          ],
        ),
      ),
    );
  }
}
