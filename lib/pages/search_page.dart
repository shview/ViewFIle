import 'dart:async';
import 'dart:io' show Directory, File, IOSink;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/engine_api.dart';
import '../utils/archive_support.dart';
import '../utils/file_category_store.dart';
import '../utils/format.dart';
import '../utils/recent_search_folders.dart';
import '../utils/search_bookmarks.dart';
import '../utils/search_csv.dart';
import 'batch_rename_page.dart';
import 'bookmarks_page.dart';
import 'dest_picker_page.dart';
import 'image_viewer_page.dart';
import 'media_viewer_page.dart';
import 'search_bookmarks_dialog.dart';
import 'search_folder_sheet.dart';
import 'text_preview_page.dart';

const _kSdcard = '/storage/emulated/0';
const _lastSevenDays = 'last7days';
const _largeFileMb = 100;

enum _ResultAction { browseParent, searchParent, copyPath }

typedef _SearchArguments = ({
  String query,
  List<String>? scopes,
  String sortKey,
  bool sortDesc,
  String? category,
  bool hideDot,
  bool caseSensitive,
});

const _imageExts = {
  'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp', 'dng', 'avif',
};
const _videoExts = {
  'mp4', 'mkv', 'avi', 'mov', 'webm', '3gp', 'm4v', 'flv', 'ts', 'mpeg', 'mpg',
};
const _audioExts = {
  'mp3', 'flac', 'wav', 'ogg', 'm4a', 'aac', 'opus', 'amr', 'wma', 'mid',
};
const _textExts = {
  'txt', 'log', 'md', 'json', 'xml', 'csv', 'html', 'htm', 'js', 'ts', 'mjs',
  'css', 'scss', 'yml', 'yaml', 'ini', 'conf', 'cfg', 'properties', 'prop',
  'toml', 'gradle', 'sh', 'bat', 'ps1', 'py', 'rb', 'java', 'kt', 'kts',
  'c', 'h', 'cpp', 'hpp', 'cs', 'go', 'rs', 'swift', 'php', 'sql', 'svg',
};

bool _extIn(String name, Set<String> set) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && set.contains(name.substring(dot + 1).toLowerCase());
}

/// 搜索专页：复杂配置（范围/大小写/类型/大小/时间可视化）+ 懒加载结果
class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    this.initialDir = _kSdcard,
    this.initialQuery = '',
    this.folderScope = false,
    this.appScope,
    this.onBrowse,
  });

  final String initialDir;
  final String initialQuery;
  /// 从“在此文件夹内搜索”进入：以 [initialDir] 为范围（当前目录），
  /// 不沿用上次保存的范围
  final bool folderScope;
  /// 按应用检索：{pkg, label, dirs}
  final Map<String, dynamic>? appScope;
  /// 请求主页浏览某路径（目录 / 压缩包虚拟路径）
  final void Function(String path)? onBrowse;

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  final _api = EngineApi();
  final _q = TextEditingController();
  final _focus = FocusNode();
  Timer? _debounce;

  // 配置（持久化）
  int _scopeMode = 1; // 0=当前目录 1=全盘 2=当前界面
  bool _caseSensitive = false;
  String? _category;
  /// 用户在设置里配置的文件类别（含内置 6 类）。
  List<FileCategory> _categories = defaultCategories(); // ignore: prefer_final_fields
  /// 当前选中类别对应的扩展名集合（空集合=不过滤）。
  Set<String> _categoryExtensions = const {};
  final _sizeMin = TextEditingController();
  final _sizeMax = TextEditingController();
  String? _dateMode;
  final _dateFrom = TextEditingController(); // yyyy-MM-dd
  final _dateTo = TextEditingController();
  bool _showHidden = false;
  bool _cfgExpanded = false;
  bool _choosingFolder = false;
  int _pathLines = 3; // 路径显示行数：1/2/3，0=自适应完整展开

  /// 排序键：`relevance` 保留引擎给的相关度序（完全相等 > 前缀 > 子串，档内按名），
  /// `name` 才是严格字母序；`size` / `time` 按大小与修改时间。
  String _sortKey = 'relevance';
  bool _sortDesc = false;

  String _scopeDir = _kSdcard;
  Map<String, dynamic>? _appScope;

  // 结果（懒加载会话）
  int _sessId = -1;
  int _sessTotal = 0;
  static const _pageSize = 300;
  final _pages = <int, List<Map<dynamic, dynamic>>>{};
  final _stalePages = <int>{};
  final _pendingPages = <(int, int)>{};
  StreamSubscription<Map<dynamic, dynamic>>? _indexEvents;
  int _publishedRevision = -1;
  bool _prefsLoaded = false;
  bool _queryInFlight = false;
  int _querySeq = 0;
  int _settledQuerySeq = -1;
  _SearchArguments? _settledEngineQuery;
  bool _sessionRebuilding = false;
  bool _searching = false;
  List<Map<dynamic, dynamic>> _localResults = const []; // scope2 / appScope 入口
  List<Map<dynamic, dynamic>> _viewBase = const [];
  List<String> _history = const [];

  // 多选
  bool _selecting = false;
  final Set<String> _selected = {};
  String? _anchorPath;
  bool _exporting = false;
  int _exportDone = 0;
  int _exportTotal = 0;

  bool get _hasQuery => _builtQuery.isNotEmpty || _category != null;

  bool get _canExport =>
      !_exporting && !_queryInFlight && _debounce?.isActive != true &&
      _settledQuerySeq == _querySeq &&
      (_sessId >= 0
          ? _settledEngineQuery != null && _sessTotal > 0
          : _localResults.isNotEmpty);

  bool get _hasPanelFilters =>
      _category != null || _caseSensitive || _dateMode != null ||
      [_sizeMin, _sizeMax, _dateFrom, _dateTo].any((field) => field.text.isNotEmpty);

  @override
  void initState() {
    super.initState();
    _q.text = widget.initialQuery;
    _scopeDir = widget.initialDir;
    _appScope = widget.appScope;
    _indexEvents = _api.scanEvents().listen(_onIndexEvent, onError: (_) {});
    _loadPrefs();
    _loadHistory();
  }

  void _onIndexEvent(Map<dynamic, dynamic> event) {
    if (!mounted || event['type'] != 'indexPublished') return;
    final revision = (event['revision'] as num?)?.toInt();
    if (revision == null || revision <= _publishedRevision) return;
    _publishedRevision = revision;
    if (_prefsLoaded && _hasQuery) unawaited(_runQuery(seamless: true));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _indexEvents?.cancel();
    _q.dispose();
    _focus.dispose();
    _sizeMin.dispose();
    _sizeMax.dispose();
    _dateFrom.dispose();
    _dateTo.dispose();
    super.dispose();
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _scopeMode = p.getInt('searchScope') ??
          (_appScope != null ? 0 : 1);
      // “当前界面”只在本页已有结果内过滤，新开的页面没有基底：不恢复，回退到全盘
      if (_scopeMode == 2) _scopeMode = 1;
      if (widget.folderScope) _scopeMode = 0;
      _caseSensitive = p.getBool('searchCase') ?? false;
      final cat = p.getString('searchCategory');
      _category = (cat == null || cat.isEmpty) ? null : cat;
      _sizeMin.text = p.getString('searchSizeMin') ?? '';
      _sizeMax.text = p.getString('searchSizeMax') ?? '';
      // 相对时间（今天 / 昨天 / 本周 …）不跨会话保留：隔天恢复会悄悄过滤成别的日期
      _dateMode = null;
      _dateFrom.text = p.getString('searchDateFrom') ?? '';
      _dateTo.text = p.getString('searchDateTo') ?? '';
      _showHidden = p.getBool('showHidden') ?? false;
      _pathLines = p.getInt('pathLines') ?? 3;
      _sortKey = p.getString('sortKey') ?? 'relevance';
      _sortDesc = p.getBool('sortDesc') ?? false;
      _prefsLoaded = true;
    });
    _runQuery();
  }

  Future<void> _saveCfg() async {
    final p = await SharedPreferences.getInstance();
    // “当前界面”依赖本页当前的列表，不持久化（下次打开回退到全盘）
    await p.setInt('searchScope', _scopeMode == 2 ? 1 : _scopeMode);
    await p.setBool('searchCase', _caseSensitive);
    await p.setString('searchCategory', _category ?? '');
    await p.setString('searchSizeMin', _sizeMin.text);
    await p.setString('searchSizeMax', _sizeMax.text);
    await p.remove('searchDateMode'); // 相对时间不跨会话保留
    await p.setString('searchDateFrom', _dateFrom.text);
    await p.setString('searchDateTo', _dateTo.text);
  }

  Future<void> _loadHistory() async {
    final p = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() => _history = p.getStringList('searchHistory') ?? const []);
    }
  }

  Future<void> _recordHistory() async {
    final q = _q.text.trim();
    if (q.length < 2) return;
    final p = await SharedPreferences.getInstance();
    final list = [..._history.where((h) => h != q), q];
    if (list.length > 20) list.removeRange(0, list.length - 20);
    await p.setStringList('searchHistory', list);
    if (mounted) setState(() => _history = list);
  }

  // ---------- 查询 ----------

  static final _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  double? _sizeMb(TextEditingController field) {
    final mb = double.tryParse(field.text.trim());
    return mb != null && mb.isFinite && mb > 0 ? mb : null;
  }

  DateTime? _inputDate(TextEditingController field) {
    final input = field.text.trim();
    if (!_datePattern.hasMatch(input)) return null;
    final date = DateTime.tryParse(input);
    return date != null && _formatDate(date) == input ? date : null;
  }

  String _formatDate(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-${_two(date.month)}-${_two(date.day)}';

  DateTime _dateOffset(DateTime date, int days) =>
      DateTime(date.year, date.month, date.day + days);

  String get _builtQuery {
    final parts = <String>[_q.text.trim()];
    final min = _sizeMb(_sizeMin);
    final max = _sizeMb(_sizeMax);
    if (min != null) parts.add('>=${min.toStringAsFixed(0)}mb');
    if (max != null) parts.add('<=${max.toStringAsFixed(0)}mb');
    if (_dateMode == _lastSevenDays) {
      final now = DateTime.now();
      parts.add('>=${_formatDate(_dateOffset(now, -6))}');
      parts.add('<=${_formatDate(now)}');
    } else if (_dateMode != null) {
      parts.add(_dateMode!);
    }
    final from = _inputDate(_dateFrom);
    final to = _inputDate(_dateTo);
    // 起始日用 >=：引擎把 >2024-01-01 解释为“该日结束之后”，会把当天排除
    if (from != null) parts.add('>=${_formatDate(from)}');
    if (to != null) parts.add('<=${_formatDate(to)}');
    return parts.where((s) => s.isNotEmpty).join(' ');
  }

  void _onQueryChanged() {
    _debounce?.cancel();
    setState(() {
      ++_querySeq;
      _queryInFlight = false;
      _debounce = Timer(const Duration(milliseconds: 120), _runQuery);
    });
  }

  Future<void> _runQuery({bool seamless = false}) async {
    if (!mounted || !_prefsLoaded) return;
    _debounce?.cancel();
    final seq = ++_querySeq;
    _queryInFlight = false;
    // 按应用检索的空查询：显示入口目录
    if (_appScope != null && !_hasQuery) {
      final dirs = List<String>.from(_appScope!['dirs']);
      setState(() {
        _settledQuerySeq = seq;
        _settledEngineQuery = null;
        _localResults = dirs
            .map((d) => <dynamic, dynamic>{
                  'path': d,
                  'name': d.contains('/Android/data/')
                      ? 'Android/data'
                      : d.contains('/Android/obb/')
                          ? 'Android/obb'
                          : d.substring(d.lastIndexOf('/') + 1),
                  'isDir': true,
                  'size': 0,
                  'mtime': 0,
                })
            .toList();
        _viewBase = _localResults;
        _sessId = -1;
        _sessTotal = 0;
        _searching = false;
        _pages.clear();
        _stalePages.clear();
      });
      return;
    }
    if (!_hasQuery) {
      setState(() {
        _settledQuerySeq = seq;
        _settledEngineQuery = null;
        _localResults = const [];
        _sessId = -1;
        _sessTotal = 0;
        _searching = false;
        _pages.clear();
        _stalePages.clear();
      });
      return;
    }
    // 当前界面：在基底内本地过滤
    if (_appScope == null && _scopeMode == 2) {
      final text = _q.text.trim();
      final needle = _caseSensitive ? text : text.toLowerCase();
      final min = _sizeMb(_sizeMin);
      final max = _sizeMb(_sizeMax);
      final (from, to) = _localDateBounds(DateTime.now());
      setState(() {
        _settledQuerySeq = seq;
        _settledEngineQuery = null;
        _localResults = _viewBase.where((e) {
          final size = (e['size'] as num?) ?? 0;
          final modified = (e['mtime'] as num?) ?? 0;
          return (min == null || size >= min.roundToDouble() * 1048576) &&
              (max == null || size <= max.roundToDouble() * 1048576) &&
              (from == null || modified >= from) &&
              (to == null || modified < to) &&
              _matchLocal(e, needle);
        }).toList();
        _sessId = -1;
        _sessTotal = 0;
        _searching = false;
        _pages.clear();
        _stalePages.clear();
      });
      return;
    }
    final arguments = _captureSearchArguments();
    setState(() {
      _queryInFlight = true;
      if (!seamless) _searching = true;
    });
    try {
      final r = await _startEngineQuery(arguments);
      if (!mounted || seq != _querySeq) return;
      final total = (r['total'] as num?)?.toInt() ?? 0;
      setState(() {
        _sessId = (r['id'] as num?)?.toInt() ?? -1;
        _settledQuerySeq = seq;
        _settledEngineQuery = _sessId >= 0 ? arguments : null;
        _sessTotal = total;
        _searching = false;
        _localResults = const [];
        _stalePages.clear();
        if (seamless && total > 0) {
          // 保留旧页，滚动到的页有新数据时原位替换。
          _pages.removeWhere((page, _) => page * _pageSize >= total);
          _stalePages.addAll(_pages.keys);
        } else {
          _pages.clear();
        }
      });
    } catch (error) {
      if (mounted && seq == _querySeq) {
        setState(() => _searching = false);
        debugPrint('[ViewFile] 搜索失败: $error');
      }
    } finally {
      if (seq == _querySeq) _queryInFlight = false;
    }
  }

  _SearchArguments _captureSearchArguments() {
    List<String>? scopes;
    if (_appScope != null) {
      scopes = List<String>.unmodifiable(_appScope!['dirs'] as List);
    } else if (_scopeMode == 0) {
      scopes = List.unmodifiable([_scopeDir]);
    }
    return (
      query: _builtQuery,
      scopes: scopes,
      sortKey: _sortKey,
      sortDesc: _sortDesc,
      category: _category,
      hideDot: !_showHidden,
      caseSensitive: _caseSensitive,
    );
  }

  Future<Map<String, dynamic>> _startEngineQuery(
    _SearchArguments arguments, {
    bool forExport = false,
  }) => _api.searchStart(
    arguments.query,
    scopes: arguments.scopes,
    sortKey: arguments.sortKey,
    sortDesc: arguments.sortDesc,
    category: arguments.category,
    hideDot: arguments.hideDot,
    caseSensitive: arguments.caseSensitive,
    forExport: forExport,
    // 类别在界面上是「名称 + 扩展名集合」，引擎只认扩展名集合（与 category 叠加取交集）。
    extensions: _categoryExtensions,
  );

  (int?, int?) _localDateBounds(DateTime now) {
    final tomorrow = _dateOffset(now, 1);
    var (DateTime? from, DateTime? to) = switch (_dateMode) {
      'today' => (_dateOffset(now, 0), tomorrow),
      'yesterday' => (_dateOffset(now, -1), _dateOffset(now, 0)),
      'thisweek' => (_dateOffset(now, 1 - now.weekday), tomorrow),
      'thismonth' => (DateTime(now.year, now.month), tomorrow),
      'thisyear' => (DateTime(now.year), tomorrow),
      _lastSevenDays => (_dateOffset(now, -6), tomorrow),
      _ => (null, null),
    };
    final customFrom = _inputDate(_dateFrom);
    // 与引擎一致：起始日当天 0 点起（含当天）
    if (customFrom != null && (from == null || customFrom.isAfter(from))) {
      from = customFrom;
    }
    final customTo = _inputDate(_dateTo);
    if (customTo != null) {
      final nextDay = _dateOffset(customTo, 1);
      if (to == null || nextDay.isBefore(to)) to = nextDay;
    }
    return (from?.millisecondsSinceEpoch, to?.millisecondsSinceEpoch);
  }

  bool _matchLocal(Map e, String needle) {
    final name = (e['name'] as String? ?? '');
    final hit = _caseSensitive
        ? name.contains(needle)
        : name.toLowerCase().contains(needle);
    if (!hit) return false;
    if (!_showHidden && name.startsWith('.')) return false;
    if (_category != null && !_matchCategoryLocal(e)) return false;
    return true;
  }

  bool _matchCategoryLocal(Map e) {
    final name = (e['name'] as String? ?? '');
    // 配置里的类别直接按它的扩展名集合过滤；配置缺失时沿用内置规则兜底。
    if (_categoryExtensions.isNotEmpty) return _extIn(name, _categoryExtensions);
    switch (_category) {
      case 'image':
        return _extIn(name, _imageExts);
      case 'video':
        return _extIn(name, _videoExts);
      case 'audio':
        return _extIn(name, _audioExts);
      case 'doc':
        return _extIn(name, _textExts) ||
            _extIn(name, const {'pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'epub', 'mobi'});
      case 'apk':
        return _extIn(name, const {'apk', 'xapk', 'apks'});
      case 'archive':
        return _extIn(name, const {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'});
      default:
        return true;
    }
  }

  Map<dynamic, dynamic>? _lazyRowAt(int i) {
    if (i >= _sessTotal) return null;
    final page = i ~/ _pageSize;
    final rows = _pages[page];
    if (rows == null || _stalePages.contains(page)) _fetchPage(page);
    if (rows == null) return null;
    final idx = i - page * _pageSize;
    return idx < rows.length ? rows[idx] : null;
  }

  Future<void> _fetchPage(int page) async {
    final id = _sessId;
    final request = (id, page);
    if (id < 0 || !_pendingPages.add(request)) return;
    try {
      final rows = await _api.searchPage(id, page * _pageSize, _pageSize);
      if (!mounted || id != _sessId) return;
      if (rows.isEmpty && page * _pageSize < _sessTotal) {
        if (_sessionRebuilding || _queryInFlight) return;
        _sessionRebuilding = true;
        try {
          await _runQuery(seamless: true);
        } finally {
          _sessionRebuilding = false;
        }
        return;
      }
      setState(() {
        _pages[page] = rows;
        _stalePages.remove(page);
        while (_pages.length > 48) {
          final first = _pages.keys.first;
          _pages.remove(first);
          _stalePages.remove(first);
        }
      });
    } catch (error) {
      debugPrint('[ViewFile] 搜索分页失败: $error');
    } finally {
      _pendingPages.remove(request);
    }
  }

  // ---------- 多选 ----------

  List<Map<dynamic, dynamic>> _loadedView() {
    if (_sessId >= 0) {
      final out = <Map<dynamic, dynamic>>[];
      for (var i = 0; i < _sessTotal; i++) {
        final row = _lazyRowAt(i);
        if (row == null) break;
        out.add(row);
      }
      return out;
    }
    return _localResults;
  }

  void _enterSelection(String path) => setState(() {
        _selecting = true;
        _selected.add(path);
        _anchorPath = path;
      });

  void _toggleSel(String path) => setState(() {
        if (!_selected.remove(path)) _selected.add(path);
        _anchorPath = path;
      });

  void _rangeSelTo(String path) {
    final paths = _loadedView().map((e) => e['path'] as String).toList();
    final a = paths.indexOf(_anchorPath ?? path);
    final b = paths.indexOf(path);
    if (a < 0 || b < 0) return;
    final lo = a < b ? a : b, hi = a < b ? b : a;
    setState(() => _selected.addAll(paths.sublist(lo, hi + 1)));
  }

  void _exitSelection() => setState(() {
        _selecting = false;
        _selected.clear();
        _anchorPath = null;
      });

  void _selectAll() {
    // 引擎会话一律取全量路径：没滚动到的页还没加载，_loadedView 只有已加载的前几页
    final id = _sessId;
    if (id >= 0) {
      _api.searchPaths(id).then((paths) {
        if (!mounted || _sessId != id) return;
        setState(() => _selected.addAll(paths));
      });
      return;
    }
    setState(() {
      _selected.addAll(_localResults.map((e) => e['path'] as String));
    });
  }

  void _selectNone() => setState(() => _selected.clear());

  void _invertSelection() => setState(() {
        final next = _loadedView()
            .where((e) => !_selected.contains(e['path']))
            .map((e) => e['path'] as String)
            .toSet();
        _selected
          ..clear()
          ..addAll(next);
      });

  List<Map<dynamic, dynamic>> get _selectedItems => _loadedView()
      .where((e) => _selected.contains(e['path'] as String?))
      .toList(growable: false);

  bool get _allSelAreFiles =>
      _selectedItems.isNotEmpty &&
      _selectedItems.every((e) => e['isDir'] != true);

  Future<void> _shareSel() async {
    final err = await _api.share(_selected.toList());
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _copySelPaths() async {
    await Clipboard.setData(ClipboardData(text: _selected.join('\n')));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('已复制路径'), duration: Duration(seconds: 1)));
    }
  }

  /// 压缩包内条目（虚拟路径）不能单独复制/移动/删除/改名：剔除并提示，
  /// 返回可以操作的路径
  List<String> _realPaths(List<String> paths) {
    final real = paths.where((p) => !VFArchives.isVirtual(p)).toList();
    if (real.length != paths.length) {
      _notify('压缩包内的条目不能单独删除、复制、移动或改名，'
          '已跳过 ${paths.length - real.length} 项');
    }
    return real;
  }

  Future<void> _transferSel({required bool move}) async {
    final paths = _realPaths(_selected.toList());
    if (paths.isEmpty) return;
    final dest = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => DestPickerPage(
          title: move ? '移动到...' : '复制到...',
          initialDir: _scopeDir,
        ),
      ),
    );
    if (dest == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content:
          Text('${move ? '移动' : '复制'} ${paths.length} 项到 $dest ...'),
      duration: const Duration(seconds: 2),
    ));
    final r = await _api.transfer(paths, dest, move: move);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: r['ok'] == true
          ? Text("已${move ? '移动' : '复制'} ${r['succeeded']} 项")
          : Text(opFailureText(r, move ? '移动' : '复制',
              (done, failed) => '部分失败：$done 成功，$failed 失败')),
    ));
    if (r['ok'] == true) {
      _exitSelection();
      if (_hasQuery) _runQuery();
    }
  }

  Future<void> _deleteSel() async {
    final paths = _realPaths(_selected.toList());
    if (paths.isEmpty) return;
    final n = paths.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('永久删除？'),
        content: Text('选中的 $n 项将被删除，不可恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final r = await _api.delete(paths);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(r['ok'] == true
            ? '已删除 $n 项'
            : opFailureText(
                r, '删除', (_, _) => '部分失败：${r['error'] ?? '部分项目失败'}'))));
    _exitSelection();
    if (_hasQuery) _runQuery();
  }

  // ---------- CSV 导出 ----------

  /// 全量结果导出到 Download/viewfile_export_*.csv（UTF-8 BOM，Excel 兼容）
  Future<void> _exportCsv() async {
    if (!_canExport) return;
    final arguments = _sessId >= 0 ? _settledEngineQuery : null;
    final localRows = _localResults;
    var total = arguments == null ? localRows.length : _sessTotal;
    setState(() {
      _exporting = true;
      _exportDone = 0;
      _exportTotal = total;
    });

    final now = DateTime.now();
    final date = '${now.year}${_two(now.month)}${_two(now.day)}';
    final time = '${_two(now.hour)}${_two(now.minute)}${_two(now.second)}';
    final name = 'viewfile_export_${date}_${time}_${now.microsecondsSinceEpoch}.csv';
    const download = '$_kSdcard/Download';
    final partial = File('$download/.$name.part');
    IOSink? sink;
    var exportId = -1;
    try {
      if (arguments != null) {
        final pinned = await _startEngineQuery(arguments, forExport: true);
        exportId = (pinned['id'] as num?)?.toInt() ?? -1;
        if (exportId < 0) throw StateError('已有导出任务正在进行');
        total = (pinned['total'] as num?)?.toInt() ?? 0;
        if (total == 0) throw StateError('当前查询没有可导出的结果');
        if (mounted) setState(() => _exportTotal = total);
      }
      final output = partial.openWrite();
      sink = output;
      unawaited(output.done.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
      output.write('\ufeff名称,路径,类型,大小(字节),修改时间\r\n');

      void writeRow(Map row) {
        final name = escapeSearchCsvCell(row['name'], spreadsheetText: true);
        final path = escapeSearchCsvCell(row['path']);
        final modified = escapeSearchCsvCell(fmtDate(((row['mtime'] as num?)?.toInt() ?? 0)));
        output.write('$name,$path,'
            '${row['isDir'] == true ? '文件夹' : '文件'},'
            '${(row['size'] as num?)?.toInt() ?? 0},'
            '$modified\r\n');
      }

      var offset = 0;
      while (offset < total) {
        final end = (offset + 500).clamp(offset, total);
        final rows = exportId >= 0
            ? await _api.searchPage(exportId, offset, end - offset)
            : localRows.sublist(offset, end);
        if (rows.length != end - offset) {
          throw StateError('搜索会话已更新，请重新导出');
        }
        rows.forEach(writeRow);
        await output.flush();
        offset = end;
        if (mounted) setState(() => _exportDone = offset);
      }
      await output.close();
      sink = null;
      await partial.rename('$download/$name');
      unawaited(_api.hintChangedDirectories({download}).catchError((Object e) {
        debugPrint('[ViewFile] 导出目录对账失败: $e');
      }));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('已导出 $total 条到 Download/$name'),
          duration: const Duration(seconds: 3),
        ));
      }
    } catch (error) {
      var detail = '$error';
      try {
        await sink?.close();
      } catch (_) {
        // 文件仍由下方清理。
      }
      try {
        if (await partial.exists()) await partial.delete();
      } catch (_) {
        detail += '（暂存文件清理失败）';
      }
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('导出失败：$detail')));
      }
    } finally {
      if (exportId >= 0) {
        try {
          await _api.closeSearchExport(exportId);
        } catch (error) {
          debugPrint('[ViewFile] 释放导出会话失败: $error');
        }
      }
      if (mounted) setState(() => _exporting = false);
    }
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  // ---------- 打开 ----------

  Future<void> _openEntry(Map<dynamic, dynamic> e) async {
    _recordHistory();
    _focus.unfocus();
    final path = e['path'] as String;
    final name = e['name'] as String? ?? '';
    final isDir = e['isDir'] == true;
    if (isDir) {
      unawaited(RecentSearchFolders.remember(path));
      Navigator.pop(context);
      widget.onBrowse?.call(path);
      return;
    }
    if (VFArchives.isBrowsableArchive(name) && !VFArchives.isVirtual(path)) {
      Navigator.pop(context);
      widget.onBrowse?.call('$path!/');
      return;
    }
    if (_extIn(name, _imageExts)) {
      var p = path;
      if (VFArchives.isVirtual(p)) {
        p = await VFArchives.extractFile(p) ?? '';
      }
      if (!mounted || p.isEmpty) return;
      await Navigator.push(
          context,
          MaterialPageRoute(
              builder: (_) => ImageViewerPage(paths: [p])));
      return;
    }
    if (_extIn(name, _videoExts) || _extIn(name, _audioExts)) {
      var p = path;
      if (VFArchives.isVirtual(p)) {
        p = await VFArchives.extractFile(p) ?? '';
      }
      if (!mounted || p.isEmpty) return;
      final r = await Navigator.push<String>(
          context, MaterialPageRoute(builder: (_) => MediaViewerPage(path: p)));
      if (r == 'external') _api.open([path]);
      return;
    }
    if (_extIn(name, _textExts)) {
      var p = path;
      if (VFArchives.isVirtual(p)) {
        p = await VFArchives.extractFile(p) ?? '';
      }
      if (!mounted || p.isEmpty) return;
      await Navigator.push(
          context, MaterialPageRoute(builder: (_) => TextPreviewPage(path: p)));
      return;
    }
    // 其他类型：解压（若在压缩包内）后交给系统打开
    var p = path;
    if (VFArchives.isVirtual(p)) {
      p = await VFArchives.extractFile(p) ?? '';
      if (p.isEmpty) return;
    }
    final err = await _api.open([p]);
    if (err != null && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(err)));
    }
  }

  void _scopeTo(String dir) {
    if (!RecentSearchFolders.isFolderPath(dir)) return;
    _focus.unfocus();
    setState(() {
      _appScope = null;
      _scopeMode = 0;
      _scopeDir = dir;
      _viewBase = const [];
    });
    unawaited(RecentSearchFolders.remember(dir));
    _filtersChanged();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('搜索范围：$dir'),
      duration: const Duration(seconds: 1),
    ));
  }

  Future<void> _chooseFolder() async {
    if (_choosingFolder) return;
    _choosingFolder = true;
    _focus.unfocus();
    try {
      final [recent, bookmarks] = await Future.wait([
        RecentSearchFolders.load(),
        Bookmarks.load(),
      ]);
      if (!mounted) return;
      final picked = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => SearchFolderSheet(
          recent: recent,
          bookmarks: bookmarks.where(RecentSearchFolders.isFolderPath).toList(),
          selected: _appScope == null && _scopeMode == 0 ? _scopeDir : null,
        ),
      );
      if (!mounted || picked == null) return;
      if (picked.isEmpty) {
        final dir = await Navigator.push<String>(
          context,
          MaterialPageRoute(
            builder: (_) => const DestPickerPage(
              title: '选择搜索目录',
              allowCreate: false,
            ),
          ),
        );
        if (mounted && dir != null) _scopeTo(dir);
        return;
      }

      // The existing bookmark list can also contain regular files.
      var dir = picked;
      if (await File(picked).exists()) {
        dir = RecentSearchFolders.parentOf(picked) ?? picked;
      }
      if (await Directory(dir).exists()) {
        if (mounted) _scopeTo(dir);
        return;
      }
      final response = await _api.listDir(dir);
      if (!mounted) return;
      if (response['ok'] == true) {
        _scopeTo(dir);
      } else {
        _notify('无法使用该搜索目录：$dir');
      }
    } catch (_) {
      if (mounted) _notify('无法读取搜索目录');
    } finally {
      _choosingFolder = false;
    }
  }

  void _filtersChanged() {
    unawaited(_saveCfg());
    unawaited(_runQuery());
  }

  void _toggleRecentDates(bool enabled) {
    _focus.unfocus();
    setState(() {
      _dateMode = enabled ? _lastSevenDays : null;
      _dateFrom.clear();
      _dateTo.clear();
    });
    _filtersChanged();
  }

  bool get _largeFilesSelected => _sizeMb(_sizeMin) == _largeFileMb;

  void _toggleLargeFiles(bool enabled) {
    _focus.unfocus();
    setState(() => _sizeMin.text = enabled ? '$_largeFileMb' : '');
    _filtersChanged();
  }

  void _clearPanelFilters() {
    _focus.unfocus();
    setState(() {
      _category = null;
      _caseSensitive = false;
      _sizeMin.clear();
      _sizeMax.clear();
      _dateMode = null;
      _dateFrom.clear();
      _dateTo.clear();
    });
    _filtersChanged();
  }

  void _notify(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  Future<void> _resultAction(_ResultAction action, String path, String? parent) async {
    switch (action) {
      case _ResultAction.browseParent:
        if (parent == null || widget.onBrowse == null) return;
        _focus.unfocus();
        unawaited(RecentSearchFolders.remember(parent));
        Navigator.pop(context);
        widget.onBrowse?.call(parent);
      case _ResultAction.searchParent:
        if (parent != null) _scopeTo(parent);
      case _ResultAction.copyPath:
        await Clipboard.setData(ClipboardData(text: path));
        if (mounted) _notify('已复制完整路径');
    }
  }

  Widget _buildQuickFilters(ThemeData theme) {
    final activeScope = _appScope != null
        ? '应用：${_appScope!['label']}'
        : switch (_scopeMode) {
            0 => '目录：$_scopeDir',
            2 => '范围：当前界面',
            _ => null,
          };
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            children: [
              ActionChip(
                avatar: const Icon(Icons.folder_open_outlined, size: 18),
                label: const Text('搜索目录'),
                onPressed: _prefsLoaded ? _chooseFolder : null,
              ),
              FilterChip(
                label: const Text('最近 7 天'),
                selected: _dateMode == _lastSevenDays,
                onSelected: _prefsLoaded ? _toggleRecentDates : null,
              ),
              FilterChip(
                label: const Text('≥100 MB'),
                selected: _largeFilesSelected,
                onSelected: _prefsLoaded ? _toggleLargeFiles : null,
              ),
              if (_hasPanelFilters)
                ActionChip(
                  label: const Text('清除筛选'),
                  onPressed: _clearPanelFilters,
                ),
            ],
          ),
          if (activeScope != null)
            Tooltip(
              message: activeScope,
              child: Text(
                activeScope,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitSelection();
      },
      child: Scaffold(
        appBar: _selecting ? _buildSelectBar(theme) : _buildSearchBar(theme),
        body: Column(
          children: [
            if (!_selecting) _buildQuickFilters(theme),
            if (!_selecting && _cfgExpanded)
              Flexible(
                flex: 3,
                child: SingleChildScrollView(child: _buildCfgPanel(theme)),
              ),
            if (!_selecting && _showHistory())
              Flexible(
                flex: 2,
                child: SingleChildScrollView(child: _buildHistory(theme)),
              ),
            if (_exporting)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Column(
                  children: [
                    LinearProgressIndicator(
                      value: (_exportDone / _exportTotal).clamp(0.0, 1.0),
                      minHeight: 3,
                    ),
                    const SizedBox(height: 2),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text('导出中… $_exportDone 条',
                          style: theme.textTheme.bodySmall),
                    ),
                  ],
                ),
              )
            else if (!_selecting && _hasQuery)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '共 $_totalShown 条',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.outline),
                  ),
                ),
              ),
            if (_searching && !_selecting)
              const LinearProgressIndicator(minHeight: 2),
            Expanded(child: _buildList(theme)),
            if (_selecting) _buildBottomBar(theme),
          ],
        ),
      ),
    );
  }

  AppBar _buildSearchBar(ThemeData theme) {
    return AppBar(
      titleSpacing: 0,
      title: Padding(
        padding: const EdgeInsets.only(right: 8),
        child: TextField(
          controller: _q,
          focusNode: _focus,
          autofocus: widget.initialQuery.isEmpty,
          enabled: !_selecting,
          onChanged: (_) => _onQueryChanged(),
          onSubmitted: (v) {
            _recordHistory();
            _focus.unfocus();
            _runQuery();
          },
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: _appScope != null
                ? '在 ${_appScope!['label']} 内搜索…'
                : '搜索文件名，支持语法（>10mb today）…',
            prefixIcon: const Icon(Icons.search, size: 20),
            suffixIcon: _q.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.clear, size: 18),
                    onPressed: () {
                      _q.clear();
                      setState(() {});
                      _runQuery();
                    },
                  ),
            isDense: true,
            border: const OutlineInputBorder(),
          ),
          style: const TextStyle(fontSize: 14),
        ),
      ),
      actions: [
        IconButton(
          tooltip: '导出 CSV 到 Download',
          icon: _exporting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.ios_share),
          onPressed: _canExport ? _exportCsv : null,
        ),
        IconButton(
          tooltip: '排序',
          icon: const Icon(Icons.sort),
          onPressed: _pickSort,
        ),
        IconButton(
          tooltip: _cfgExpanded ? '收起筛选' : '展开筛选',
          icon: Badge(
            isLabelVisible: _hasPanelFilters,
            child: Icon(_cfgExpanded ? Icons.expand_less : Icons.tune),
          ),
          onPressed: () {
            if (!_cfgExpanded) _focus.unfocus();
            setState(() => _cfgExpanded = !_cfgExpanded);
          },
        ),
      ],
    );
  }

  AppBar _buildSelectBar(ThemeData theme) {
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.close),
        onPressed: _exitSelection,
      ),
      title: Text('已选 ${_selected.length} 项'),
      actions: [
        IconButton(
            tooltip: '全选', icon: const Icon(Icons.select_all), onPressed: _selectAll),
        IconButton(
            tooltip: '全不选',
            icon: const Icon(Icons.deselect),
            onPressed: _selectNone),
        IconButton(
            tooltip: '反选', icon: const Icon(Icons.flip), onPressed: _invertSelection),
      ],
    );
  }

  Future<void> _batchRenameSelected() async {
    final paths = _realPaths(_selected.toList());
    if (paths.isEmpty) return;
    final result = await Navigator.push<BatchRenameResult>(
      context,
      MaterialPageRoute(builder: (_) => BatchRenamePage(paths: paths)),
    );
    if (!mounted || result?.refresh != true) return;
    _exitSelection();
    if (_hasQuery) _runQuery();
  }

  Widget _buildBottomBar(ThemeData theme) {
    Widget action(IconData icon, String label, VoidCallback onTap,
        {bool enabled = true, Color? color}) {
      final c = color ??
          (enabled ? theme.colorScheme.onSurface : theme.disabledColor);
      return Expanded(
        child: InkWell(
          onTap: enabled ? onTap : null,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: c, size: 22),
              const SizedBox(height: 4),
              Text(label, style: TextStyle(fontSize: 11, color: c), maxLines: 1),
            ],
          ),
        ),
      );
    }

    return Material(
      elevation: 8,
      color: theme.colorScheme.surfaceContainerHighest,
      child: SafeArea(
        child: SizedBox(
          height: 64,
          child: Row(
            children: [
              action(Icons.share, '分享', _shareSel, enabled: _allSelAreFiles),
              action(Icons.content_copy, '复制路径', _copySelPaths),
              action(Icons.file_copy_outlined, '复制到',
                  () => _transferSel(move: false)),
              action(Icons.drive_file_move_outlined, '移动到',
                  () => _transferSel(move: true)),
              action(Icons.drive_file_rename_outline, '重命名',
                  _batchRenameSelected, enabled: _selected.isNotEmpty),
              action(Icons.delete, '删除', _deleteSel,
                  color: theme.colorScheme.error),
            ],
          ),
        ),
      ),
    );
  }

  int get _totalShown =>
      _sessId >= 0 ? _sessTotal : _localResults.length;

  double? get _itemExtent => switch (_pathLines) {
        1 => 60.0,
        2 => 74.0,
        3 => 88.0,
        _ => null, // 自适应：完整展开，块高不一
      };

  Future<void> _pickSort() async {
    final v = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('排序'),
        children: [
          for (final (k, label) in const [
            ('relevance', '相关度（默认）'),
            ('name', '名称'),
            ('size', '大小'),
            ('time', '修改时间'),
          ])
            ListTile(
              title: Text(label),
              dense: true,
              trailing: _sortKey == k
                  ? const Icon(Icons.check_circle)
                  : const Icon(Icons.radio_button_unchecked),
              onTap: () => Navigator.pop(context, k),
            ),
          // 相关度序本身没有升/降序，这条只在 name / size / time 下出现。
          if (_sortKey != 'relevance')
            ListTile(
              title: Text(_sortDesc ? '当前：降序' : '当前：升序'),
              subtitle: const Text('点击切换'),
              dense: true,
              trailing: const Icon(Icons.swap_vert),
              onTap: () => Navigator.pop(context, 'desc'),
            ),
        ],
      ),
    );
    if (!mounted || v == null) return;
    setState(() {
      if (v == 'desc') {
        _sortDesc = !_sortDesc;
      } else {
        _sortKey = v;
      }
    });
    if (_hasQuery && (_appScope != null || _scopeMode != 2)) {
      unawaited(_runQuery());
    }
    final p = await SharedPreferences.getInstance();
    await p.setString('sortKey', _sortKey);
    await p.setBool('sortDesc', _sortDesc);
  }

  Future<void> _openSearchBookmarks() async {
    final bookmark = await showDialog<SearchBookmark>(
      context: context,
      builder: (_) => SearchBookmarksDialog(
        bookmarkCurrent: _appScope != null || _scopeMode != 2
            ? (name) => SearchBookmark(
                name: name,
                query: _q.text,
                directory: _appScope == null && _scopeMode == 0
                    ? _scopeDir
                    : null,
                appScope: _appScope,
                caseSensitive: _caseSensitive,
                category: _category,
                sizeMin: _sizeMin.text,
                sizeMax: _sizeMax.text,
                dateMode: _dateMode,
                dateFrom: _dateFrom.text,
                dateTo: _dateTo.text,
                showHidden: _showHidden,
                sortKey: _sortKey,
                sortDesc: _sortDesc,
              )
            : null,
      ),
    );
    if (!mounted || bookmark == null) return;
    _focus.unfocus();
    setState(() {
      _q.text = bookmark.query;
      _scopeMode = bookmark.directory == null ? 1 : 0;
      _scopeDir = bookmark.directory ?? widget.initialDir;
      _appScope = bookmark.appScope;
      _caseSensitive = bookmark.caseSensitive;
      _category = bookmark.category;
      _sizeMin.text = bookmark.sizeMin;
      _sizeMax.text = bookmark.sizeMax;
      _dateMode = bookmark.dateMode;
      _dateFrom.text = bookmark.dateFrom;
      _dateTo.text = bookmark.dateTo;
      _showHidden = bookmark.showHidden;
      _sortKey = bookmark.sortKey;
      _sortDesc = bookmark.sortDesc;
      _cfgExpanded = false;
      _viewBase = const [];
    });
    await _runQuery();
  }

  Widget _buildCfgPanel(ThemeData theme) {
    return Material(
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextButton.icon(
              onPressed: _prefsLoaded ? _openSearchBookmarks : null,
              icon: const Icon(Icons.bookmarks_outlined, size: 18),
              label: const Text('搜索书签'),
            ),
            if (_appScope == null)
              Row(
                children: [
                  Text('范围', style: theme.textTheme.labelSmall),
                  const SizedBox(width: 12),
                  Expanded(
                    child: SegmentedButton<int>(
                      segments: const [
                        ButtonSegment(value: 0, label: Text('当前目录')),
                        ButtonSegment(value: 1, label: Text('全盘')),
                        ButtonSegment(value: 2, label: Text('当前界面')),
                      ],
                      selected: {_scopeMode},
                      showSelectedIcon: false,
                      style: const ButtonStyle(
                          visualDensity: VisualDensity.compact),
                      onSelectionChanged: (s) {
                        if (s.first == 2) {
                          final loadedPages = _pages.keys
                              .where((page) => !_stalePages.contains(page))
                              .toList()..sort();
                          _viewBase = _sessId < 0 ? _localResults : [
                            for (final page in loadedPages) ..._pages[page]!,
                          ];
                        }
                        setState(() => _scopeMode = s.first);
                        _filtersChanged();
                      },
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 8),
            // 类型
            SizedBox(
              width: double.infinity,
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final (cat, label) in categoryChips(_categories))
                    FilterChip(
                      label: Text(label, style: const TextStyle(fontSize: 11)),
                      selected: _category == cat,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) {
                        setState(() {
                          _category = cat;
                          _categoryExtensions = categoryExtensions(_categories, cat);
                        });
                        _filtersChanged();
                      },
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            // 大小（独立一行，防时间输入挤溢出）
            Row(
              children: [
                SizedBox(
                  width: 42,
                  child: Text('大小', style: theme.textTheme.labelSmall),
                ),
                SizedBox(
                  width: 76,
                  child: TextField(
                    controller: _sizeMin,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                        isDense: true, hintText: '最小'),
                    style: const TextStyle(fontSize: 12),
                    onChanged: (_) {
                      unawaited(_saveCfg());
                      _onQueryChanged();
                    },
                  ),
                ),
                const Text(' — '),
                SizedBox(
                  width: 76,
                  child: TextField(
                    controller: _sizeMax,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                        isDense: true, hintText: '最大'),
                    style: const TextStyle(fontSize: 12),
                    onChanged: (_) {
                      unawaited(_saveCfg());
                      _onQueryChanged();
                    },
                  ),
                ),
                const SizedBox(width: 6),
                Text('MB', style: theme.textTheme.labelSmall),
              ],
            ),
            const SizedBox(height: 6),
            // 修改时间起止（独立一行，Expanded 自适应）
            Row(
              children: [
                SizedBox(
                  width: 42,
                  child: Text('时间', style: theme.textTheme.labelSmall),
                ),
                Expanded(
                  child: TextField(
                    controller: _dateFrom,
                    keyboardType: TextInputType.datetime,
                    decoration: const InputDecoration(
                        isDense: true, hintText: '起 2024-01-01'),
                    style: const TextStyle(fontSize: 12),
                    onChanged: (_) {
                      setState(() => _dateMode = null); // 自定义时清快捷
                      unawaited(_saveCfg());
                      _onQueryChanged();
                    },
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4),
                  child: Text('—'),
                ),
                Expanded(
                  child: TextField(
                    controller: _dateTo,
                    keyboardType: TextInputType.datetime,
                    decoration: const InputDecoration(
                        isDense: true, hintText: '止 2025-12-31'),
                    style: const TextStyle(fontSize: 12),
                    onChanged: (_) {
                      setState(() => _dateMode = null);
                      unawaited(_saveCfg());
                      _onQueryChanged();
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final (m, label) in const [
                    (null, '不限'),
                    ('today', '今天'),
                    ('yesterday', '昨天'),
                    ('thisweek', '本周'),
                    (_lastSevenDays, '最近 7 天'),
                    ('thismonth', '本月'),
                    ('thisyear', '今年'),
                  ])
                    ChoiceChip(
                      label: Text(label, style: const TextStyle(fontSize: 11)),
                      selected: _dateMode == m,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) {
                        setState(() {
                          _dateMode = m;
                          _dateFrom.clear();
                          _dateTo.clear();
                        });
                        _filtersChanged();
                      },
                    ),
                ],
              ),
            ),
            // 全宽开关（Row 里挤放会截断点击区，此前“区分大小写”点不动的原因）
            SwitchListTile(
              value: _caseSensitive,
              onChanged: (v) {
                setState(() => _caseSensitive = v);
                _filtersChanged();
              },
              title: const Text('区分大小写', style: TextStyle(fontSize: 13)),
              dense: true,
              visualDensity: VisualDensity.compact,
              contentPadding: EdgeInsets.zero,
            ),
            SwitchListTile(
              value: _showHidden,
              onChanged: (v) async {
                setState(() => _showHidden = v);
                if (_hasQuery) unawaited(_runQuery());
                final p = await SharedPreferences.getInstance();
                await p.setBool('showHidden', v);
              },
              title: const Text('显示隐藏文件', style: TextStyle(fontSize: 13)),
              dense: true,
              visualDensity: VisualDensity.compact,
              contentPadding: EdgeInsets.zero,
            ),
          ],
        ),
      ),
    );
  }

  bool _showHistory() {
    if (!_focus.hasFocus || _appScope != null) return false;
    if (_hasQuery) return false;
    return _history.isNotEmpty;
  }

  Widget _buildHistory(ThemeData theme) {
    return Material(
      elevation: 2,
      color: theme.colorScheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final h in _history.take(8))
            InkWell(
              onTap: () {
                _q.text = h;
                _onQueryChanged();
                _focus.unfocus();
              },
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                child: Row(
                  children: [
                    Icon(Icons.history,
                        size: 16, color: theme.colorScheme.outline),
                    const SizedBox(width: 10),
                    Expanded(child: Text(h, style: theme.textTheme.bodySmall)),
                    InkWell(
                      onTap: () async {
                        final list = [..._history]..remove(h);
                        final p = await SharedPreferences.getInstance();
                        await p.setStringList('searchHistory', list);
                        setState(() => _history = list);
                      },
                      child: Icon(Icons.close,
                          size: 16, color: theme.colorScheme.outline),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildList(ThemeData theme) {
    // 本地结果（scope2 / 应用入口）
    if (_sessId < 0) {
      if (_localResults.isEmpty) {
        return Center(
          child: _hasQuery
              ? Text('无匹配结果', style: theme.textTheme.bodySmall)
              : Text('输入关键词或选择筛选', style: theme.textTheme.bodySmall),
        );
      }
      return ListView.builder(
        itemCount: _localResults.length,
        itemExtent: _itemExtent,
        itemBuilder: (context, i) => _tile(theme, _localResults[i]),
      );
    }
    if (_sessTotal == 0) {
      return Center(
          child: Text('无匹配结果', style: theme.textTheme.bodySmall));
    }
    return ListView.builder(
      itemCount: _sessTotal,
      itemExtent: _itemExtent,
      itemBuilder: (context, i) {
        final row = _lazyRowAt(i);
        if (row == null) return _skeleton(theme);
        return _tile(theme, row);
      },
    );
  }

  Widget _skeleton(ThemeData theme) => ListTile(
        dense: true,
        leading: Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            shape: BoxShape.circle,
          ),
        ),
        title: Container(
          height: 12,
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(4),
          ),
        ),
        subtitle: Container(
          height: 8,
          margin: const EdgeInsets.only(top: 6),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(4),
          ),
        ),
      );

  Widget _tile(ThemeData theme, Map<dynamic, dynamic> e) {
    final isDir = e['isDir'] == true;
    final path = e['path'] as String? ?? '';
    final parent = RecentSearchFolders.parentOf(path);
    final name = e['name'] as String? ?? '';
    final (label, icon, color) = describe(name, isDir,
        folderColor: theme.colorScheme.primary);
    final thumb = !isDir && _extIn(name, _imageExts);
    final compact = TextStyle(
        fontSize: 11, height: 1.15, color: theme.colorScheme.outline);
    final sel = _selecting && _selected.contains(path);
    // 路径行数：1/2/3 固定行高等高；0=自适应（完整展开，块高不一）
    final maxLines = _pathLines == 0 ? null : _pathLines;
    final pathText = Text(
      path,
      maxLines: maxLines,
      overflow: maxLines == null ? TextOverflow.visible : TextOverflow.ellipsis,
      style: compact,
    );
    return ListTile(
      dense: true,
      selectedTileColor: theme.colorScheme.primary.withValues(alpha: 0.25),
      selected: sel,
      leading: thumb
          ? ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                width: 42,
                height: 42,
                child: Image.file(
                  File(path),
                  cacheWidth: 128,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => Icon(icon, color: color),
                ),
              ),
            )
          : SizedBox(
              width: 42,
              height: 42,
              child: Center(child: Icon(icon, color: color)),
            ),
      title: Text.rich(
        TextSpan(children: _nameSpans(theme, name)),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      // 多选时也保留路径与大小（路径点击收敛仅在非多选生效）
      subtitle: _selecting || parent == null
          ? pathText
          : GestureDetector(
              onTap: () => _scopeTo(parent),
              child: Row(
                children: [
                  Flexible(child: pathText),
                  Icon(Icons.filter_alt,
                      size: 11, color: theme.colorScheme.outline),
                ],
              ),
            ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isDir)
            Text(
              fmtSize(((e['size'] as num?)?.toInt() ?? 0)),
              style: theme.textTheme.bodySmall?.copyWith(fontSize: 11),
            ),
          if (!_selecting && path.isNotEmpty)
            PopupMenuButton<_ResultAction>(
              tooltip: '结果操作',
              icon: const Icon(Icons.more_vert, size: 20),
              onSelected: (action) => _resultAction(action, path, parent),
              itemBuilder: (_) => [
                if (parent != null && widget.onBrowse != null)
                  const PopupMenuItem(
                    value: _ResultAction.browseParent,
                    child: Text('打开所在目录'),
                  ),
                if (parent != null)
                  const PopupMenuItem(
                    value: _ResultAction.searchParent,
                    child: Text('在所在目录搜索'),
                  ),
                const PopupMenuItem(
                  value: _ResultAction.copyPath,
                  child: Text('复制完整路径'),
                ),
              ],
            ),
        ],
      ),
      onTap: () {
        if (_selecting) {
          _toggleSel(path);
        } else {
          _openEntry(e);
        }
      },
      onLongPress: () =>
          _selecting ? _rangeSelTo(path) : _enterSelection(path),
    );
  }

  List<InlineSpan> _nameSpans(ThemeData theme, String name) {
    final spans = <InlineSpan>[TextSpan(text: name)];
    final q = _q.text.trim();
    if (q.isEmpty) return spans;
    final tokens = q
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty && _isNameToken(t))
        .toList();
    if (tokens.isEmpty) return spans;
    final lower = name.toLowerCase();
    final ranges = <(int, int)>[];
    for (final t in tokens) {
      final needle = _caseSensitive ? t : t.toLowerCase();
      final hay = _caseSensitive ? name : lower;
      var from = 0;
      while (true) {
        final i = hay.indexOf(needle, from);
        if (i < 0) break;
        ranges.add((i, i + needle.length));
        from = i + needle.length;
      }
    }
    if (ranges.isEmpty) return spans;
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[ranges.first];
    for (final r in ranges.skip(1)) {
      if (r.$1 <= merged.last.$2) {
        merged[merged.length - 1] =
            (merged.last.$1, r.$2 > merged.last.$2 ? r.$2 : merged.last.$2);
      } else {
        merged.add(r);
      }
    }
    final hl = theme.colorScheme.primary.withValues(alpha: 0.28);
    final out = <InlineSpan>[];
    var pos = 0;
    for (final (s, e) in merged) {
      if (s > pos) out.add(TextSpan(text: name.substring(pos, s)));
      out.add(TextSpan(
        text: name.substring(s, e),
        style: TextStyle(backgroundColor: hl, fontWeight: FontWeight.w600),
      ));
      pos = e;
    }
    if (pos < name.length) out.add(TextSpan(text: name.substring(pos)));
    return out;
  }

  static bool _isNameToken(String t) {
    if (RegExp(r'^[<>]=?\d+(\.\d+)?(b|kb|mb|gb)$', caseSensitive: false)
        .hasMatch(t)) {
      return false;
    }
    if (RegExp(r'^\d+(\.\d+)?(b|kb|mb|gb)\.\.\d+(\.\d+)?(b|kb|mb|gb)$',
            caseSensitive: false)
        .hasMatch(t)) {
      return false;
    }
    if (RegExp(r'^[<>]=?\d{4}(-\d{2})?(-\d{2})?$').hasMatch(t)) return false;
    if (const {
      'today', 'yesterday', 'thisweek', 'thismonth', 'thisyear'
    }.contains(t.toLowerCase())) {
      return false;
    }
    return true;
  }
}
